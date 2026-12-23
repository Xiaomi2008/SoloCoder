"""Streaming speech-to-text with NVIDIA Nemotron (cache-aware FastConformer-RNNT) via transformers.

The model's streaming `generate` pulls audio features from a generator. Here that
generator waits on a buffer the WebSocket handler fills, so the transcript grows
while the user is still speaking and only the last chunk is left when they stop.
"""
from __future__ import annotations

import copy
import os
import queue
import sys
import threading
import time
from collections.abc import Callable

import numpy as np

from .protocol import STT_SAMPLE_RATE

_DEBUG = os.environ.get("VOICE_DEBUG") == "1"

#: Silence added when an utterance ends, so its last words get their right context.
#: It is computed at once, not waited for in real time.
TAIL_SECONDS = 0.6


class NemotronStt:
    """A pool of `copies` model objects, one per utterance in flight.

    transformers' Nemotron 3.5 `generate` sets `get_audio_features` and `_prompt_ids` on the
    model while it runs and deletes them after, so two utterances on one object break each
    other (and could swap languages). Each copy is shallow: its own attribute dict, the same
    weights, so the pool costs no memory. A new turn often starts while the last is being
    finalized, hence three. Checked: concurrent English and Chinese streams on two copies give
    the same text as running them one after the other."""

    def __init__(self, model: str = "nvidia/nemotron-3.5-asr-streaming-0.6b", device: str = "cuda",
                 threads: int = 8, lookahead: int = 3, copies: int = 3):
        import torch
        from transformers import AutoModelForRNNT, AutoProcessor

        if device == "cpu":
            torch.set_num_threads(threads)
        self.processor = AutoProcessor.from_pretrained(model)
        self.processor.set_num_lookahead_tokens(lookahead)
        dtype = torch.float32 if device == "cpu" else torch.bfloat16
        first = AutoModelForRNNT.from_pretrained(model, dtype=dtype).to(device).eval()
        self.pool: queue.Queue = queue.Queue()
        for i in range(copies):
            self.pool.put(first if i == 0 else copy.copy(first))
        self.model, self.device = model, device
        self.latency_ms = int(self.processor.streaming_latency_ms)

    def open(self, language: str, on_text: Callable[[str], None], context: str = "") -> NemotronStream:
        # this model has nowhere to put the context
        return NemotronStream(self, language, on_text)

    def warmup(self) -> None:
        s = self.open("auto", lambda _: None)
        s.feed(np.zeros(STT_SAMPLE_RATE, np.float32))
        s.finish()


class NemotronStream:
    def __init__(self, engine: NemotronStt, language: str, on_text: Callable[[str], None]):
        self._engine, self._language, self._on_text = engine, language, on_text
        self._buf = np.zeros(0, np.float32)
        self._cond = threading.Condition()
        self._done = self._cancelled = False
        self._text = ""
        self._error: BaseException | None = None
        self._consumed = 0  # samples the model has been given
        self._finish_at = float("inf")
        self._marks: list[tuple[str, float]] = []  # debug timings
        #: audio received but not yet given to the model when finish() was called
        self.backlog_ms: int | None = None
        self._thread = threading.Thread(target=self._run, name="stt-utterance", daemon=True)
        self._thread.start()

    # ---- called from the server
    def feed(self, samples: np.ndarray) -> None:
        with self._cond:
            if not self._done:
                self._buf = np.concatenate([self._buf, np.asarray(samples, np.float32)])
                self._cond.notify_all()

    def finish(self) -> str:
        first = self._engine.processor.num_samples_first_audio_chunk
        with self._cond:
            self.backlog_ms = max(0, 1000 * (len(self._buf) - self._consumed) // STT_SAMPLE_RATE)
            tail = np.zeros(int(TAIL_SECONDS * STT_SAMPLE_RATE), np.float32)
            self._buf = np.concatenate([self._buf, tail])
            if len(self._buf) < first:  # shorter than the model's first window
                self._buf = np.concatenate([self._buf, np.zeros(first - len(self._buf), np.float32)])
            self._done = True
            self._cond.notify_all()
        t0 = time.perf_counter()
        self._finish_at = t0
        self._thread.join()
        if _DEBUG:
            marks = " ".join(f"{name}+{1000 * (t - t0):.0f}" for name, t in self._marks if t >= t0)
            print(f"[voice:debug] finish backlog={self.backlog_ms}ms took {1000 * (time.perf_counter() - t0):.0f}ms "
                  f"| {marks}", file=sys.stderr, flush=True)
        if self._error:
            raise self._error
        return self._text

    def cancel(self) -> None:
        with self._cond:
            self._done = self._cancelled = True
            self._cond.notify_all()

    # ---- the utterance's thread
    def _samples_until(self, end: int) -> np.ndarray | None:
        """Wait until the buffer holds `end` samples; None when the utterance ends first."""
        with self._cond:
            while len(self._buf) < end and not self._done:
                self._cond.wait()
            if self._cancelled or len(self._buf) < end:
                return None
            return self._buf

    def _run(self) -> None:
        from transformers import TextIteratorStreamer

        proc, sr, lang = self._engine.processor, STT_SAMPLE_RATE, self._language
        model = None
        try:
            buf = self._samples_until(proc.num_samples_first_audio_chunk)
            if buf is None:
                return
            model = self._engine.pool.get()
            first = proc(buf[: proc.num_samples_first_audio_chunk], sampling_rate=sr, is_streaming=True,
                         is_first_audio_chunk=True, return_tensors="pt", language=lang)
            first = first.to(model.device, dtype=model.dtype)

            def features():
                self._consumed = proc.num_samples_first_audio_chunk
                yield first.input_features[:, : proc.num_mel_frames_first_audio_chunk, :]
                mel = proc.num_mel_frames_first_audio_chunk
                hop, n_fft = proc.feature_extractor.hop_length, proc.feature_extractor.n_fft
                while True:
                    start = mel * hop - n_fft // 2
                    audio = self._samples_until(start + proc.num_samples_per_audio_chunk)
                    if audio is None:
                        return
                    x = proc(audio[start:start + proc.num_samples_per_audio_chunk], sampling_rate=sr,
                             is_streaming=True, is_first_audio_chunk=False, return_tensors="pt", language=lang)
                    self._consumed = start + proc.num_samples_per_audio_chunk
                    if _DEBUG:
                        self._marks.append(("chunk", time.perf_counter()))
                    yield x.to(model.device, dtype=model.dtype).input_features
                    mel += proc.num_mel_frames_per_audio_chunk

            streamer = TextIteratorStreamer(proc.tokenizer, skip_special_tokens=True)
            failure: list[BaseException] = []

            def generate():
                try:
                    # the streamed features replace the first chunk's; the rest (prompt ids, mask) stay
                    model.generate(**{**first, "input_features": features(), "streamer": streamer})
                except BaseException as e:  # noqa: BLE001 - re-raised from finish()
                    failure.append(e)
                    streamer.end()

            gen = threading.Thread(target=generate, name="stt-generate", daemon=True)
            gen.start()
            for piece in streamer:
                if piece:
                    self._text += piece
                    if not self._cancelled:
                        self._on_text(self._text)
            if _DEBUG:
                self._marks.append(("text-done", time.perf_counter()))
            gen.join()
            if _DEBUG:
                self._marks.append(("generate-done", time.perf_counter()))
            if failure:
                raise failure[0]
        except BaseException as e:  # noqa: BLE001
            self._error = e
        finally:
            if model is not None:
                self._engine.pool.put(model)
