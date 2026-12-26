"""Remote control: a paired phone drives runs on this Mac.

A second listener beside the Unix socket, on the Mac's Tailscale address only.
Spec: ``dev_docs/agent-service-protocol.md`` §9. What it must keep true:

- **Off until turned on**, and never bound to an address other than Tailscale's.
  WireGuard encrypts what crosses it; this module authenticates it.
- **The key is never sent.** Both sides prove they hold it over fresh nonces. A
  device's key is derived from the one-time code in the pairing QR.
- **A phone is a client with fewer rights.** An allow-list of methods, the folders
  chosen on the Mac, no desktop or browser tools, and every edit and command
  approved one at a time, or for one run as a whole (``job_trust``).
- **A lost connection is not a cancel.** A phone locks its screen. The run belongs
  to a ``RemoteConnection`` that outlives any socket, and its events are kept, so
  a returning phone asks for the ones after the last it saw.
"""

from __future__ import annotations

import asyncio
import base64
import contextlib
import dataclasses
import hashlib
import hmac
import ipaddress
import json
import logging
import os
import secrets
import socket
import sys
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import TYPE_CHECKING, Any
from urllib.parse import urlencode

from openagent.core.config import ConfigManager, SecretManager
from openagent.runtime.events import BackgroundTaskFinished
from openagent.runtime.permissions import PermissionDecision, PermissionRequest, RiskGate
from openagent.service import sessions
from openagent.service.job_trust import asked_anyway, asked_in_auto
from openagent.service.protocol import (
    TERMINAL_EVENT_TYPES,
    ErrorCode,
    FrameReader,
    Method,
    PhoneMethod,
    ProtocolError,
    RpcError,
    as_request,
    encode,
    error_response,
    event_to_notification,
    notification,
    response,
)
from openagent.service.server import Connection

if TYPE_CHECKING:
    from openagent.service.server import AgentService

logger = logging.getLogger("openagent.service.remote")

REMOTE_VERSION = 1
DEFAULT_PORT = 47823
PAIRING_SECONDS = 300.0
AUTH_SECONDS = 10.0
#: A phone pings every 15 s; one silent this long has gone.
IDLE_SECONDS = 60.0
SEND_SECONDS = 30.0
#: Sockets that have not proved a key yet.
MAX_STRANGERS = 8
MAX_AUTH_BYTES = 4096
#: Kept per run for a phone that comes back; the oldest events go first.
MAX_LOG_BYTES = 8 * 1024 * 1024
KEPT_RUNS = 20
MAX_TEXT = 200_000
MAX_SESSION_BYTES = 4 * 1024 * 1024

TAILSCALE = ipaddress.ip_network("100.64.0.0/10")

#: Everything a phone may call. Settings, keys, servers, deletion and approval
#: modes are the Mac's alone, and a method added later is refused until listed.
PHONE_METHODS = frozenset(
    {
        Method.PING,
        Method.RUN_START,
        Method.RUN_CANCEL,
        Method.RUN_STEER,
        Method.PERMISSION_RESPOND,
        Method.MODEL_LIST,
        Method.SESSION_LIST,
        Method.SESSION_LOAD,
        PhoneMethod.STATE,
        PhoneMethod.FOLLOW,
        PhoneMethod.AUTO_APPROVE,
    }
)
RUN_PARAMS = ("prompt", "images", "model", "reasoning_effort", "session_id", "working_dir", "voice")
#: They change the agent's own to-do list and nothing on disk.
UNASKED = frozenset({"todo_write", "todo_update"})


# ------------------------------------------------------------------- proofs


def _proof(key: bytes, *parts: str) -> str:
    # Length-prefixed: no two lists of parts give the same bytes.
    message = b"".join(len(p.encode()).to_bytes(4, "big") + p.encode() for p in parts)
    return hmac.new(key, message, hashlib.sha256).hexdigest()


def device_key(code: bytes, server_nonce: str, client_nonce: str) -> bytes:
    return bytes.fromhex(_proof(code, "device-key", server_nonce, client_nonce))


def tailscale_address() -> str | None:
    """This Mac's Tailscale IPv4 address, or None when Tailscale is off.

    Asks the routing table which address would reach Tailscale's own resolver;
    a UDP ``connect`` sends nothing.
    """
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
        try:
            probe.connect(("100.100.100.100", 53))
            found = probe.getsockname()[0]
        except OSError:
            return None
    return found if ipaddress.ip_address(found) in TAILSCALE else None


# ----------------------------------------------------------------- settings


@dataclass
class RemoteConfig:
    """``remote.json`` beside the config: no secrets, those are in the Keychain."""

    enabled: bool = False
    folders: list[str] = field(default_factory=list)
    devices: list[dict[str, Any]] = field(default_factory=list)

    @staticmethod
    def path() -> Path:
        return ConfigManager.get_config_path().parent / "remote.json"

    @classmethod
    def load(cls) -> RemoteConfig:
        try:
            data = json.loads(cls.path().read_text(encoding="utf-8"))
            return cls(
                enabled=data.get("enabled") is True,
                folders=[str(f) for f in data.get("folders") or []],
                devices=[d for d in data.get("devices") or [] if isinstance(d, dict) and d.get("id")],
            )
        except (OSError, ValueError, AttributeError, TypeError):
            return cls()  # unreadable is off, not open

    def save(self) -> None:
        target = self.path()
        target.parent.mkdir(parents=True, exist_ok=True)
        tmp = target.with_name(f".{target.name}.tmp")
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(dataclasses.asdict(self), f, indent=2)
        os.replace(tmp, target)


def check_folder(raw: object) -> str:
    """A folder the Mac's user offers to the phone: real, and not everything."""
    path = Path(str(raw or "")).expanduser()
    if not path.is_absolute() or not path.is_dir():
        raise RpcError(ErrorCode.INVALID_PARAMS, f"{raw} is not a folder", {"folder": str(raw)})
    path = path.resolve()
    if path == Path(path.anchor) or Path.home().resolve().is_relative_to(path):
        raise RpcError(
            ErrorCode.INVALID_PARAMS,
            f"{path} holds everything you have; choose a project folder",
            {"folder": str(path)},
        )
    return str(path)


# --------------------------------------------------------------------- runs


def _cut(value: Any) -> Any:
    """The value with no string too long for a phone, and pictures left out."""
    if isinstance(value, str):
        if len(value) <= MAX_TEXT:
            return value
        return value[:MAX_TEXT] + f"\n[{len(value) - MAX_TEXT:,} more characters, not sent to the phone]"
    if isinstance(value, dict):
        if value.get("type") in ("image", "image_url", "video"):
            return {"type": value["type"]}
        return {k: _cut(v) for k, v in value.items()}
    if isinstance(value, list):
        return [_cut(v) for v in value]
    return value


@dataclass
class RunLog:
    """One run's events, numbered from 1."""

    run_id: str
    session_id: str = ""
    prompt: str = ""
    working_dir: str = ""
    model: str = ""
    started_at: float = field(default_factory=time.time)
    #: The terminal event's type, once there is one.
    ended: str | None = None
    first: int = 1
    frames: list[bytes] = field(default_factory=list)
    size: int = 0

    @property
    def last(self) -> int:
        return self.first + len(self.frames) - 1

    def add(self, event: Any) -> None:
        message = _cut(event_to_notification(event).to_dict())
        message["params"]["seq"] = self.last + 1
        frame = encode(message)
        self.frames.append(frame)
        self.size += len(frame)
        while self.size > MAX_LOG_BYTES and len(self.frames) > 1:
            self.size -= len(self.frames.pop(0))
            self.first += 1

    def after(self, seq: int) -> tuple[int, bytes] | None:
        """The next frame past ``seq``, and its number."""
        at = max(seq + 1, self.first)
        return (at, self.frames[at - self.first]) if at <= self.last else None


class PhoneGate(RiskGate):
    """Ask about every edit and command. An answer covers the next one only in a
    run the person approved as a whole, or with auto-approve on, and there not
    for everything."""

    def __init__(self, conn: RemoteConnection) -> None:
        super().__init__(conn.ask_permission)
        self._conn = conn

    def _covered(self, request: PermissionRequest) -> bool:
        if request.tool_name in UNASKED:
            return True
        return self._conn.trusts(request.run_id) and self._conn.asked_still(request) is None

    def requires_prompt(self, request: PermissionRequest) -> bool:
        return not self._covered(request) and super().requires_prompt(request)

    async def decide(self, request: PermissionRequest) -> PermissionDecision:
        if self._covered(request):
            return PermissionDecision(granted=True)
        return await super().decide(request)


class RemoteConnection(Connection):
    """One paired phone. Its runs live here, whether or not it is connected."""

    remote = True

    def __init__(self, host: RemoteHost, device_id: str) -> None:
        super().__init__(host.service, None, None)  # type: ignore[arg-type]
        self.host = host
        self.device_id = device_id
        self.handshaked = True
        self.link: Link | None = None
        self.logs: dict[str, RunLog] = {}
        #: Each session's last ``run.start``, to call the agent back with.
        self._starts: dict[str, dict[str, Any]] = {}
        self._resuming: dict[str, asyncio.Task] = {}
        self.asking: dict[str, PermissionRequest] = {}
        #: Runs approved as a whole, until they end.
        self.trusted: set[str] = set()

    # ------------------------------------------------------- what it may do

    @property
    def auto_approve(self) -> bool:
        return any(d["id"] == self.device_id and d.get("auto_approve") is True for d in self.host.config.devices)

    def trusts(self, run_id: str) -> bool:
        return run_id in self.trusted or self.auto_approve

    def asked_still(self, ask: PermissionRequest) -> str | None:
        """Why this is asked about even in a trusted run, or None."""
        return (asked_in_auto if self.auto_approve else asked_anyway)(ask.tool_name, ask.arguments)

    async def set_auto_approve(self, on: bool) -> None:
        """For every run of this phone, now and later, until it is turned off."""
        for device in self.host.config.devices:
            if device["id"] == self.device_id:
                device["auto_approve"] = on
        self.host.config.save()
        if on:  # what waits already is covered too
            for ask in list(self.asking.values()):
                if self.asked_still(ask) is None:
                    await self.service.handlers()[Method.PERMISSION_RESPOND](
                        self, {"request_id": ask.request_id, "granted": True, "scope": "once"}
                    )
        self.announce()

    def run_roots(self) -> tuple[str, ...]:
        if not self.host.config.folders:
            raise RpcError(ErrorCode.WORKING_DIR_DENIED, "no folders are shared with this phone")
        return tuple(self.host.config.folders)

    def run_mode(self, wanted: Any) -> str:
        return "ask"

    def run_scope(self, mode: str) -> bool:
        return True

    def run_gate(self, mode: str) -> Any:
        return PhoneGate(self)

    # --------------------------------------------------------------- calls

    async def call(self, method: str, params: dict[str, Any]) -> dict[str, Any]:
        if method not in PHONE_METHODS:
            raise RpcError(ErrorCode.METHOD_NOT_FOUND, f"a phone cannot call {method!r}")
        if method == PhoneMethod.STATE:
            return self.state()
        if method == PhoneMethod.FOLLOW:
            return self.follow(params)
        if method == PhoneMethod.AUTO_APPROVE:
            if not isinstance(params.get("on"), bool):
                raise RpcError(ErrorCode.INVALID_PARAMS, "on must be true or false")
            await self.set_auto_approve(params["on"])
            return {"on": self.auto_approve}
        if method == Method.RUN_START:
            return await self.start_run({k: params[k] for k in RUN_PARAMS if params.get(k) is not None})
        if method == Method.PERMISSION_RESPOND:
            granted = params.get("granted") is True
            ask = self.asking.get(str(params.get("request_id")))
            if granted and params.get("scope") == "job" and ask is not None:
                self.trusted.add(ask.run_id)
            params = {**params, "granted": granted, "scope": "once"}
        result = await self.service.handlers()[method](self, params)
        if method == Method.SESSION_LIST:
            return {"sessions": [{k: v for k, v in s.items() if k != "path"} for s in result["sessions"]]}
        if method == Method.SESSION_LOAD:
            return self._session(result)
        return result

    @staticmethod
    def _session(result: dict[str, Any]) -> dict[str, Any]:
        """A saved chat, its newest messages first to be kept."""
        kept: list[Any] = []
        size = 0
        messages = result["messages"]
        for message in reversed(messages):
            message = _cut(message)
            size += len(json.dumps(message))
            if size > MAX_SESSION_BYTES:
                break
            kept.append(message)
        return {
            "session_id": result["session_id"],
            "model": result["model"],
            "messages": kept[::-1],
            "left_out": len(messages) - len(kept),
        }

    async def start_run(self, params: dict[str, Any], *, resume: bool = False) -> dict[str, Any]:
        result = await self.service.handlers()[Method.RUN_START](
            self, {**params, "resume_background": True} if resume else params
        )
        run_id = result["run_id"]
        if run_id is None:
            return result
        # No await since the run's task was made, so this is before its first event.
        log = self._log(run_id)
        log.session_id = result["session_id"]
        log.prompt = "" if resume else str(params.get("prompt") or "")[:MAX_TEXT]
        log.working_dir = result["working_dir"]
        log.model = result["model"]
        self._starts[log.session_id] = {
            k: v for k, v in params.items() if k not in ("prompt", "images")
        } | {"session_id": log.session_id}
        self.announce()
        return result

    def state(self) -> dict[str, Any]:
        """What a phone draws first: the projects, the runs, the open questions."""
        return {
            "mac": self.host.name,
            "folders": list(self.host.config.folders),
            "auto_approve": self.auto_approve,
            "runs": [
                {
                    "run_id": log.run_id,
                    "session_id": log.session_id,
                    "prompt": log.prompt,
                    "working_dir": log.working_dir,
                    "model": log.model,
                    "started_at": log.started_at,
                    "ended": log.ended,
                    "trusted": self.trusts(log.run_id),
                    "first_seq": log.first,
                    "last_seq": log.last,
                }
                for log in self.logs.values()
            ],
            "asking": [
                _cut(
                    {
                        "request_id": ask.request_id,
                        "run_id": ask.run_id,
                        "tool_name": ask.tool_name,
                        "arguments": ask.arguments,
                        "risk": ask.risk,
                        "reason": ask.reason,
                        # Not offered where it would not cover this very call.
                        "always_asked": self.asked_still(ask),
                    }
                )
                for ask in self.asking.values()
            ],
        }

    def follow(self, params: dict[str, Any]) -> dict[str, Any]:
        """Send a run's events past ``after``, then the rest as they happen."""
        run_id, after = params.get("run_id"), params.get("after", 0)
        log = self.logs.get(run_id) if isinstance(run_id, str) else None
        if log is None:
            raise RpcError(ErrorCode.RUN_NOT_FOUND, "that run is no longer kept", {"run_id": run_id})
        if not isinstance(after, int) or isinstance(after, bool) or after < 0:
            raise RpcError(ErrorCode.INVALID_PARAMS, "after must be a whole number")
        if self.link is not None:
            self.link.follow(log.run_id, after)
        return {"run_id": log.run_id, "missed": max(0, log.first - 1 - after), "last_seq": log.last}

    # -------------------------------------------------------------- events

    def _log(self, run_id: str) -> RunLog:
        log = self.logs.get(run_id)
        if log is None:
            log = self.logs[run_id] = RunLog(run_id)
            done = [r for r, old in self.logs.items() if old.ended]
            for old in done[: max(0, len(self.logs) - KEPT_RUNS)]:
                del self.logs[old]
        return log

    async def send(self, message: dict[str, Any]) -> None:
        if self.link is not None:
            await self.link.send(message)

    async def send_event(self, event: Any) -> None:
        """Keep the event. The link sends it: a slow phone must not slow the run."""
        log = self._log(event.run_id)
        log.add(event)
        if self.link is not None:
            self.link.wake()
        ended = event.type in TERMINAL_EVENT_TYPES
        if ended:
            log.ended = event.type
            self.trusted.discard(event.run_id)
            self.announce()
        # Not after a failed run: with the model server down it would fail again,
        # and again.
        if event.type == "run_completed" or (isinstance(event, BackgroundTaskFinished) and event.wake):
            self._call_back(log.session_id)

    async def ask_permission(self, request: PermissionRequest) -> PermissionDecision:
        self.asking[request.request_id] = request
        self.announce()
        try:
            # "once" whatever was said, so an hour without an answer refuses this
            # call and not the tool for the rest of the run.
            return dataclasses.replace(await super().ask_permission(request), scope="once")
        finally:
            self.asking.pop(request.request_id, None)
            self.announce()

    def announce(self) -> None:
        if self.link is not None:
            self.link.changed()

    def _call_back(self, session_id: str) -> None:
        """Resume the agent when a background task it waits for is done.

        The Mac app does this for its own runs; here nobody may be connected.
        """
        if session_id not in self._starts or session_id in self._resuming:
            return

        async def resume() -> None:
            try:
                # A run that is ending still holds its session; one that goes on
                # delivers the result itself, and calls back here when it ends.
                for _ in range(50):
                    if not self.service.session_busy(session_id):
                        await self.start_run(self._starts[session_id], resume=True)
                        return
                    await asyncio.sleep(0.1)
            except RpcError as exc:
                logger.warning("could not resume %s: %s", session_id, exc.message)
            finally:
                self._resuming.pop(session_id, None)

        self._resuming[session_id] = asyncio.create_task(resume())

    async def close(self, reason: str) -> None:
        """The phone was unpaired, or remote control turned off: stop its work."""
        if self.link is not None:
            self.link.close()
        for task in list(self._resuming.values()):
            task.cancel()
        await self.end_runs(reason)


class Link:
    """One authenticated socket of a phone."""

    def __init__(self, conn: RemoteConnection, reader: asyncio.StreamReader, writer) -> None:
        self.conn = conn
        self._reader = reader
        self._writer = writer
        self._lock = asyncio.Lock()
        self._news = asyncio.Event()
        self._changed = False
        self._cursors: dict[str, int] = {}

    def follow(self, run_id: str, after: int) -> None:
        self._cursors[run_id] = after
        self._news.set()

    def wake(self) -> None:
        self._news.set()

    def changed(self) -> None:
        self._changed = True
        self._news.set()

    async def _write(self, frame: bytes) -> None:
        async with self._lock:
            self._writer.write(frame)
            await asyncio.wait_for(self._writer.drain(), SEND_SECONDS)

    async def send(self, message: dict[str, Any]) -> None:
        await self._write(encode(message))

    async def _pump(self) -> None:
        while True:
            await self._news.wait()
            self._news.clear()
            if self._changed:
                self._changed = False
                await self.send(notification(PhoneMethod.STATE, self.conn.state()).to_dict())
            for run_id in list(self._cursors):
                log = self.conn.logs.get(run_id)
                while log is not None and (found := log.after(self._cursors[run_id])):
                    self._cursors[run_id] = found[0]
                    await self._write(found[1])
                if log is None:
                    del self._cursors[run_id]

    async def _answer(self, frame: Any) -> None:
        try:
            req = as_request(frame)
        except ProtocolError as exc:
            await self.send(error_response(None, exc.code, exc.message, exc.data).to_dict())
            return
        if req is None or req.is_notification:
            return
        try:
            message = response(req.id, await self.conn.call(req.method, req.params))
        except RpcError as exc:
            message = error_response(req.id, exc.code, exc.message, exc.data)
        except Exception as exc:
            logger.exception("a phone's call failed")
            message = error_response(req.id, ErrorCode.INTERNAL_ERROR, type(exc).__name__)
        await self.send(message.to_dict())

    async def serve(self) -> None:
        frames = FrameReader()
        pump = asyncio.create_task(self._pump())
        try:
            while not pump.done():
                chunk = await asyncio.wait_for(self._reader.read(64 * 1024), IDLE_SECONDS)
                if not chunk:
                    break
                for frame in frames.feed(chunk):
                    await self._answer(frame)
        except (OSError, asyncio.TimeoutError, ProtocolError):
            pass
        finally:
            pump.cancel()
            with contextlib.suppress(asyncio.CancelledError, Exception):
                await pump
            self.close()

    def close(self) -> None:
        if self.conn.link is self:
            self.conn.link = None
        self._writer.close()


# --------------------------------------------------------------------- host


class RemoteHost:
    """The listener, the paired phones, and the switch."""

    def __init__(self, service: AgentService, store: Any = None) -> None:
        self.service = service
        self.config = RemoteConfig.load()
        self.name = socket.gethostname().removesuffix(".local")
        self._store = SecretManager() if store is None else store
        self._server: asyncio.Server | None = None
        self._bound: tuple[str, int] | None = None
        self.problem: str | None = None
        self._phones: dict[str, RemoteConnection] = {}
        self._tasks: set[asyncio.Task] = set()
        self._strangers = 0
        self._offer: tuple[bytes, float] | None = None
        self._watch: asyncio.Task | None = None
        self._awake: asyncio.subprocess.Process | None = None
        self._changing = asyncio.Lock()

    # ------------------------------------------------------------ lifecycle

    async def start(self) -> None:
        await self._settle()
        self._watch = asyncio.create_task(self._keep_watch())

    async def stop(self) -> None:
        if self._watch is not None:
            self._watch.cancel()
        async with self._changing:
            await self._close("the service stopped")

    async def _keep_watch(self) -> None:
        """Tailscale comes and goes with sleep and sign-in; follow its address."""
        while True:
            await asyncio.sleep(10)
            try:
                await self._settle()
            except Exception:
                logger.exception("remote control could not start")

    async def _settle(self) -> None:
        async with self._changing:
            if not self.config.enabled:
                self.problem = None
                await self._close("remote control was turned off")
                return
            address = self.service.settings.remote_address or tailscale_address()
            if self._server is not None and self._bound and self._bound[0] == address:
                return
            # Runs go on: only the door moves.
            self._stop_listening()
            if address is None:
                self.problem = "Tailscale is not connected on this Mac"
                return
            port = self.service.settings.remote_port
            try:
                self._server = await asyncio.start_server(self._on_socket, address, port)
            except OSError as exc:
                self.problem = f"cannot listen on {address}:{port}: {exc.strerror or exc}"
                return
            self._bound = (address, self._server.sockets[0].getsockname()[1])
            self.problem = None
            await self._stay_awake()

    async def _stay_awake(self) -> None:
        if sys.platform != "darwin" or self.service.settings.remote_address:
            return
        with contextlib.suppress(OSError):
            self._awake = await asyncio.create_subprocess_exec(
                "/usr/bin/caffeinate", "-i", "-w", str(os.getpid())
            )

    def _stop_listening(self) -> None:
        if self._server is not None:
            self._server.close()
        self._server = self._bound = None
        if self._awake is not None:
            with contextlib.suppress(ProcessLookupError):
                self._awake.terminate()
            self._awake = None

    async def _close(self, reason: str) -> None:
        self._stop_listening()
        self._offer = None
        phones, self._phones = list(self._phones.values()), {}
        for phone in phones:
            await phone.close(reason)
        tasks = [t for t in self._tasks if t is not asyncio.current_task()]
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)

    # ------------------------------------------------------ the Mac's calls

    def status(self) -> dict[str, Any]:
        return {
            "enabled": self.config.enabled,
            "listening": self._server is not None,
            "address": self._bound[0] if self._bound else None,
            "port": self._bound[1] if self._bound else None,
            "problem": self.problem,
            "folders": list(self.config.folders),
            "devices": [
                {
                    **device,
                    "connected": (phone := self._phones.get(device["id"])) is not None
                    and phone.link is not None,
                    "working": phone is not None and bool(phone.runs),
                }
                for device in self.config.devices
            ],
        }

    async def configure(self, params: dict[str, Any]) -> dict[str, Any]:
        folders, enabled = params.get("folders"), params.get("enabled")
        if folders is not None:
            if not isinstance(folders, list):
                raise RpcError(ErrorCode.INVALID_PARAMS, "folders must be a list")
            folders = list(dict.fromkeys(check_folder(f) for f in folders))
        if enabled is not None and not isinstance(enabled, bool):
            raise RpcError(ErrorCode.INVALID_PARAMS, "enabled must be true or false")
        # Only off: turning it on is for the person holding the phone.
        for device in self.config.devices:
            if params.get("ask_again") == device["id"]:
                device["auto_approve"] = False
                if (phone := self._phones.get(device["id"])) is not None:
                    phone.announce()
        if folders is not None:
            gone = set(self.config.folders) - set(folders)
            self.config.folders = folders
            # Work already going in a folder that is no longer shared stops too.
            for phone in self._phones.values():
                for run in list(phone.runs.values()):
                    if gone and not self._shared(phone.logs[run.run_id].working_dir):
                        await phone.call(Method.RUN_CANCEL, {"run_id": run.run_id})
                phone.announce()
        if enabled is not None:
            self.config.enabled = enabled
        self.config.save()
        await self._settle()
        return self.status()

    def _shared(self, folder: str) -> bool:
        return any(Path(folder).is_relative_to(f) for f in self.config.folders)

    def pair(self) -> dict[str, Any]:
        if self._bound is None:
            raise RpcError(ErrorCode.INVALID_REQUEST, self.problem or "remote control is off")
        code = secrets.token_bytes(32)
        self._offer = (code, time.monotonic() + PAIRING_SECONDS)
        query = {
            "h": self._bound[0],
            "p": self._bound[1],
            "c": base64.urlsafe_b64encode(code).decode().rstrip("="),
            "n": self.name,
        }
        return {"link": f"solocoder://pair?{urlencode(query)}", "expires_in": PAIRING_SECONDS}

    async def unpair(self, params: dict[str, Any]) -> dict[str, Any]:
        device_id = str(params.get("device_id") or "")
        self.config.devices = [d for d in self.config.devices if d["id"] != device_id]
        self.config.save()
        self._store.delete_secret(self._secret(device_id))
        phone = self._phones.pop(device_id, None)
        if phone is not None:
            await phone.close("this phone was unpaired")
        return self.status()

    # -------------------------------------------------------------- phones

    @staticmethod
    def _secret(device_id: str) -> str:
        return f"remote-phone-{device_id}"

    async def _on_socket(self, reader: asyncio.StreamReader, writer) -> None:
        task = asyncio.current_task()
        assert task is not None
        self._tasks.add(task)
        try:
            if self._strangers >= MAX_STRANGERS:
                return
            self._strangers += 1
            try:
                async with asyncio.timeout(AUTH_SECONDS):
                    phone = await self._authenticate(reader, writer)
            finally:
                self._strangers -= 1
            if phone is None:
                return
            if phone.link is not None:
                phone.link.close()  # the same phone, back on a new network
            phone.link = link = Link(phone, reader, writer)
            await link.serve()
        except (OSError, asyncio.TimeoutError, asyncio.IncompleteReadError, asyncio.CancelledError):
            pass
        except Exception:
            logger.exception("a remote connection ended badly")
        finally:
            self._tasks.discard(task)
            writer.close()

    async def _authenticate(self, reader: asyncio.StreamReader, writer) -> RemoteConnection | None:
        async def say(message: dict[str, Any]) -> None:
            writer.write(encode(message))
            await writer.drain()

        server_nonce = secrets.token_hex(32)
        await say({"server": "solocoder-remote", "version": REMOTE_VERSION, "nonce": server_nonce})
        line = bytearray()
        # Nothing may follow this line: the phone waits for our proof before its
        # first call.
        while not line.endswith(b"\n"):
            chunk = await reader.read(MAX_AUTH_BYTES)
            line += chunk
            if not chunk or len(line) > MAX_AUTH_BYTES:
                return None
        try:
            hello = json.loads(line)
            client_nonce, proof = str(hello["nonce"]), str(hello["proof"])
            device_id = str(hello.get("device") or "")
            name = " ".join(str(hello.get("name") or "iPhone").split())[:60]
        except (ValueError, KeyError, TypeError, AttributeError):
            return None
        if len(client_nonce) < 32:
            return None

        if device_id:
            stored = None
            if any(d["id"] == device_id for d in self.config.devices):
                stored = self._store.get_secret(self._secret(device_id))
            key = bytes.fromhex(stored) if stored else None
            said = _proof(key or secrets.token_bytes(32), "phone", server_nonce, client_nonce, device_id)
            if key is None or not hmac.compare_digest(said, proof):
                await asyncio.sleep(0.5)
                await say({"error": "not_paired"})
                return None
        else:
            code, until = self._offer or (secrets.token_bytes(32), 0.0)
            said = _proof(code, "pair", server_nonce, client_nonce, name)
            if time.monotonic() > until or not hmac.compare_digest(said, proof):
                await asyncio.sleep(0.5)
                await say({"error": "pairing_expired"})
                return None
            self._offer = None  # one code, one phone
            key = device_key(code, server_nonce, client_nonce)
            device_id = secrets.token_hex(8)
            self._store.set_secret(self._secret(device_id), key.hex())
            self.config.devices.append({"id": device_id, "name": name, "paired_at": time.time()})
            self.config.save()

        await say(
            {
                "device": device_id,
                "mac": self.name,
                "proof": _proof(key, "mac", client_nonce, server_nonce, device_id),
            }
        )
        return self._phones.setdefault(device_id, RemoteConnection(self, device_id))


__all__ = ["RemoteConfig", "RemoteConnection", "RemoteHost", "device_key", "tailscale_address"]
