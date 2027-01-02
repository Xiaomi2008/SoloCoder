"""One live conversation: the client's sound and pictures in, speech and requests out.

The engine wants exactly one second of sound with each picture, and answers each such
unit. The client sends sound as it comes, and a picture when it has a new one.
"""
from __future__ import annotations

import asyncio
import base64
import contextlib
import json
import time
from collections import deque
from pathlib import Path
from typing import Any

import numpy as np
import websockets

from ..protocol import STT_SAMPLE_RATE, float_to_pcm16, pcm16_to_float
from ..sockets import Outbox, messages
from .host import Engine, HostError

HERE = Path(__file__).parent
PROMPT = (HERE / "prompt.md").read_text(encoding="utf-8").strip()
#: By what the client says of its `hands`: true (or nothing) is a Mac, "phone" a phone that
#: searches and sets timers, false one that only talks and looks.
PROMPTS = {True: PROMPT, "phone": (HERE / "phone-hands.md").read_text(encoding="utf-8").strip(),
           False: (HERE / "phone.md").read_text(encoding="utf-8").strip()}
UNIT = STT_SAMPLE_RATE
#: Units sent and not answered: from here on, silent ones are left out until it has caught up.
BEHIND = 3
SILENCE = 0.004
#: Said by nobody for this long: hang up, the cards are wanted.
QUIET_FOR = 15 * 60.0

#: How it is told to say something. Shorter wordings were at times not spoken, and without the
#: second sentence each came with a request of its own.
NEWS = ("[operator] Read this aloud now, word for word, in the language it is written in. "
        'It is news, not a request: do not call delegate_task. "{}"')
#: For a phone's operator, which asks things such as which city: without this the answer went nowhere.
QUESTION = (' It is a question to the user. When their next words answer it, call delegate_task once with cmd "also" '
            'and those words as the task. After that, answer questions about the picture yourself again.')

TOOL = {"type": "function", "function": {
    "name": "delegate_task",
    "description": "Hand the user's whole request to the computer operator, or steer it. Call it once, when the user has finished saying it.",
    "parameters": {"type": "object", "required": ["cmd"], "properties": {
        "cmd": {"type": "string", "enum": ["new", "replace", "stop", "also"],
                "description": "new: a request; replace: drop everything, do this instead; stop: stop everything; also: more detail for the current request"},
        "task": {"type": "string", "description": "The whole request in the user's own words, every step of it in order, with every name, number and text. Empty for stop."},
    }},
}}

#: The phone's is not a computer's.
PHONE_TOOL = json.loads(json.dumps(TOOL).replace("the computer operator", "the operator"))


def _b64(data: bytes) -> str:
    return base64.b64encode(data).decode()


def joined(before: str, text: str) -> str:
    """The engine drops the space between two pieces of English."""
    apart = before.isascii() and (before.isalnum() or before in ",.!?;:") and text[0].isascii() and text[0].isalnum()
    return " " + text if before and apart else text


class EngineLost(RuntimeError):
    pass


class LiveSession:
    def __init__(self, ws: Any, engine: Engine, *, voice: bytes, hello: np.ndarray, quiet_for: float = QUIET_FOR) -> None:
        self.ws, self.engine, self.voice, self.hello, self.quiet_for = ws, engine, voice, hello, quiet_for
        self.out = Outbox(ws)
        self.picture: str | None = None
        self.hands: bool | str = True
        self.sound = np.zeros(0, np.float32)
        self.news: deque[str] = deque()
        self.sent = self.done = 0
        self.muted = False
        self._more = asyncio.Event()
        self._answered = asyncio.Event()
        self._last_words = time.monotonic()
        self._tail = ""

    def _loading(self, what: str) -> None:
        self.out.put({"type": "loading", "what": what})

    async def run(self) -> None:
        reader = talker = None
        try:
            async for kind, data in messages(self.ws):
                if kind == "json" and data.get("type") == "start":
                    if talker is None:
                        self.picture = data.get("picture") or None
                        hands = data.get("hands", True)
                        self.hands = hands if hands in ("phone", False) else True
                        talker = asyncio.create_task(self._talk())
                        reader = asyncio.create_task(self._read())
                        break
                elif kind != "bytes":
                    self.out.put({"type": "error", "message": "start first"})
            if talker is None:
                return
            await asyncio.wait({talker, reader}, return_when=asyncio.FIRST_COMPLETED)
            if talker.done() and (error := talker.exception()) is not None:
                why = str(error) if isinstance(error, HostError) else "the live model stopped"
                self.out.put({"type": "closed", "message": why})
                if not isinstance(error, (HostError, EngineLost)):
                    print(f"[live] {type(error).__name__}: {error}", flush=True)
        finally:
            for task in (talker, reader):
                if task is not None:
                    task.cancel()
                    with contextlib.suppress(asyncio.CancelledError, Exception):
                        await task
            self.engine.release()
            await self.out.close()

    async def _read(self) -> None:
        async for kind, data in messages(self.ws):
            if kind == "bytes":
                # Never more than a few seconds behind: what was said while loading is old.
                self.sound = np.concatenate([self.sound, pcm16_to_float(data)])[-5 * UNIT:]
            elif kind == "json" and data.get("type") == "picture":
                self.picture = data.get("jpeg") or self.picture
            elif kind == "json" and data.get("type") == "tell":
                if text := str(data.get("text") or "").strip():
                    self.news.append(text[:600].replace('"', "'"))
            elif kind == "json" and data.get("type") == "stop":
                return
            else:
                self.out.put({"type": "error", "message": "unknown message"})
            self._more.set()

    async def _talk(self) -> None:
        await self.engine.acquire(self._loading)
        lost = 0
        while True:
            began = time.monotonic()
            try:
                if await self._converse():
                    return
            except (websockets.WebSocketException, OSError, EngineLost) as error:
                print(f"[live] the engine ended the session: {error}", flush=True)
                lost = 1 if time.monotonic() - began > 30 else lost + 1
                if lost > 2:
                    raise EngineLost(str(error)) from None
                if not self.engine.running:
                    await self.engine.acquire(self._loading)
                await asyncio.sleep(0.3)

    async def _converse(self) -> bool:
        """One session with the engine. True when it is time to hang up for good."""
        pictures = self.picture is not None
        url = self.engine.url.replace("http", "ws", 1) + "/backend"
        async with websockets.connect(url, max_size=None, open_timeout=20) as link:
            await link.send(json.dumps({"type": "session.init", "payload": {
                "mode": "full_duplex", "fc_duplex": True, "input_mode": "omni" if pictures else "audio",
                "generate_audio": True, "decode_mode": "greedy",
                "tts_prompt_audio": {"source": "base64", "format": "wav", "data": _b64(self.voice)},
                "system": {"segments": [{"kind": "text", "text": PROMPTS[self.hands]}], "tools": [PHONE_TOOL if self.hands == "phone" else TOOL] if self.hands else []},
            }}))
            first = json.loads(await asyncio.wait_for(link.recv(), 60))
            if first.get("type") != "session.created":
                raise EngineLost(str(first.get("reason") or first.get("type")))
            self.sent = self.done = 0
            self._tail = ""
            hear = asyncio.create_task(self._hear(link))
            try:
                # The first words of a session now and then make it act on what is on the
                # screen. So those are ours, and nobody hears the answer.
                self.muted = True
                for start in range(0, len(self.hello), UNIT):
                    await self._send(link, self.hello[start:start + UNIT], pictures)
                    await self._until_answered(hear, 0)
                self.muted = False
                self.sound = self.sound[:0]
                self._last_words = time.monotonic()
                self.out.put({"type": "ready", "pictures": pictures})
                while True:
                    if hear.done():
                        hear.result()
                    if time.monotonic() - self._last_words > self.quiet_for:
                        self.out.put({"type": "closed", "message": "nobody said anything for a while, so live mode went off"})
                        return True
                    if len(self.sound) < UNIT:
                        self._more.clear()
                        with contextlib.suppress(asyncio.TimeoutError):
                            await asyncio.wait_for(self._more.wait(), 1)
                        continue
                    unit, self.sound = self.sound[:UNIT], self.sound[UNIT:]
                    if self.sent - self.done >= BEHIND:
                        if not self.news and float(np.sqrt(np.mean(unit * unit))) < SILENCE:
                            continue
                        await self._until_answered(hear, BEHIND)
                    while self.news:
                        await link.send(json.dumps({"type": "input.standalone_event", "content": self._news(self.news.popleft()),
                                                    "event_id": f"n{self.sent}"}))
                    await self._send(link, unit, pictures)
            finally:
                hear.cancel()
                with contextlib.suppress(asyncio.CancelledError, Exception):
                    await hear
                with contextlib.suppress(Exception):
                    await link.send(json.dumps({"type": "session.close"}))

    def _news(self, text: str) -> str:
        asks = self.hands == "phone" and text.endswith(("?", "？"))
        return NEWS.format(text) + (QUESTION if asks else "")

    async def _send(self, link: Any, unit: np.ndarray, pictures: bool) -> None:
        if len(unit) < UNIT:
            unit = np.pad(unit, (0, UNIT - len(unit)))
        body: dict[str, Any] = {"audio": _b64(unit.astype("<f4").tobytes()), "input_id": f"u{self.sent}"}
        if pictures:
            body["video_frames"] = [self.picture]
        self.sent += 1
        await link.send(json.dumps({"type": "input.append", "input": body}))

    async def _until_answered(self, hear: asyncio.Task, behind: int) -> None:
        until = time.monotonic() + 30
        while self.sent - self.done > behind:
            if hear.done():
                hear.result()
                raise EngineLost("closed")
            if time.monotonic() > until:
                raise EngineLost("no answer")
            self._answered.clear()
            with contextlib.suppress(asyncio.TimeoutError):
                await asyncio.wait_for(self._answered.wait(), 0.5)

    async def _hear(self, link: Any) -> None:
        async for message in link:
            event = json.loads(message)
            kind = event.get("type")
            if kind == "response.unit.committed":
                self.done += 1
                self._answered.set()
            elif kind == "response.spoken.delta":
                if self.muted:
                    continue
                self._last_words = time.monotonic()
                if text := "".join(step.get("text", "") for step in event.get("steps") or []):
                    self.out.put({"type": "say", "text": joined(self._tail, text)})
                    self._tail = text[-1]
                if audio := event.get("audio"):
                    self.out.put(float_to_pcm16(np.frombuffer(base64.b64decode(audio), "<f4")))
            elif kind == "response.spoken.end" and event.get("reason") == "turn_eos" and not self.muted:
                self._tail = ""
                self.out.put({"type": "said"})
            elif kind == "response.tool_call.done":
                call = (event.get("call") or {}).get("arguments") or {}
                command, task = call.get("cmd"), str(call.get("task") or "").strip()
                good = command == "stop" or (command in ("new", "replace", "also") and task)
                if good and not self.muted:
                    self._last_words = time.monotonic()
                    self.out.put({"type": "do", "cmd": command, "task": "" if command == "stop" else task})
                await link.send(json.dumps({"type": "input.tool_result", "tool_call_id": event.get("tool_call_id"),
                                            "content": {"status": "queued" if good else "error"}}))
            elif kind == "session.closed":
                raise EngineLost(str(event.get("reason")))
        raise EngineLost("closed")
