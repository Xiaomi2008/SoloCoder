"""What the server needs from a speech-to-text and a text-to-speech engine.

The real engines (stt.py, tts.py) load models; fakes.py has stand-ins for tests and
for running the server on a machine without the models.
"""
from __future__ import annotations

import threading
from collections.abc import Callable, Iterator
from typing import Protocol

import numpy as np


class SttStream(Protocol):
    """One utterance being transcribed while it is spoken."""

    def feed(self, samples: np.ndarray) -> None:
        """Add float32 audio at 16 kHz. Cheap: never blocks on the model."""

    def finish(self) -> str:
        """The utterance is over: flush the model and return the whole transcript. Blocks."""

    def cancel(self) -> None:
        """Drop the utterance; finish() is not called after this."""


class SttEngine(Protocol):
    model: str
    device: str
    latency_ms: int

    def open(self, language: str, on_text: Callable[[str], None], context: str = "") -> SttStream:
        """Start an utterance. `language` is a model language (`auto`, `en-US`, `zh-CN`);
        `on_text` gets the transcript so far, from another thread, each time it grows."""


class TtsEngine(Protocol):
    model: str
    device: str
    sample_rate: int
    voices: list[str]

    def synthesize(self, text: str, language: str, voice: str, cancelled: threading.Event) -> Iterator[np.ndarray]:
        """Float32 audio chunks for `text`, as they are made. Stops early once `cancelled` is set.
        `language` is a Qwen3-TTS language name (`English`, `Chinese`). Runs in a worker thread."""
