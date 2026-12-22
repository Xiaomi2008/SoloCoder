"""Streaming speech-to-text with NVIDIA Nemotron (cache-aware FastConformer-RNNT) via transformers.

The model's streaming `generate` pulls audio features from a generator. Here that
generator waits on a buffer the WebSocket handler fills, so the transcript grows
while the user is still speaking and only the last chunk is left when they stop.
"""
from __future__ import annotations

import threading
from collections.abc import Callable

import numpy as np

from .protocol import STT_SAMPLE_RATE

#: Silence added when an utterance ends, so its last words get their right context.
#: It is computed at once, not waited for in real time.
TAIL_SECONDS = 0.6


class NemotronStt:
    def __init__(self, model: str = "nvidia/nemotron-3.5-asr-streaming-0.6b", device: str = "cpu",
                 threads: int = 8, lookahead: int = 3):
        import torch
        from transformers import AutoModelForRNNT, AutoProcessor

        if device == "cpu":
            torch.set_num_threads(threads)
        self.processor = AutoProcessor.from_pretrained(model)
        self.processor.set_num_lookahead_tokens(lookahead)
        dtype = torch.float32 if device == "cpu" else torch.bfloat16
        self.model_obj = AutoModelForRNNT.from_pretrained(model, dtype=dtype).to(device).eval()
        self.model, self.device = model, device
        self.latency_ms = int(self.processor.streaming_latency_ms)

    def open(self, language: str, on_text: Callable[[str], None]) -> NemotronStream:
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
            tail = np.zeros(int(TAIL_SECONDS * STT_SAMPLE_RATE), np.float32)
            self._buf = np.concatenate([self._buf, tail])
            if len(self._buf) < first:  # shorter than the model's first window
                self._buf = np.concatenate([self._buf, np.zeros(first - len(self._buf), np.float32)])
            self._done = True
            self._cond.notify_all()
        self._thread.join()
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

        proc, model = self._engine.processor, self._engine.model_obj
        sr, lang = STT_SAMPLE_RATE, self._language
        try:
            buf = self._samples_until(proc.num_samples_first_audio_chunk)
            if buf is None:
                return
            first = proc(buf[: proc.num_samples_first_audio_chunk], sampling_rate=sr, is_streaming=True,
                         is_first_audio_chunk=True, return_tensors="pt", language=lang)
            first = first.to(model.device, dtype=model.dtype)

            def features():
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
            gen.join()
            if failure:
                raise failure[0]
        except BaseException as e:  # noqa: BLE001
            self._error = e
