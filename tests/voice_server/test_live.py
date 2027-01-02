"""Live mode's service, end to end over WebSockets, with a pretend engine and model server."""
from __future__ import annotations

import base64
import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import numpy as np
import pytest
from starlette.testclient import TestClient
from starlette.websockets import WebSocketDisconnect

from voice_server.live import host
from voice_server.live.app import create_live_app
from voice_server.live.host import Basalt, Engine, HostError
from voice_server.protocol import float_to_pcm16

websockets = pytest.importorskip("websockets")
from websockets.sync.server import serve  # noqa: E402

KEY = "test-key"
AUTH = {"Authorization": f"Bearer {KEY}"}


class FakeEngine:
    """Answers each unit by a script: unit number -> events."""

    def __init__(self, script=None):
        self.script, self.units, self.events, self.inits, self.results = script or {}, [], [], [], []
        self.end_after = None
        self.server = serve(self._talk, "127.0.0.1", 0, max_size=None)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.socket.getsockname()[1]}"
        self.running, self.asked, self.released = True, 0, 0

    async def acquire(self, say):
        self.asked += 1
        say("starting the live model")

    def release(self):
        self.released += 1

    async def close(self):
        pass

    def _talk(self, link):
        self.inits.append(json.loads(link.recv())["payload"])
        link.send(json.dumps({"type": "session.created"}))
        n = 0
        for message in link:
            m = json.loads(message)
            if m["type"] == "input.standalone_event":
                self.events.append(m["content"])
            elif m["type"] == "input.tool_result":
                self.results.append(m["content"]["status"])
            elif m["type"] == "session.close":
                link.send(json.dumps({"type": "session.closed", "reason": "client_closed"}))
                return
            else:
                self.units.append(m["input"])
                for event in self.script.get(n, []):
                    link.send(json.dumps(event))
                link.send(json.dumps({"type": "response.unit.committed", "unit_index": n}))
                n += 1
                if self.end_after == n:
                    self.end_after = None
                    link.send(json.dumps({"type": "session.closed", "reason": "context_full"}))
                    return


def spoken(text, seconds=0.1):
    sound = np.full(int(24000 * seconds), 0.5, "<f4").tobytes()
    return [{"type": "response.spoken.delta", "steps": [{"kind": "text", "text": text}]},
            {"type": "response.spoken.delta", "audio": base64.b64encode(sound).decode()}]


def call(cmd, task=None):
    arguments = {"cmd": cmd} | ({} if task is None else {"task": task})
    return {"type": "response.tool_call.done", "tool_call_id": "t1", "call": {"name": "delegate_task", "arguments": arguments}}


HELLO = np.zeros(2 * 16000, np.float32)  # two units, so the person's first is number 2


def client(engine, **kw):
    return TestClient(create_live_app(engine, KEY, voice=b"RIFF", hello=HELLO, **kw))


def loud(seconds=1.0):
    return float_to_pcm16(np.full(int(seconds * 16000), 0.2, np.float32))


def until(ws, kind):
    """Everything up to the first message of a kind: sound as its length."""
    seen = []
    while True:
        m = ws.receive()
        assert m["type"] == "websocket.send", m
        item = json.loads(m["text"]) if m.get("text") else {"type": "sound", "bytes": len(m["bytes"])}
        seen.append(item)
        if item["type"] == kind:
            return seen


def test_it_needs_the_key():
    with pytest.raises(WebSocketDisconnect) as closed, client(FakeEngine()).websocket_connect("/v1/live"):
        pass
    assert closed.value.code == 1008


def test_a_talk():
    engine = FakeEngine({0: spoken("nobody hears this") + [call("new", "nor this")], 2: spoken("Hi."), 3: [call("new", "Open Safari")]})
    with client(engine).websocket_connect("/v1/live", headers=AUTH) as ws:
        ws.send_json({"type": "start", "picture": "cGlj"})
        assert [m["type"] for m in until(ws, "ready")] == ["loading", "ready"]
        ws.send_bytes(loud())
        assert until(ws, "sound") == [{"type": "say", "text": "Hi."}, {"type": "sound", "bytes": 4800}]
        ws.send_json({"type": "picture", "jpeg": "bmV3"})
        ws.send_json({"type": "tell", "text": 'It says "Hi".'})
        ws.send_bytes(loud(0.5))
        ws.send_bytes(loud(0.5))
        assert until(ws, "do")[-1] == {"type": "do", "cmd": "new", "task": "Open Safari"}
    assert engine.inits[0]["input_mode"] == "omni" and len(engine.units) == 4
    assert engine.units[2]["video_frames"] == ["cGlj"] and engine.units[3]["video_frames"] == ["bmV3"]
    assert len(base64.b64decode(engine.units[3]["audio"])) == 64000
    assert len(engine.events) == 1 and engine.events[0].startswith("[operator] ") and engine.events[0].endswith("\"It says 'Hi'.\"")
    assert engine.released == 1


def test_without_a_picture_it_only_listens():
    engine = FakeEngine()
    with client(engine).websocket_connect("/v1/live", headers=AUTH) as ws:
        ws.send_json({"type": "start"})
        assert until(ws, "ready")[-1]["pictures"] is False
    assert engine.inits[0]["input_mode"] == "audio" and "video_frames" not in engine.units[0]


def test_a_phone_without_hands():
    engine = FakeEngine()
    with client(engine).websocket_connect("/v1/live", headers=AUTH) as ws:
        ws.send_json({"type": "start", "picture": "cGlj", "hands": False})
        until(ws, "ready")
    system = engine.inits[0]["system"]
    assert system["tools"] == [] and "phone" in system["segments"][0]["text"] and engine.inits[0]["fc_duplex"]


def test_a_phone_with_hands():
    engine = FakeEngine({2: [call("new", "What is the weather?")]})
    with client(engine).websocket_connect("/v1/live", headers=AUTH) as ws:
        ws.send_json({"type": "start", "hands": "phone"})
        until(ws, "ready")
        ws.send_bytes(loud())
        assert until(ws, "do")[-1]["task"] == "What is the weather?"
    system = engine.inits[0]["system"]
    assert system["tools"] and "weather" in system["segments"][0]["text"]


def test_the_space_between_pieces():
    engine = FakeEngine({2: spoken("The sign"), 3: spoken("is red.") + spoken("Yes"), 4: spoken(" , it") + spoken("是红色的")})
    with client(engine).websocket_connect("/v1/live", headers=AUTH) as ws:
        ws.send_json({"type": "start"})
        until(ws, "ready")
        for _ in range(3):
            ws.send_bytes(loud())
        said = []
        while len(said) < 5:
            said.append(until(ws, "say")[-1]["text"])
    assert "".join(said) == "The sign is red. Yes , it是红色的"


def test_a_call_that_makes_no_sense_is_dropped():
    engine = FakeEngine({2: [call("new"), call("answer", "yes"), {"type": "response.tool_call.done", "tool_call_id": "t"}, call("stop")]})
    with client(engine).websocket_connect("/v1/live", headers=AUTH) as ws:
        ws.send_json({"type": "start"})
        until(ws, "ready")
        ws.send_bytes(loud())
        assert until(ws, "do") == [{"type": "do", "cmd": "stop", "task": ""}]
    assert engine.results[:3] == ["error"] * 3


def test_a_session_that_ends_is_taken_up_again():
    engine = FakeEngine({2: spoken("Hi.")})
    engine.end_after = 3
    with client(engine).websocket_connect("/v1/live", headers=AUTH) as ws:
        ws.send_json({"type": "start"})
        until(ws, "ready")
        ws.send_bytes(loud())
        until(ws, "ready")
        ws.send_bytes(loud())
        assert until(ws, "say")[-1]["text"] == "Hi."
    assert len(engine.inits) == 2 and engine.asked == 1


def test_it_hangs_up_when_nobody_talks():
    with client(FakeEngine(), quiet_for=0.2).websocket_connect("/v1/live", headers=AUTH) as ws:
        ws.send_json({"type": "start"})
        assert "nobody" in until(ws, "closed")[-1]["message"]


def test_one_at_a_time():
    app = client(FakeEngine())
    with app.websocket_connect("/v1/live", headers=AUTH) as ws:
        ws.send_json({"type": "start"})
        until(ws, "ready")
        with app.websocket_connect("/v1/live", headers=AUTH) as other, pytest.raises(WebSocketDisconnect) as closed:
            other.receive_text()
        assert closed.value.code == 1013


# ------------------------------------------------------------- sharing the cards
@pytest.fixture
def basalt():
    class Handler(BaseHTTPRequestHandler):
        state = {"loaded": ["Qwen4"], "in_flight": 1, "asked": 0, "unloaded": [], "last": 0}

        def _answer(self, body):
            data = json.dumps(body).encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            s = self.state
            s["asked"] += 1
            if s["asked"] > 1:
                s["in_flight"] = 0
            self._answer({"models": [{"id": m, "status": {"value": "loaded"}} for m in s["loaded"]] + [{"id": "x", "status": {"value": "unloaded"}}],
                          "loading": False, "activity": {"in_flight": s["in_flight"], "last_request_at": s.get("last", 0)}})

        def do_POST(self):
            model = json.loads(self.rfile.read(int(self.headers["Content-Length"])))["model"]
            self.state["unloaded"].append(model)
            self.state["loaded"].remove(model)
            self._answer({})

        def log_message(self, *_):
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    yield f"http://127.0.0.1:{server.server_port}", Handler.state
    server.shutdown()


async def test_room_is_made_once_nobody_is_being_answered(basalt):
    url, state = basalt
    said = []
    await Basalt(url, None).make_room(10, said.append)
    assert state["unloaded"] == ["Qwen4"] and state["asked"] == 2 and said


async def test_a_model_in_use_a_moment_ago_is_left(basalt):
    url, state = basalt
    state |= {"in_flight": 0, "last": time.time()}
    with pytest.raises(HostError, match="busy"):
        await Basalt(url, None).make_room(-1, quiet=60)
    state["last"] = time.time() - 61
    await Basalt(url, None).make_room(-1, quiet=60)
    assert state["unloaded"] == ["Qwen4"]


async def test_a_busy_model_server_is_left_alone(basalt):
    url, state = basalt
    with pytest.raises(HostError, match="busy"):
        await Basalt(url, None).make_room(-1)
    assert not state["unloaded"]


async def test_no_model_server_is_no_problem():
    await Basalt("http://127.0.0.1:9", None).make_room(0)
    await Basalt("", None).make_room(0)


CHILD = """
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def _ok(self):
        b = b'{"success": true}'; self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self): self._ok()
    def do_POST(self): self.rfile.read(int(self.headers["Content-Length"])); self._ok()
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
"""


async def test_the_engine_comes_and_goes(monkeypatch, unused_tcp_port):
    monkeypatch.setattr(host, "_die_with_parent", lambda: None)  # Linux only
    port = unused_tcp_port
    engine = Engine([sys.executable, "-c", CHILD, str(port)], f"http://127.0.0.1:{port}", Basalt("", None), grace=0.05)
    said = []
    await engine.acquire(said.append)
    assert engine.running and said[-1] == "starting the live model"
    engine.release()
    await engine.acquire(said.append)  # back in time
    assert engine.running and len(said) == 2
    engine.release()
    await engine._leaving
    assert not engine.running


async def test_an_engine_that_dies_says_so(monkeypatch, unused_tcp_port):
    monkeypatch.setattr(host, "_die_with_parent", lambda: None)
    engine = Engine([sys.executable, "-c", ""], f"http://127.0.0.1:{unused_tcp_port}", Basalt("", None))
    with pytest.raises(HostError, match="stopped while starting"):
        await engine.acquire(lambda _: None)
