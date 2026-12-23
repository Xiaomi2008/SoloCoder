"""The speech server's protocol, end to end over WebSockets, with fake engines."""
from __future__ import annotations

import json

import numpy as np
import pytest
from starlette.testclient import TestClient
from starlette.websockets import WebSocketDisconnect

from voice_server.app import create_app
from voice_server.fakes import FakeStt, FakeTts
from voice_server.protocol import STT_SAMPLE_RATE, float_to_pcm16

KEY = "test-key"
AUTH = {"Authorization": f"Bearer {KEY}"}


@pytest.fixture
def engines():
    return FakeStt(), FakeTts()


@pytest.fixture
def client(engines):
    return TestClient(create_app(*engines, api_key=KEY))


def pcm(seconds: float) -> bytes:
    return float_to_pcm16(np.zeros(int(seconds * STT_SAMPLE_RATE), np.float32))


def recv(ws) -> dict:
    return json.loads(ws.receive_text())


# ---------------------------------------------------------------- auth and status
def test_healthz_needs_no_key(client):
    assert client.get("/healthz").json() == {"ok": True}


def test_status_needs_the_key(client):
    assert client.get("/v1/status").status_code == 401
    body = client.get("/v1/status", headers=AUTH).json()
    assert body["tts"]["voices"] == ["aiden", "serena"]
    assert body["stt"]["sample_rate"] == 16000


@pytest.mark.parametrize("path", ["/v1/stt", "/v1/tts"])
def test_sockets_refuse_a_wrong_key(client, path):
    with pytest.raises(WebSocketDisconnect) as e:
        with client.websocket_connect(path, headers={"Authorization": "Bearer nope"}) as ws:
            ws.receive_text()
    assert e.value.code == 1008


def test_no_key_configured_means_open(engines):
    with TestClient(create_app(*engines, api_key=None)).websocket_connect("/v1/tts") as ws:
        ws.send_text(json.dumps({"type": "speak", "id": "a", "text": "hi"}))
        assert recv(ws)["type"] == "start"


# ---------------------------------------------------------------- speech to text
def test_stt_utterance_partials_then_final(client, engines):
    with client.websocket_connect("/v1/stt", headers=AUTH) as ws:
        ws.send_text(json.dumps({"type": "start", "language": "auto"}))
        assert recv(ws) == {"type": "ready", "language": "auto"}
        ws.send_bytes(pcm(0.5))
        ws.send_bytes(pcm(0.5))
        assert recv(ws) == {"type": "partial", "text": "w1"}
        assert recv(ws) == {"type": "partial", "text": "w1 w2"}
        ws.send_text(json.dumps({"type": "end"}))
        final = recv(ws)
    assert final["type"] == "final"
    assert final["text"] == "w1 w2 (1000 ms, auto)"
    assert final["language"] == "en" and final["audio_ms"] == 1000
    assert engines[0].streams[0].language == "auto"


def test_stt_pinned_chinese_and_a_second_utterance_on_the_same_socket(client, engines):
    with client.websocket_connect("/v1/stt", headers=AUTH) as ws:
        for _ in range(2):
            ws.send_text(json.dumps({"type": "start", "language": "zh"}))
            assert recv(ws)["type"] == "ready"
            ws.send_bytes(pcm(0.25))
            assert recv(ws)["type"] == "partial"
            ws.send_text(json.dumps({"type": "end"}))
            final = recv(ws)
            assert final["language"] == "zh" and final["text"].startswith("你好")
    assert [s.language for s in engines[0].streams] == ["zh-CN", "zh-CN"]


def test_stt_cancel_and_restart_drop_the_old_utterance(client, engines):
    with client.websocket_connect("/v1/stt", headers=AUTH) as ws:
        ws.send_text(json.dumps({"type": "start"}))
        recv(ws)
        ws.send_text(json.dumps({"type": "start"}))  # a new start drops the first
        recv(ws)
        ws.send_text(json.dumps({"type": "cancel"}))
        assert recv(ws) == {"type": "cancelled"}
    assert [s.cancelled for s in engines[0].streams] == [True, True]


@pytest.mark.parametrize("send, message", [
    (lambda ws: ws.send_bytes(pcm(0.1)), "audio before start"),
    (lambda ws: ws.send_text(json.dumps({"type": "end"})), "end without start"),
    (lambda ws: ws.send_text(json.dumps({"type": "start", "language": "fr"})), "language must be"),
    (lambda ws: ws.send_text("not json"), "JSON"),
    (lambda ws: ws.send_text(json.dumps({"type": "dance"})), "unknown message type"),
])
def test_stt_errors_keep_the_socket_open(client, send, message):
    with client.websocket_connect("/v1/stt", headers=AUTH) as ws:
        send(ws)
        err = recv(ws)
        assert err["type"] == "error" and message in err["message"]
        ws.send_text(json.dumps({"type": "start"}))
        assert recv(ws)["type"] == "ready"


# ---------------------------------------------------------------- text to speech
def collect(ws) -> tuple[dict, list[bytes], dict]:
    start = recv(ws)
    audio = []
    while True:
        msg = ws.receive()
        if msg.get("bytes") is not None:
            audio.append(msg["bytes"])
        else:
            return start, audio, json.loads(msg["text"])


def test_tts_streams_audio_between_start_and_end(client, engines):
    with client.websocket_connect("/v1/tts", headers=AUTH) as ws:
        ws.send_text(json.dumps({"type": "speak", "id": "s1", "text": "one two three", "voice": "aiden"}))
        start, audio, end = collect(ws)
    assert start == {"type": "start", "id": "s1", "sample_rate": 24000, "language": "en"}
    assert len(audio) == 3 and all(len(a) == 2 * 2400 for a in audio)
    assert end["type"] == "end" and end["id"] == "s1" and end["audio_ms"] == 300
    assert engines[1].calls == [("one two three", "English", "aiden")]


def test_tts_auto_language_and_default_voice(client, engines):
    with client.websocket_connect("/v1/tts", headers=AUTH) as ws:
        ws.send_text(json.dumps({"type": "speak", "id": "z", "text": "我改了 server.py", "language": "auto"}))
        start, _, end = collect(ws)
    assert start["language"] == "zh" and end["type"] == "end"
    assert engines[1].calls == [("我改了 server.py", "Chinese", "aiden")]


def test_tts_queued_sentences_play_in_order(client):
    with client.websocket_connect("/v1/tts", headers=AUTH) as ws:
        for i in range(3):
            ws.send_text(json.dumps({"type": "speak", "id": f"s{i}", "text": "a b"}))
        ids = [(collect(ws)[0]["id"]) for _ in range(3)]
    assert ids == ["s0", "s1", "s2"]


def test_tts_cancel_stops_the_current_sentence_and_drops_the_queue():
    tts = FakeTts(chunk_delay=0.05)
    client = TestClient(create_app(FakeStt(), tts, api_key=KEY))
    with client.websocket_connect("/v1/tts", headers=AUTH) as ws:
        ws.send_text(json.dumps({"type": "speak", "id": "long", "text": " ".join(["w"] * 200)}))
        ws.send_text(json.dumps({"type": "speak", "id": "next", "text": "never said"}))
        assert recv(ws)["id"] == "long"
        assert ws.receive().get("bytes")  # audio is flowing
        ws.send_text(json.dumps({"type": "cancel"}))
        msgs = []
        while True:
            msg = ws.receive()
            if msg.get("text"):
                msgs.append(json.loads(msg["text"]))
                if {m.get("id") for m in msgs if m["type"] == "cancelled"} >= {"long", "next"}:
                    break
    long = next(m for m in msgs if m.get("id") == "long")
    assert long["audio_ms"] < 200 * 100  # stopped early
    assert len(tts.calls) == 1  # the queued sentence was never synthesized


@pytest.mark.parametrize("speak, message", [
    ({"text": "hi"}, "needs an id"),
    ({"id": "a", "text": "   "}, "nothing to say"),
    ({"id": "a", "text": "x" * 2001}, "over 2000"),
    ({"id": "a", "text": "hi", "voice": "nobody"}, "unknown voice"),
    ({"id": "a", "text": "hi", "language": "de"}, "language must be"),
])
def test_tts_rejects_bad_speak(client, speak, message):
    with client.websocket_connect("/v1/tts", headers=AUTH) as ws:
        ws.send_text(json.dumps({"type": "speak", **speak}))
        err = recv(ws)
        assert err["type"] == "error" and message in err["message"]
