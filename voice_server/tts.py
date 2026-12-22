"""Streaming text-to-speech with Qwen3-TTS (CustomVoice) through faster-qwen3-tts's CUDA graphs."""
from __future__ import annotations

import threading
from collections.abc import Iterator

import numpy as np


class QwenTts:
    def __init__(self, model: str = "Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice", device: str = "cuda",
                 chunk_size: int = 2):
        from faster_qwen3_tts import FasterQwen3TTS

        self.model, self.device, self.chunk_size = model, device, chunk_size
        self._tts = FasterQwen3TTS.from_pretrained(model, device=device)
        self._tts.warmup(prefill_len=100)
        # one model, one set of CUDA graphs: speak one text at a time
        self._lock = threading.Lock()
        self.voices = sorted(self._tts.model.get_supported_speakers())
        self.sample_rate = 24000
        for _, sr, _ in self._tts.generate_custom_voice_streaming(
                text="Hello.", speaker=self.voices[0], language="English", chunk_size=chunk_size):
            self.sample_rate = int(sr)

    def synthesize(self, text: str, language: str, voice: str, cancelled: threading.Event) -> Iterator[np.ndarray]:
        with self._lock:
            gen = self._tts.generate_custom_voice_streaming(
                text=text, speaker=voice, language=language, chunk_size=self.chunk_size)
            try:
                for chunk, _, _ in gen:
                    if cancelled.is_set():
                        return
                    yield np.asarray(chunk, np.float32).ravel()
            finally:
                gen.close()
