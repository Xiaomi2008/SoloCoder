"""The graphics cards, shared: MiniCPM-o's engine comes up beside Basalt, and goes again.

Basalt fills its cards with whatever model runs. It sizes a model to the memory that is
free when it loads, so the order does it: unload Basalt's model, start the engine, and
the next request to Basalt loads its model into what is left. Afterwards the engine stops
and that smaller load is unloaded too, so the next one is full size.
"""
from __future__ import annotations

import asyncio
import contextlib
import ctypes
import json
import os
import signal
import time
import urllib.error
import urllib.request
from collections.abc import Callable
from typing import Any


class HostError(RuntimeError):
    """Live mode cannot start; the message is for the person."""


def _die_with_parent() -> None:
    ctypes.CDLL(None).prctl(1, signal.SIGKILL)  # PR_SET_PDEATHSIG


def _http(url: str, body: dict | None, key: str | None, timeout: float) -> dict[str, Any]:
    headers = {"Content-Type": "application/json"}
    if key:
        headers["Authorization"] = f"Bearer {key}"
    request = urllib.request.Request(url, None if body is None else json.dumps(body).encode(), headers)
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            return json.loads(response.read() or b"{}")
    except urllib.error.HTTPError as error:
        raise HostError(f"{url.rsplit('/', 1)[-1]}: HTTP {error.code}") from None
    except (OSError, ValueError) as error:
        raise HostError(f"{url}: {error}") from None


class Basalt:
    """The model server next door, or nothing at all when there is none."""

    def __init__(self, url: str | None, key: str | None) -> None:
        self.url, self.key = (url or "").rstrip("/"), key

    async def _call(self, path: str, body: dict | None = None, timeout: float = 60) -> dict[str, Any]:
        return await asyncio.to_thread(_http, self.url + path, body, self.key, timeout)

    async def make_room(self, wait: float, say: Callable[[str], None] = lambda _: None, quiet: float = 0) -> None:
        """Unload what is loaded, once nobody is being answered, nor was in the last ``quiet`` seconds."""
        if not self.url:
            return
        until = time.monotonic() + wait
        while True:
            try:
                status = await self._call("/v1/status", timeout=10)
            except HostError:
                return  # not running: nothing in the way
            loaded = [m["id"] for m in status.get("models", []) if _is_loaded(m.get("status"))]
            if not loaded and not status.get("loading"):
                return
            activity = status.get("activity") or {}
            rested = time.time() - (activity.get("last_request_at") or 0) >= quiet
            if not status.get("loading") and not activity.get("in_flight") and rested:
                for model in loaded:
                    await self._call("/v1/unload", {"model": model}, timeout=120)
                return
            if time.monotonic() > until:
                raise HostError("the model server is busy with another answer. Try again when it is done")
            say("waiting for another answer to finish")
            await asyncio.sleep(5 if quiet else 1)


def _is_loaded(status: Any) -> bool:
    value = status.get("value") if isinstance(status, dict) else status
    return value not in (None, "unloaded", "available", "failed")


class Engine:
    """llama.cpp-omni's server as a child process: up while someone talks, and a while after."""

    def __init__(self, command: list[str], url: str, basalt: Basalt, *, env: dict[str, str] | None = None,
                 grace: float = 90, start_within: float = 180) -> None:
        self.command, self.url, self.basalt = command, url.rstrip("/"), basalt
        self.env, self.grace, self.start_within = env, grace, start_within
        self._process: asyncio.subprocess.Process | None = None
        self._lock = asyncio.Lock()
        self._leaving: asyncio.Task | None = None

    @property
    def running(self) -> bool:
        return self._process is not None and self._process.returncode is None

    async def acquire(self, say: Callable[[str], None]) -> None:
        if self._leaving is not None:
            self._leaving.cancel()
            self._leaving = None
        async with self._lock:
            if self.running:
                return
            say("making room on the graphics cards")
            await self.basalt.make_room(120, say)
            say("starting the live model")
            for attempt in (1, 2):
                try:
                    return await self._start()
                except HostError:
                    await self._stop()
                    if attempt == 2:
                        raise
                    await self.basalt.make_room(30, say)  # it may have come back meanwhile

    async def _start(self) -> None:
        self._process = await asyncio.create_subprocess_exec(
            *self.command, env=self.env, stdin=asyncio.subprocess.DEVNULL, preexec_fn=_die_with_parent,
            # It writes down what is said. That is nobody's business once it works.
            **({} if os.environ.get("LIVE_ENGINE_LOG") else {"stdout": asyncio.subprocess.DEVNULL, "stderr": asyncio.subprocess.DEVNULL}))
        until = time.monotonic() + self.start_within
        while True:
            if not self.running:
                raise HostError("the live model stopped while starting")
            try:
                await asyncio.to_thread(_http, self.url + "/health", None, None, 2)
                break
            except HostError:
                if time.monotonic() > until:
                    raise HostError("the live model did not start in time") from None
                await asyncio.sleep(0.3)
        answer = await asyncio.to_thread(_http, self.url + "/v1/stream/omni_init", {
            "media_type": 2, "duplex_mode": True, "use_tts": True, "fc_mode": True, "output_dir": "/tmp/solocoder-live",
        }, None, self.start_within)
        if not answer.get("success"):
            raise HostError("the live model did not fit on the graphics cards")

    async def _stop(self) -> None:
        process, self._process = self._process, None
        if process is None or process.returncode is not None:
            return
        process.terminate()
        try:
            await asyncio.wait_for(process.wait(), 5)
        except asyncio.TimeoutError:
            process.kill()
            await process.wait()

    def release(self) -> None:
        """Nobody is talking. Stay a while: people turn it off and on again."""
        if self._leaving is None or self._leaving.done():
            self._leaving = asyncio.create_task(self._leave())

    async def _leave(self) -> None:
        await asyncio.sleep(self.grace)
        async with self._lock:
            await self._stop()
            # Whoever goes on working without the talk keeps the model until they rest: between
            # two of a run's requests nothing is in flight either.
            with contextlib.suppress(HostError):
                await self.basalt.make_room(6 * 3600, quiet=60)

    async def close(self) -> None:
        if self._leaving is not None:
            self._leaving.cancel()
        await self._stop()
