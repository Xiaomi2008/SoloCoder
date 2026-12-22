"""Engines without models: for the tests, and for `python -m voice_server --fake` on any machine."""
from __future__ import annotations

import threading
import time
from collections.abc import Callable, Iterator

import numpy as np

from .protocol import STT_SAMPLE_RATE


class FakeStream:
    """Reports how much audio it heard; the transcript grows by a word per fed chunk."""

    def __init__(self, language: str, on_text: Callable[[str], None]):
        self.language, self.on_text = language, on_text
        self.samples = 0
        self.words: list[str] = []
        self.cancelled = False

    def feed(self, samples: np.ndarray) -> None:
        self.samples += len(samples)
        self.words.append(f"w{len(self.words) + 1}")
        self.on_text(" ".join(self.words))

    def finish(self) -> str:
        ms = 1000 * self.samples // STT_SAMPLE_RATE
        text = " ".join(self.words + [f"({ms} ms, {self.language})"])
        if self.language == "zh-CN":
            text = "你好，" + text
        return text

    def cancel(self) -> None:
        self.cancelled = True


class FakeStt:
    model, device, latency_ms = "fake-stt", "cpu", 320

    def __init__(self) -> None:
        self.streams: list[FakeStream] = []

    def open(self, language: str, on_text: Callable[[str], None]) -> FakeStream:
        self.streams.append(FakeStream(language, on_text))
        return self.streams[-1]


class FakeTts:
    """A 440 Hz tone, one 100 ms chunk per word of text."""

    model, device, sample_rate = "fake-tts", "cpu", 24000
    voices = ["aiden", "serena"]

    def __init__(self, chunk_delay: float = 0.0):
        self.chunk_delay = chunk_delay
        self.calls: list[tuple[str, str, str]] = []

    def synthesize(self, text: str, language: str, voice: str, cancelled: threading.Event) -> Iterator[np.ndarray]:
        self.calls.append((text, language, voice))
        t = np.arange(self.sample_rate // 10) / self.sample_rate
        for _ in text.split():
            if cancelled.is_set():
                return
            if self.chunk_delay:
                time.sleep(self.chunk_delay)
            yield (0.2 * np.sin(2 * np.pi * 440 * t)).astype(np.float32)
