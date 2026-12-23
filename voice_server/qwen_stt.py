"""Speech-to-text with Qwen3-ASR, which can be told what the conversation is about.

The model transcribes a whole utterance at a time, in 60-110 ms on the GPU, so while the
user speaks the utterance so far is simply transcribed again every few hundred milliseconds.
The context (the last things said, in either direction) goes in the system prompt: file
names, English terms and half-swallowed words come out right that otherwise would not.
"""
from __future__ import annotations

import threading
from collections.abc import Callable

import numpy as np

from .protocol import STT_SAMPLE_RATE

LANGUAGES = {"auto": None, "en-US": "English", "zh-CN": "Chinese"}
#: New audio needed before the utterance so far is transcribed again.
PARTIAL_SECONDS = 0.35


class QwenStt:
    latency_ms = int(1000 * PARTIAL_SECONDS)

    def __init__(self, model: str = "Qwen/Qwen3-ASR-0.6B-hf", device: str = "cuda"):
        import torch
        from transformers import AutoModelForMultimodalLM, AutoProcessor

        self._torch = torch
        self._processor = AutoProcessor.from_pretrained(model)
        dtype = torch.float32 if device == "cpu" else torch.bfloat16
        self._model = AutoModelForMultimodalLM.from_pretrained(model, dtype=dtype).to(device).eval()
        self._lock = threading.Lock()  # one transcription at a time
        self.model, self.device = model, device

    def open(self, language: str, on_text: Callable[[str], None], context: str = "") -> QwenStream:
        return QwenStream(self.transcribe, language, on_text, context)

    def warmup(self) -> None:
        self.transcribe(np.zeros(STT_SAMPLE_RATE, np.float32), "auto", "")

    def transcribe(self, audio: np.ndarray, language: str, context: str) -> str:
        with self._lock, self._torch.inference_mode():
            x = self._processor.apply_transcription_request(
                audio=audio, language=LANGUAGES[language], prompt=context or None,
            ).to(self._model.device, self._model.dtype)
            # nobody says more than about ten tokens a second: a cap on a model gone round in circles
            limit = 24 + 12 * len(audio) // STT_SAMPLE_RATE
            out = self._model.generate(**x, max_new_tokens=limit, do_sample=False)
            return self._processor.decode(out[:, x["input_ids"].shape[1]:], return_format="transcription_only")[0].strip()


class QwenStream:
    def __init__(self, transcribe: Callable[[np.ndarray, str, str], str], language: str,
                 on_text: Callable[[str], None], context: str):
        self._transcribe, self._language, self._on_text, self._context = transcribe, language, on_text, context
        self._parts: list[np.ndarray] = []
        self._samples = 0
        self._cond = threading.Condition()
        self._done = self._cancelled = False
        self._text = ""
        self._error: BaseException | None = None
        self._thread = threading.Thread(target=self._run, name="stt-utterance", daemon=True)
        self._thread.start()

    def feed(self, samples: np.ndarray) -> None:
        with self._cond:
            if not self._done:
                self._parts.append(np.asarray(samples, np.float32))
                self._samples += len(samples)
                self._cond.notify_all()

    def finish(self) -> str:
        with self._cond:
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

    def _run(self) -> None:
        heard, step = 0, int(PARTIAL_SECONDS * STT_SAMPLE_RATE)
        try:
            while True:
                with self._cond:
                    while self._samples - heard < step and not self._done:
                        self._cond.wait()
                    if self._cancelled:
                        return
                    last, heard = self._done, self._samples
                    audio = np.concatenate(self._parts) if self._parts else np.zeros(0, np.float32)
                    self._parts = [audio]
                text = self._transcribe(audio, self._language, self._context) if len(audio) else ""
                if last:
                    self._text = text
                    return
                # The model ends every text with a full stop, also in mid-sentence.
                text = text.rstrip("。.")
                if text and not self._cancelled:
                    self._on_text(text)
        except BaseException as e:  # noqa: BLE001 - re-raised from finish()
            self._error = e
