"""QwenStream: the utterance so far, transcribed again as it grows, with a stand-in for the model."""
from __future__ import annotations

import threading

import numpy as np
import pytest

from voice_server.qwen_stt import QwenStream


def test_partials_grow_and_the_final_covers_all_the_audio():
    seen, got, grew = [], [], threading.Event()

    def transcribe(audio, language, context):
        seen.append((len(audio), language, context))
        return f"{len(audio)}\u3002"

    def on_text(text):
        got.append(text)
        grew.set()

    s = QwenStream(transcribe, "zh-CN", on_text, "server.py")
    s.feed(np.zeros(8000))
    assert grew.wait(2)
    s.feed(np.zeros(100))
    assert s.finish() == "8100\u3002"
    assert got == ["8000"]  # without the full stop
    assert seen[-1] == (8100, "zh-CN", "server.py")


def test_a_failure_is_raised_from_finish_and_cancel_says_nothing():
    def broken(*_):
        raise RuntimeError("no memory")

    s = QwenStream(broken, "auto", lambda _: None, "")
    s.feed(np.zeros(10))
    with pytest.raises(RuntimeError):
        s.finish()
    got = []
    s = QwenStream(lambda *_: "words", "auto", got.append, "")
    s.feed(np.zeros(10))
    s.cancel()
    s._thread.join(2)
    assert not s._thread.is_alive() and got == []
