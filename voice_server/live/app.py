"""The live service's routes. Protocol: voice_server/README.md, "Live mode"."""
from __future__ import annotations

import contextlib
import hmac
from typing import Any

import numpy as np
from starlette.applications import Starlette
from starlette.requests import HTTPConnection, Request
from starlette.responses import JSONResponse
from starlette.routing import Route, WebSocketRoute
from starlette.websockets import WebSocket, WebSocketDisconnect

from ..app import CLOSE_UNAUTHORIZED
from .host import Engine
from .session import QUIET_FOR, LiveSession

#: The engine holds one conversation at a time, and one is running.
CLOSE_BUSY = 1013


def create_live_app(engine: Engine, api_key: str | None, *, voice: bytes, hello: np.ndarray,
                    quiet_for: float = QUIET_FOR) -> Starlette:
    talking: list[Any] = []

    def authorized(conn: HTTPConnection) -> bool:
        header = conn.headers.get("authorization", "")
        return not api_key or hmac.compare_digest(header.encode(), f"Bearer {api_key}".encode())

    async def healthz(_: Request) -> JSONResponse:
        return JSONResponse({"ok": True})

    async def status(request: Request) -> JSONResponse:
        if not authorized(request):
            return JSONResponse({"error": "unauthorized"}, status_code=401)
        return JSONResponse({"engine": "up" if engine.running else "down", "talking": bool(talking)})

    async def live_socket(ws: WebSocket) -> None:
        if not authorized(ws):
            await ws.close(code=CLOSE_UNAUTHORIZED)
            return
        await ws.accept()
        if talking:
            await ws.close(code=CLOSE_BUSY, reason="live mode is in use on another device")
            return
        talking.append(ws)
        try:
            await LiveSession(ws, engine, voice=voice, hello=hello, quiet_for=quiet_for).run()
        finally:
            talking.clear()
            with contextlib.suppress(RuntimeError, WebSocketDisconnect):  # gone already
                await ws.close()

    @contextlib.asynccontextmanager
    async def lifespan(_: Starlette):
        try:
            yield
        finally:
            await engine.close()

    return Starlette(lifespan=lifespan, routes=[
        Route("/healthz", healthz),
        Route("/v1/live/status", status),
        WebSocketRoute("/v1/live", live_socket),
    ])
