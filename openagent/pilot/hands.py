"""The Swift helper that sees the screen and moves the mouse (``macapp/.../Hands``)."""

from __future__ import annotations

import asyncio
import itertools
import json
import logging
import os
import sys
import time
from collections.abc import Callable
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

logger = logging.getLogger("openagent.pilot")

#: A picture is most of a megabyte on one line.
_LINE_LIMIT = 32 * 1024 * 1024
_TIMEOUT = 20.0
#: Pictures are squeezed into a square this wide. Qwen's points are thousandths of
#: the picture, but on a wide one it now and then counts ``x`` in thousandths of the
#: *height*, and lands half as far again to the right. In a square both are the same.
SIDE = 1408


class HandsError(RuntimeError):
    """The helper is missing, not allowed, or did not do it; the message is for the person."""


@dataclass
class Look:
    """One picture of the screen, and where it is in the Mac's own coordinates."""

    jpeg: str
    screen: tuple[float, float, float, float]
    front: dict[str, Any] = field(default_factory=dict)
    #: The share of the screen that is different from the look before.
    changed: float = 1.0
    #: The last second as an MP4 (base64), when it was asked for and there was one.
    clip: str = ""
    #: ``time.monotonic()`` when it was taken.
    at: float = 0.0

    def point(self, grid: tuple[float, float]) -> tuple[float, float]:
        x, y, width, height = self.screen
        # The far edge is one point past the screen.
        return x + min(grid[0] / 1000, 0.9995) * width, y + min(grid[1] / 1000, 0.9995) * height


def helper_path() -> Path | None:
    """In the app the app says where; in a checkout, the newest build."""
    if named := os.environ.get("OPENAGENT_HANDS"):
        return Path(named) if Path(named).is_file() else None
    build = Path(__file__).resolve().parents[2] / "macapp" / "AgentClient" / ".build"
    built = [p for kind in ("release", "debug") if (p := build / kind / "solocoder-hands").is_file()]
    return max(built, key=lambda p: p.stat().st_mtime, default=None)


def available() -> bool:
    return sys.platform == "darwin" and helper_path() is not None


def _finish(process: asyncio.subprocess.Process) -> None:
    if process.returncode is None:
        process.kill()


class Hands:
    """The helper process, started when first needed and again if it has died."""

    def __init__(self, command: list[str] | None = None) -> None:
        self._command = command
        self._process: asyncio.subprocess.Process | None = None
        self._reader: asyncio.Task | None = None
        self._waiting: dict[int, asyncio.Future] = {}
        self._ids = itertools.count(1)
        self._starting = asyncio.Lock()
        #: Called with "stop" (Esc twice) or "takeover" (the person's mouse or keys).
        self.on_person: Callable[[str], None] | None = None

    async def _start(self) -> asyncio.subprocess.Process:
        async with self._starting:
            if self._process is not None and self._process.returncode is None:
                return self._process
            command = self._command or ([str(path)] if (path := helper_path()) else None)
            if command is None:
                raise HandsError("This SoloCoder has no part that can work the screen.")
            self._process = await asyncio.create_subprocess_exec(
                *command, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.DEVNULL, limit=_LINE_LIMIT,
            )
            self._reader = asyncio.create_task(self._read(self._process))
            return self._process

    async def _read(self, process: asyncio.subprocess.Process) -> None:
        assert process.stdout is not None
        try:
            while line := await process.stdout.readline():
                message = json.loads(line)
                if event := message.get("event"):
                    if self.on_person is not None:
                        self.on_person(event)
                elif (future := self._waiting.pop(message.get("id"), None)) and not future.done():
                    future.set_result(message)
        except (ValueError, ConnectionError):
            logger.exception("the screen helper sent something unreadable")
            process.kill()
        finally:
            for future in self._waiting.values():
                if not future.done():
                    future.set_exception(HandsError("The part that works the screen stopped."))
            self._waiting.clear()

    async def call(self, do: str, **params: Any) -> dict[str, Any]:
        process = await self._start()
        number = next(self._ids)
        future = asyncio.get_running_loop().create_future()
        self._waiting[number] = future
        assert process.stdin is not None
        try:
            process.stdin.write(json.dumps({"id": number, "do": do, **params}).encode() + b"\n")
            await process.stdin.drain()
            answer = await asyncio.wait_for(future, _TIMEOUT)
        except asyncio.TimeoutError:
            process.terminate()  # it answers in order: whatever holds this up holds up all
            asyncio.get_running_loop().call_later(1, _finish, process)  # a moment to let go of the keys it holds
            raise HandsError(f"The screen helper did not answer ({do}).") from None
        except ConnectionError:
            raise HandsError("The part that works the screen stopped.") from None
        finally:
            self._waiting.pop(number, None)
        if not answer.get("ok"):
            raise HandsError(str(answer.get("error") or f"{do} did not work"))
        return answer

    async def check_allowed(self) -> None:
        """Raises, naming the switch, when macOS would drop what it does."""
        ready = await self.call("ready", ask=True)
        missing = [
            name for name, on in (("Accessibility", ready.get("accessibility")), ("Screen & System Audio Recording", ready.get("screen"))) if not on
        ]
        if missing:
            await self.close()  # a grant only reaches a new process
            raise HandsError(
                "To work your Mac I need a permission. In System Settings, under Privacy and Security, turn on SoloCoder in "
                + " and in ".join(missing) + ", then ask me again."
            )

    async def look(self, settle: float = 0.0, side: int = SIDE, film: bool = False) -> Look:
        seen = await self.call("look", settle=int(settle * 1000), side=side, film=film)
        return Look(
            seen["jpeg"], tuple(seen["screen"]), seen.get("front") or {}, float(seen.get("changed", 1.0)),
            seen.get("clip") or "", time.monotonic(),
        )

    async def close(self) -> None:
        process, self._process = self._process, None
        if process is not None and process.returncode is None:
            process.terminate()
            try:
                await asyncio.wait_for(process.wait(), 1)
            except asyncio.TimeoutError:
                process.kill()
                await process.wait()
        if self._reader is not None:
            self._reader.cancel()
            self._reader = None
