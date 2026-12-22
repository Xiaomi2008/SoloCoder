"""Small helpers every WebSocket route shares: ordered sending and message decoding."""
from __future__ import annotations

import asyncio
import contextlib
import json
from typing import Any

from starlette.websockets import WebSocket, WebSocketDisconnect


class Outbox:
    """Every message a socket sends goes through one task, so worker threads' partials,
    replies and audio leave in the order they were queued."""

    def __init__(self, ws: WebSocket):
        self.ws = ws
        self.queue: asyncio.Queue[Any] = asyncio.Queue()
        self.task = asyncio.create_task(self._send())

    def put(self, item: dict | bytes) -> None:
        self.queue.put_nowait(item)

    async def _send(self) -> None:
        with contextlib.suppress(WebSocketDisconnect, RuntimeError):
            while True:
                item = await self.queue.get()
                if isinstance(item, bytes):
                    await self.ws.send_bytes(item)
                else:
                    await self.ws.send_text(json.dumps(item, ensure_ascii=False))

    async def close(self) -> None:
        while not self.queue.empty() and not self.task.done():
            await asyncio.sleep(0.005)
        self.task.cancel()
        with contextlib.suppress(asyncio.CancelledError):
            await self.task


async def messages(ws: WebSocket):
    """Yield ("bytes", data) or ("json", dict) until the client goes; bad JSON yields ("bad", text)."""
    while True:
        msg = await ws.receive()
        if msg["type"] == "websocket.disconnect":
            return
        if msg.get("bytes") is not None:
            yield "bytes", msg["bytes"]
        elif msg.get("text") is not None:
            try:
                data = json.loads(msg["text"])
                yield ("json", data) if isinstance(data, dict) else ("bad", msg["text"])
            except json.JSONDecodeError:
                yield "bad", msg["text"]
