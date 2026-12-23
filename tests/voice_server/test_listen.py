"""/v1/listen: turns found in a continuous microphone stream, with fake VAD, turn detector and STT."""
from __future__ import annotations

import json

import numpy as np
import pytest
from starlette.testclient import TestClient
from starlette.websockets import WebSocketDisconnect

from voice_server.app import create_app
from voice_server.fakes import FakeStt, FakeTts, FakeTurn, FakeVad
from voice_server.listen import ListenSettings, sounds_unfinished
from voice_server.protocol import STT_SAMPLE_RATE, float_to_pcm16

AUTH = {"Authorization": "Bearer k"}
FRAME = 320  # the client's 20 ms frames, deliberately not the server's 32 ms


def tone(seconds: float) -> np.ndarray:
    t = np.arange(int(seconds * STT_SAMPLE_RATE)) / STT_SAMPLE_RATE
    return (0.3 * np.sin(2 * np.pi * 220 * t)).astype(np.float32)


def silence(seconds: float) -> np.ndarray:
    return np.zeros(int(seconds * STT_SAMPLE_RATE), np.float32)


def send_audio(ws, audio: np.ndarray) -> None:
    for i in range(0, len(audio), FRAME):
        ws.send_bytes(float_to_pcm16(audio[i:i + FRAME]))


def until(ws, *types: str) -> list[dict]:
    """Messages up to and including the first of `types`, partials left out."""
    got = []
    while True:
        m = json.loads(ws.receive_text())
        if m["type"] != "partial":
            got.append(m)
        if m["type"] in types:
            return got


def session(stt=None, turn=None, **start):
    stt, turn = stt or FakeStt(), turn or FakeTurn()
    client = TestClient(create_app(stt, FakeTts(), "k", FakeVad, turn))
    return client, stt, turn, {"type": "start", **start}


def test_speech_then_a_pause_judged_complete_ends_the_turn():
    client, stt, turn, start = session(turn=FakeTurn(0.9))
    with client.websocket_connect("/v1/listen", headers=AUTH) as ws:
        ws.send_text(json.dumps(start))
        assert until(ws, "ready")[-1]["settings"] == ListenSettings().__dict__
        send_audio(ws, silence(0.5))
        send_audio(ws, tone(1.0))
        assert until(ws, "speech_started")[-1] == {"type": "speech_started", "turn": 1}
        send_audio(ws, silence(0.5))
        final = until(ws, "final")[-1]
    assert final["turn"] == 1 and final["ended_by"] == "smart_turn" and final["turn_probability"] == 0.9
    assert final["text"].startswith("w1 w2")
    # the turn kept its pre-roll: more than the speech after speech_started plus the pause
    assert final["audio_ms"] >= 1000 + 200
    assert turn.judged and stt.streams[0].samples >= STT_SAMPLE_RATE


def test_an_incomplete_pause_waits_and_speech_resumes_the_same_turn():
    client, stt, turn, start = session(turn=FakeTurn(0.1))
    with client.websocket_connect("/v1/listen", headers=AUTH) as ws:
        ws.send_text(json.dumps(start))
        until(ws, "ready")
        send_audio(ws, tone(0.6))
        send_audio(ws, silence(0.6))  # Smart Turn says "not done"
        send_audio(ws, tone(0.6))
        send_audio(ws, silence(2.2))  # long enough to end it anyway
        got = until(ws, "final")
    assert [m["type"] for m in got] == ["speech_started", "final"]
    assert got[-1]["ended_by"] == "silence" and "turn_probability" not in got[-1]
    assert len(stt.streams) == 1 and len(turn.judged) >= 1


def test_two_turns_are_numbered():
    client, _, _, start = session()
    with client.websocket_connect("/v1/listen", headers=AUTH) as ws:
        ws.send_text(json.dumps(start))
        until(ws, "ready")
        for n in (1, 2):
            send_audio(ws, tone(0.5))
            send_audio(ws, silence(0.5))
            assert until(ws, "final")[-1]["turn"] == n


def test_a_click_too_short_to_be_speech_starts_nothing():
    client, stt, _, start = session()
    with client.websocket_connect("/v1/listen", headers=AUTH) as ws:
        ws.send_text(json.dumps(start))
        until(ws, "ready")
        send_audio(ws, tone(0.1))
        send_audio(ws, silence(1.0))
        ws.send_text(json.dumps({"type": "stop"}))
        assert [m["type"] for m in until(ws, "stopped")] == ["stopped"]
    assert stt.streams == []


def test_a_turn_without_words_is_discarded():
    client, _, _, start = session(stt=FakeStt(silent=True))
    with client.websocket_connect("/v1/listen", headers=AUTH) as ws:
        ws.send_text(json.dumps(start))
        until(ws, "ready")
        send_audio(ws, tone(0.5))
        send_audio(ws, silence(0.5))
        got = until(ws, "discarded", "final")
    assert got[-1]["type"] == "discarded" and got[-1]["reason"] == "no words"


def test_flush_ends_the_turn_now_and_stop_drops_it():
    client, stt, _, start = session(turn=FakeTurn(0.1))
    with client.websocket_connect("/v1/listen", headers=AUTH) as ws:
        ws.send_text(json.dumps(start))
        until(ws, "ready")
        send_audio(ws, tone(0.5))
        until(ws, "speech_started")
        ws.send_text(json.dumps({"type": "flush"}))
        assert until(ws, "final")[-1]["ended_by"] == "client"
        send_audio(ws, tone(0.5))
        until(ws, "speech_started")
        ws.send_text(json.dumps({"type": "stop"}))
        got = until(ws, "stopped")
    assert [m["type"] for m in got] == ["discarded", "stopped"] and got[0]["reason"] == "stopped"
    assert stt.streams[1].cancelled


def test_pinned_language_reaches_the_stt_and_the_final():
    client, stt, _, start = session(language="zh")
    with client.websocket_connect("/v1/listen", headers=AUTH) as ws:
        ws.send_text(json.dumps(start))
        until(ws, "ready")
        send_audio(ws, tone(0.5))
        send_audio(ws, silence(0.5))
        final = until(ws, "final")[-1]
    assert final["language"] == "zh" and stt.streams[0].language == "zh-CN"


def test_settings_are_validated_and_applied():
    client, _, _, _ = session()
    with client.websocket_connect("/v1/listen", headers=AUTH) as ws:
        ws.send_text(json.dumps({"type": "start", "stop_ms": 3000, "max_silence_ms": 1000}))
        assert "max_silence_ms" in until(ws, "error")[-1]["message"]
        ws.send_text(json.dumps({"type": "start", "start_ms": "soon"}))
        assert "must be a number" in until(ws, "error")[-1]["message"]
        ws.send_bytes(float_to_pcm16(silence(0.1)))
        assert until(ws, "error")[-1]["message"] == "audio before start"
        ws.send_text(json.dumps({"type": "start", "start_ms": 480}))
        assert until(ws, "ready")[-1]["settings"]["start_ms"] == 480
        send_audio(ws, tone(0.4))  # under the new start_ms
        send_audio(ws, silence(0.3))
        ws.send_text(json.dumps({"type": "stop"}))
        assert [m["type"] for m in until(ws, "stopped")] == ["stopped"]


def test_listen_needs_vad_and_turn_detector():
    client = TestClient(create_app(FakeStt(), FakeTts(), "k"))
    with pytest.raises(WebSocketDisconnect) as e:
        with client.websocket_connect("/v1/listen", headers=AUTH) as ws:
            ws.receive_text()
    assert e.value.code == 1011
    assert client.get("/v1/status", headers=AUTH).json()["listen"] == {"available": False}


@pytest.mark.parametrize("text, unfinished", [
    ("The tests passed,", True),
    ("I want you to open the", True),
    ("and then we could, um", True),
    ("好的，然后", True),
    ("我已经修改了，", True),
    ("The tests passed", False),
    ("Open the server file.", False),
    ("好的，我来看一下。", False),
    ("Sandwich", False),
])
def test_sounds_unfinished(text, unfinished):
    assert sounds_unfinished(text) is unfinished


def test_smart_turn_done_but_words_unfinished_holds_the_turn():
    client, stt, _, start = session(stt=FakeStt(suffix=", and"), turn=FakeTurn(0.9))
    with client.websocket_connect("/v1/listen", headers=AUTH) as ws:
        ws.send_text(json.dumps(start))
        until(ws, "ready")
        send_audio(ws, tone(0.5))
        send_audio(ws, silence(0.6))   # past stop_ms, short of hold_ms: still open
        send_audio(ws, tone(0.3))      # the speaker goes on
        send_audio(ws, silence(1.2))   # past hold_ms
        got = until(ws, "final")
    assert [m["type"] for m in got] == ["speech_started", "final"]
    assert got[-1]["ended_by"] == "smart_turn_held" and got[-1]["turn_probability"] == 0.9
    assert len(stt.streams) == 1


def test_the_conversation_reaches_the_stt_of_the_next_turn():
    client, stt, _, start = session()
    with client.websocket_connect("/v1/listen", headers=AUTH) as ws:
        ws.send_text(json.dumps({**start, "context": "the first"}))
        send_audio(ws, tone(0.5))
        send_audio(ws, silence(0.6))
        until(ws, "final")
        ws.send_text(json.dumps({"type": "context", "text": "x" * 3000 + "server.py"}))
        send_audio(ws, tone(0.5))
        send_audio(ws, silence(0.6))
        until(ws, "final")
        ws.send_text(json.dumps({"type": "context", "text": 3}))
        assert until(ws, "error")[-1]["message"] == "context must be text"
    assert stt.contexts[0] == "the first"
    assert stt.contexts[1].endswith("server.py") and len(stt.contexts[1]) == 1000
