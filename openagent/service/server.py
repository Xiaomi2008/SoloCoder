"""The Unix-socket server: one connection, many sessions, a stream of events.

Spec: ``dev_docs/agent-service-protocol.md``. Design notes worth keeping,
because each one is a bug that was paid for:

- **One run per session.** Runs on different sessions go side by side on one
  connection, and every event names its run. A second ``run.start`` on a busy
  session is refused, not queued: a queue is a UI that silently loses work.
- **The reader loop and the run task are separate.** The run blocks on tool
  approval; if the same task read the socket, ``permission.respond`` would
  arrive after the thing it is answering.
- **Writes are serialized by a lock.** The run task writes events while the
  reader writes responses; interleaving two frames produces one corrupt frame.
- **Disconnect is a cancel.** A dead client must not leave an agent running
  ``bash`` with nobody watching.
- **The provider is closed after every run.** A long-lived app builds a
  provider per turn; leaking a connection pool per turn is how a sidecar grows
  to a gigabyte.
"""

from __future__ import annotations

import asyncio
import contextlib
import dataclasses
import logging
import os
import signal
import stat
import sys
import threading
import time
from collections.abc import Callable, Sequence
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from openagent.core.session import Session
from openagent.core.task_manager import TaskManager, session_task_manager
from openagent.core.tool import ToolContext
from openagent.core.types import ImageBlock, Message, TextBlock
from openagent.pilot import hands as pilot_hands
from openagent.pilot.runner import PilotRunner
from openagent.provider.auth.tokens import AuthRequired
from openagent.provider.auth.broker import AuthBroker
from openagent.provider.catalog import ModelCatalog
from openagent.provider.model_ref import AuthMode, Capabilities, ModelRef, WireAPI
from openagent.provider.registry import (
    BUILTIN_PROVIDERS,
    ProviderDependencyError,
    ProviderRegistry,
    add_endpoint_config,
    remove_endpoint_config,
    spec_from_config,
)
from openagent.provider.router import ModelRouter, NoCapableModel, RoutingRules
from openagent.runtime.background import (
    BACKGROUND_AFTER,
    MAX_RESULT_CHARS,
    BackgroundJob,
    BackgroundJobs,
)
from openagent.runtime.events import BackgroundTaskFinished, BrowserFrame, RunFailed
from openagent.runtime.loop import next_id
from openagent.runtime.permissions import (
    ASK_BY_DEFAULT,
    PermissionDecision,
    PermissionMode,
    PermissionRequest,
    gate_for_mode,
    risk_reason,
    tool_risk,
)
from openagent.runtime.runner import REASONING_EFFORTS, AgentRunner
from openagent.service import sessions
from openagent.service.protocol import (
    MIN_PROTOCOL_VERSION,
    PROTOCOL_VERSION,
    SERVER_NAME,
    TERMINAL_EVENT_TYPES,
    ErrorCode,
    FrameReader,
    Method,
    ProtocolError,
    RpcError,
    RpcRequest,
    as_request,
    encode,
    error_response,
    event_names,
    event_to_notification,
    response,
)
from openagent.service.scope import validate_working_dir

SERVER_VERSION = "0.1.0"
READ_CHUNK = 64 * 1024

logger = logging.getLogger("openagent.service")
DEFAULT_PERMISSION_TIMEOUT = 60.0
DEFAULT_MAX_TURNS = 600

PERMISSION_MODES: tuple[str, ...] = ("allow_all", "allow_readonly", "ask")


@dataclass
class ServiceSettings:
    """How this server behaves. Everything here is a CLI flag on ``serve``."""

    socket_path: Path = field(
        default_factory=lambda: sessions.sessions_dir().parent / "agent.sock"
    )
    roots: tuple[str, ...] = ()
    permission_timeout: float = DEFAULT_PERMISSION_TIMEOUT
    max_turns: int = DEFAULT_MAX_TURNS
    #: Seconds a shell command may hold the turn before it moves to the background.
    background_after: float = BACKGROUND_AFTER
    computer_use: bool = False
    browser_use: bool = False
    desktop_use: bool = False
    #: Where the agent's browser keeps its profile, so sign-ins persist. None
    #: is a fresh, signed-out profile every launch.
    browser_profile: str | None = None
    #: "chrome" drives the installed Google Chrome; None, Playwright's Chromium.
    browser_channel: str | None = None
    system_prompt: str | None = None
    #: Override the tool set. Tests run the service against a two-tool world.
    tools: Sequence[Callable[..., Any]] | None = None
    #: Override provider construction, so the contract tests never hit a model.
    provider_factory: Callable[[ModelRef], Any] | None = None
    #: Probe the local and LAN model servers at startup, so the app's picker is
    #: populated before the first call. Tests turn this off.
    discover_on_start: bool = True
    #: Serve paired phones too, when their owner has turned that on (``remote.py``).
    #: The Mac app asks for it; another ``serve`` must not open a door by itself.
    remote: bool = False
    #: Where they connect. None is this Mac's Tailscale address; tests
    #: name one.
    remote_address: str | None = None
    remote_port: int = 47823
    #: Keeps the phones' keys. None is the Keychain.
    remote_store: Any = None


def _voice_note() -> str:
    """How to answer when the reply is spoken (``run.start`` with ``voice``)."""
    from openagent.prompts import load_prompt

    return load_prompt("voice")


@dataclass
class _Run:
    run_id: str
    runner: AgentRunner | PilotRunner
    provider: Any
    session: Session
    session_id: str
    task: asyncio.Task | None = None
    frames: _FrameRelay | None = None

    @property
    def active(self) -> bool:
        return self.task is not None and not self.task.done()


class _FrameRelay:
    """Browser frames to one run's client: newest only, never a backlog.

    Frames arrive from the screencast faster than a slow socket may drain
    them, and a stale frame is worthless. One send is in flight at a time; a
    frame that arrives meanwhile replaces the one waiting behind it.
    """

    def __init__(self, conn: Connection, run_id: str) -> None:
        self._conn = conn
        self._run_id = run_id
        self._waiting: dict[str, Any] | None = None
        self._sending: asyncio.Task | None = None
        self.closed = False

    def push(self, frame: dict[str, Any]) -> None:
        if self.closed:
            return
        self._waiting = frame
        if self._sending is None or self._sending.done():
            self._sending = asyncio.ensure_future(self._drain())

    async def _drain(self) -> None:
        while self._waiting is not None and not self.closed:
            frame, self._waiting = self._waiting, None
            try:
                await self._conn.send_event(BrowserFrame(run_id=self._run_id, **frame))
            except Exception:  # a gone client must not break the run
                self.closed = True

    def close(self) -> None:
        self.closed = True
        self._waiting = None


class Connection:
    """One client on one socket."""

    #: True for a paired phone (``remote.RemoteConnection``).
    remote = False

    def __init__(self, service: "AgentService", reader: asyncio.StreamReader, writer) -> None:
        self.service = service
        self._reader = reader
        self._writer = writer
        self._write_lock = asyncio.Lock()
        self.handshaked = False
        self.fatal = False
        self.runs: dict[str, _Run] = {}
        self.pending: dict[str, asyncio.Future] = {}
        #: The run each pending permission request belongs to.
        self.pending_runs: dict[str, str] = {}
        self.peer = ""

    # ------------------------------------------------------- what its runs may do

    def run_roots(self) -> tuple[str, ...]:
        return self.service.settings.roots

    def run_mode(self, wanted: Any) -> Any:
        return wanted

    def run_scope(self, mode: str) -> bool:
        """Whether the file tools are held to the working directory."""
        return mode == "allow_all"

    def run_gate(self, mode: str) -> Any:
        return gate_for_mode(mode, callback=self.ask_permission)  # type: ignore[arg-type]

    # ---------------------------------------------------------------- writing

    async def send(self, message: dict[str, Any]) -> None:
        async with self._write_lock:
            self._writer.write(encode(message))
            await self._writer.drain()

    async def send_event(self, event: Any) -> None:
        await self.send(event_to_notification(event).to_dict())

    # ----------------------------------------------------------------- reading

    async def serve(self) -> None:
        frames = FrameReader()
        try:
            while True:
                chunk = await self._reader.read(READ_CHUNK)
                if not chunk:
                    break
                try:
                    parsed = frames.feed(chunk)
                except ProtocolError as exc:
                    await self.send(
                        error_response(None, exc.code, exc.message, exc.data).to_dict()
                    )
                    self.fatal = True
                    break
                for frame in parsed:
                    await self._handle(frame)
                    if self.fatal:
                        break
                if self.fatal:
                    break
        except (asyncio.CancelledError, ConnectionError):
            pass
        finally:
            await self.shutdown()

    async def _handle(self, frame: Any) -> None:
        try:
            req = as_request(frame)
        except ProtocolError as exc:
            await self.send(error_response(None, exc.code, exc.message, exc.data).to_dict())
            return

        if req is None:
            # A response from the client. v1 has no server-initiated requests,
            # so there is nothing to correlate; ignore rather than error.
            return

        if req.is_notification:
            return  # fire and forget, by definition

        if not self.handshaked and req.method != Method.HELLO:
            await self.send(
                error_response(
                    req.id,
                    ErrorCode.INVALID_REQUEST,
                    "the first call must be 'hello'",
                    {"method": req.method},
                ).to_dict()
            )
            return

        try:
            result = await self.service.handle(self, req)
        except RpcError as exc:
            await self.send(
                error_response(req.id, exc.code, exc.message, exc.data).to_dict()
            )
            return
        except asyncio.CancelledError:
            raise
        except Exception as exc:  # an engine bug, reported, not swallowed
            await self.send(
                error_response(
                    req.id, ErrorCode.INTERNAL_ERROR, f"{type(exc).__name__}: {exc}"
                ).to_dict()
            )
            return
        await self.send(response(req.id, result).to_dict())

    # ------------------------------------------------------- permission round-trip

    async def ask_permission(self, request: PermissionRequest) -> PermissionDecision:
        """Block until the client answers, and refuse when it does not.

        The runner has already emitted ``permission_requested`` by the time
        this runs, so the client knows what it is being asked. Timeout is a
        denial: the alternative is running a command nobody approved.
        """
        future: asyncio.Future = asyncio.get_running_loop().create_future()
        self.pending[request.request_id] = future
        self.pending_runs[request.request_id] = request.run_id
        try:
            return await asyncio.wait_for(future, self.service.settings.permission_timeout)
        except asyncio.TimeoutError:
            return PermissionDecision(
                granted=False,
                scope="never",
                reason=(
                    f"no answer within {self.service.settings.permission_timeout:.0f}s; "
                    "refused by default"
                ),
            )
        except asyncio.CancelledError:
            return PermissionDecision(granted=False, scope="never", reason="run cancelled")
        finally:
            self.pending.pop(request.request_id, None)
            self.pending_runs.pop(request.request_id, None)

    def deny_pending(self, reason: str, run_id: str | None = None) -> None:
        """Refuse the open prompts: one run's, or with no run named, all of them."""
        for request_id, future in list(self.pending.items()):
            if run_id is not None and self.pending_runs.get(request_id) != run_id:
                continue
            if not future.done():
                future.set_result(
                    PermissionDecision(granted=False, scope="never", reason=reason)
                )
            self.pending.pop(request_id, None)
            self.pending_runs.pop(request_id, None)

    # ---------------------------------------------------------------- closing

    async def end_runs(self, reason: str) -> None:
        self.deny_pending(reason)
        self.service.drop_background(self)
        for run in list(self.runs.values()):
            if run.active and run.task is not None:
                run.runner.cancel(reason)
                run.task.cancel()
                try:
                    await run.task
                except (asyncio.CancelledError, Exception):
                    pass
        self.runs.clear()

    async def shutdown(self) -> None:
        await self.end_runs("client disconnected")
        self._writer.close()
        try:
            await self._writer.wait_closed()
        except (ConnectionError, OSError):
            pass


class AgentService:
    """The method table, the engine, and the socket."""

    def __init__(
        self,
        settings: ServiceSettings | None = None,
        *,
        registry: ProviderRegistry | None = None,
        catalog: ModelCatalog | None = None,
        broker: AuthBroker | None = None,
    ) -> None:
        self.settings = settings or ServiceSettings()
        self.broker = broker or AuthBroker()
        self.registry = registry or ProviderRegistry(broker=self.broker)
        self.catalog = catalog or ModelCatalog(self.registry)
        self._server: asyncio.Server | None = None
        #: One task per client connection. Kept apart from background work: a
        #: shutdown must drain the clients, and a client disconnect must not
        #: wait on a model probe that has nothing to do with it.
        self._conn_tasks: set[asyncio.Task] = set()
        self._bg_tasks: set[asyncio.Task] = set()
        #: Session ids a run has claimed, mapped to the run once it exists.
        #:
        #: `conn.runs` cannot be the guard for "is this session in use". It is set
        #: only after the provider is built — a network call to a model server —
        #: and it is cleared when the run ends, so between runs it is None while
        #: the session is still that connection's. A claim taken before the first
        #: await is what makes `session.delete` safe: the delete is a sync block,
        #: so on the event loop it either sees the claim or takes the file, never
        #: both.
        #:
        #: Per service, not per connection: the CLI and the app can resume the
        #: same id at the same time, and a delete from one should be refused while
        #: the other is writing it.
        self._live: dict[str, _Run | None] = {}
        #: Background jobs by session. Outlive the runs that started them, and
        #: not the connection: nobody would be left to call back.
        self._background: dict[str, BackgroundJobs] = {}
        #: Each session's to-do list, kept between its runs.
        self._todos: dict[str, TaskManager] = {}
        #: The one browser and screen the machine has, for one run at a time.
        self._device_lock = asyncio.Lock()
        self._hands = pilot_hands.Hands()
        #: Models whose server refused an image: their runs send none.
        self._blind_models: set[str] = set()
        #: The ``RemoteHost``, when this service has one.
        self.remote: Any = None

    @property
    def active_connections(self) -> int:
        """Connections being served right now."""
        return len(self._conn_tasks)

    # ------------------------------------------------------------------ serve

    async def start(self) -> asyncio.Server:
        if self.settings.browser_use:
            from openagent.tools.browser import configure_browser

            configure_browser(self.settings.browser_profile, channel=self.settings.browser_channel)
        path = Path(self.settings.socket_path)
        path.parent.mkdir(parents=True, exist_ok=True)
        if path.exists():
            # A stale socket from a dead server is the normal case after a
            # crash; a live one is not.
            if await _socket_alive(path):
                raise OSError(f"another agent service is already listening on {path}")
            path.unlink()

        server = await asyncio.start_unix_server(self._on_connection, path=str(path))
        path.chmod(0o600)  # the socket file is the credential
        self._server = server
        if self.settings.remote:
            from openagent.service.remote import RemoteHost

            self.remote = RemoteHost(self, self.settings.remote_store)
            await self.remote.start()
        # Warm the catalog: a user-added model server only enters it through
        # discovery, and the app's model picker should not have to ask first.
        if self.settings.discover_on_start:
            task = asyncio.create_task(self._warm_catalog())
            self._bg_tasks.add(task)
            task.add_done_callback(self._bg_tasks.discard)
        return server

    async def _warm_catalog(self) -> None:
        try:
            await self.catalog.discover()
        except Exception:  # discover() is documented never to raise; keep the promise cheap
            logger.debug("startup model discovery failed", exc_info=True)

    async def stop(self) -> None:
        # Take the server out of the field before the first await. Two callers
        # reach this at once on a SIGTERM: the signal handler, and
        # ``handle_serve``'s ``finally`` once closing the server releases
        # ``serve_forever()``. A caller that read the field before the other
        # cleared it awaits ``wait_closed()`` on ``None`` — so the check and the
        # use have to be one step, and the second caller's unlink is a no-op.
        server, self._server = self._server, None
        remote, self.remote = self.remote, None
        if remote is not None:
            await remote.stop()
        await self._hands.close()
        if server is not None:
            server.close()
            # ``Server.wait_closed()`` waits for connection handlers to finish,
            # and a handler is a client that stays connected for the life of the
            # app. Shut the clients down first or shutdown hangs on them.
            pending = [*self._conn_tasks, *self._bg_tasks]
            for task in pending:
                task.cancel()
            if pending:
                await asyncio.gather(*pending, return_exceptions=True)
            await server.wait_closed()
        if self.settings.browser_use:
            # The model's Chromium window belongs to this process; leave none behind.
            from openagent.tools.browser import close_browser

            await close_browser()
        path = Path(self.settings.socket_path)
        if path.exists():
            path.unlink(missing_ok=True)

    def install_signal_handlers(self) -> bool:
        """Stop the service on SIGTERM and SIGINT.

        The app's ``stop()`` sends SIGTERM, and the default action for SIGTERM
        is to terminate the process where it stands. That leaves the socket
        bound — the next launch's ``start()`` finds a live listener and refuses
        to start — and leaves every MCP subprocess orphaned, because
        ``stop()`` is the only thing that drains them and it lives in
        ``handle_serve``'s ``finally``, which a default-action death never
        reaches.

        So SIGTERM means what the app means by it: the same shutdown the stdin
        watchdog runs. Closing the server is what releases
        ``serve_forever()``, and the ``finally`` then drains the clients.
        """
        loop = asyncio.get_running_loop()
        installed = 0
        for sig in (signal.SIGTERM, signal.SIGINT):
            try:
                loop.add_signal_handler(sig, lambda: asyncio.ensure_future(self.stop()))
                installed += 1
            except (NotImplementedError, RuntimeError, ValueError, OSError):
                # Not the main thread, or a platform without this support. The
                # stdin watchdog still covers parent death.
                pass
        return installed > 0

    def install_stdin_watchdog(self) -> bool:
        """Shut down when the parent's stdin closes.

        A sidecar that outlives its app is the failure mode this prevents. The
        app is killed, the service keeps serving on a socket whose path is
        derived from the dead app's pid, and the next launch starts a second
        service — the orphans accumulate, invisible in the new launch's logs.
        Quitting through AppKit covers a normal quit; ``kill`` posts no
        notification, and SIGKILL posts nothing at all.

        The parent keeps a pipe open on our stdin. When it dies — by any means,
        including SIGKILL — the kernel closes its write end, this read returns
        EOF, and we stop. It is the one parent-death signal that cannot be
        missed, and it needs no cooperation from the parent beyond holding the
        pipe.

        Returns False when stdin is not a pipe: a terminal is (typing there
        would be swallowed by this reader) and ``/dev/null`` is (it reports EOF
        at once, which would kill a service started that way).
        """
        try:
            mode = os.fstat(0).st_mode
        except OSError:
            return False
        if not (stat.S_ISFIFO(mode) or stat.S_ISSOCK(mode)):
            return False

        loop = asyncio.get_running_loop()

        def watch() -> None:
            while True:
                try:
                    if os.read(0, 4096) == b"":
                        break
                except OSError:
                    break
            logger.info("stdin closed — parent is gone, shutting down")
            with contextlib.suppress(RuntimeError):
                loop.call_soon_threadsafe(lambda: asyncio.ensure_future(self.stop()))

        threading.Thread(target=watch, name="stdin-watchdog", daemon=True).start()
        return True

    async def serve_forever(self) -> None:
        if self._server is None:
            await self.start()
        assert self._server is not None
        async with self._server:
            await self._server.serve_forever()

    async def _on_connection(self, reader: asyncio.StreamReader, writer) -> None:
        conn = Connection(self, reader, writer)
        task = asyncio.current_task()
        if task is not None:
            self._conn_tasks.add(task)
            task.add_done_callback(self._conn_tasks.discard)
        try:
            await conn.serve()
        except asyncio.CancelledError:
            raise
        except Exception:
            # A sidecar that dies because one client sent something strange is
            # the worst possible failure mode for the app that owns it.
            logger.exception("connection ended badly")

    # --------------------------------------------------------------- dispatch

    async def handle(self, conn: Connection, req: RpcRequest) -> dict[str, Any]:
        handler = self.handlers().get(req.method)
        if handler is None:
            raise RpcError(
                ErrorCode.METHOD_NOT_FOUND,
                f"unknown method {req.method!r}",
                {"known": sorted(str(m) for m in self.handlers())},
            )
        return await handler(conn, req.params)

    def handlers(self) -> dict[str, Callable]:
        return {
            Method.HELLO: self._hello,
            Method.PING: self._ping,
            Method.RUN_START: self._run_start,
            Method.RUN_CANCEL: self._run_cancel,
            Method.RUN_STEER: self._run_steer,
            Method.RUN_PERMISSION_MODE: self._run_permission_mode,
            Method.PILOT_PREPARE: self._pilot_prepare,
            Method.PERMISSION_RESPOND: self._permission_respond,
            Method.MODEL_LIST: self._model_list,
            Method.MODEL_PROBE: self._model_probe,
            Method.MODEL_SELECT: self._model_select,
            Method.MODEL_ADD_ENDPOINT: self._model_add_endpoint,
            Method.MODEL_REMOVE_ENDPOINT: self._model_remove_endpoint,
            Method.AUTH_STATUS: self._auth_status,
            Method.AUTH_LOGOUT: self._auth_logout,
            Method.AUTH_LOGIN: self._auth_login,
            Method.AUTH_SET_KEY: self._auth_set_key,
            Method.TOOL_LIST: self._tool_list,
            Method.SESSION_LIST: self._session_list,
            Method.SESSION_LOAD: self._session_load,
            Method.SESSION_SAVE: self._session_save,
            Method.SESSION_DELETE: self._session_delete,
            Method.CONFIG_GET: self._config_get,
            Method.CONFIG_SET: self._config_set,
            Method.BROWSER_SHOW: self._browser_show,
            Method.BACKGROUND_LIST: self._background_list,
            Method.BACKGROUND_CANCEL: self._background_cancel,
            Method.REMOTE_STATUS: self._remote_status,
            Method.REMOTE_CONFIGURE: self._remote_configure,
            Method.REMOTE_PAIR: self._remote_pair,
            Method.REMOTE_UNPAIR: self._remote_unpair,
        }

    # ---------------------------------------------------------- handshake/liveness

    async def _hello(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        version = params.get("protocol_version")
        if not isinstance(version, int):
            raise RpcError(
                ErrorCode.INVALID_PARAMS,
                "protocol_version must be an integer",
                {"protocol_version": version},
            )
        if version < MIN_PROTOCOL_VERSION or version > PROTOCOL_VERSION:
            conn.fatal = True
            raise RpcError(
                ErrorCode.PROTOCOL_MISMATCH,
                f"client speaks protocol {version}; server serves "
                f"{MIN_PROTOCOL_VERSION}-{PROTOCOL_VERSION}",
                {
                    "min_protocol_version": MIN_PROTOCOL_VERSION,
                    "protocol_version": PROTOCOL_VERSION,
                },
            )
        conn.handshaked = True
        return {
            "protocol_version": PROTOCOL_VERSION,
            "min_protocol_version": MIN_PROTOCOL_VERSION,
            "server": SERVER_NAME,
            "server_version": SERVER_VERSION,
            "methods": sorted(str(m) for m in self.handlers()),
            "events": event_names(),
            # A client treats the union of its own terminal set and this one as
            # terminal. Without it, a terminal event added in a later protocol
            # version leaves an older client's event stream waiting forever: the
            # connection stays open after a run, so nothing else ends it.
            "terminal_event_types": sorted(TERMINAL_EVENT_TYPES),
            "permission_modes": list(PERMISSION_MODES),
        }

    async def _ping(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        return {"pong": True, "server_time": time.time()}

    # ------------------------------------------------------------------ remote

    def _remote(self) -> Any:
        if self.remote is None:
            raise RpcError(ErrorCode.NOT_IMPLEMENTED, "this service was started without --remote")
        return self.remote

    async def _remote_status(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        return self._remote().status()

    async def _remote_configure(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        return await self._remote().configure(params)

    async def _remote_pair(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        return self._remote().pair()

    async def _remote_unpair(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        return await self._remote().unpair(params)

    # -------------------------------------------------------------------- runs

    def session_busy(self, session_id: str) -> bool:
        return session_id in self._live

    async def _pilot_prepare(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        """The person turned computer control on: ask macOS for what is missing, and wake the model."""
        if conn.remote or not pilot_hands.available():
            raise RpcError(ErrorCode.INVALID_PARAMS, "this Mac's screen cannot be worked from here")
        ref = await self._resolve_model(params.get("model"))
        try:
            await self._hands.check_allowed()
            look = await self._hands.look(side=224)
        except pilot_hands.HandsError as error:
            return {"ready": False, "model": ref.key, "problem": str(error)}
        provider = await self._build_provider(ref)
        # A picture, because a local server often does not say which of its models see.
        hello = [ImageBlock(data=look.jpeg, mime_type="image/jpeg"), TextBlock(text="Say OK.")]
        try:
            await provider.chat([Message(role="user", content=hello)], None, "", max_tokens=16, reasoning_effort="none")
        except Exception as error:  # whatever a provider's client raises
            return {"ready": False, "model": ref.key, "problem": f"{ref.key} did not answer about a picture: {error}"}
        return {"ready": True, "model": ref.key, "problem": None}

    async def _run_start(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        # The callback after a background task. Racing the person's own prompt is
        # normal, and that prompt's run delivers the result, so finding nothing
        # to do is an answer and not an error.
        resume = params.get("resume_background") is True
        prompt = params.get("prompt")
        if resume:
            prompt = None
            target = sessions.check_session_id(params.get("session_id"))
            jobs = self._background.get(target)
            if target in self._live or jobs is None or not jobs.wake_due:
                return {"run_id": None, "session_id": target}
        elif not isinstance(prompt, str) or not prompt.strip():
            raise RpcError(ErrorCode.INVALID_PARAMS, "prompt is required and must be text")

        working_dir = validate_working_dir(params.get("working_dir"), conn.run_roots())

        mode = conn.run_mode(params.get("permission_mode", "ask"))
        if mode not in PERMISSION_MODES:
            raise RpcError(
                ErrorCode.INVALID_PARAMS,
                f"permission_mode must be one of {', '.join(PERMISSION_MODES)}",
                {"permission_mode": mode},
            )
        reasoning_effort = params.get("reasoning_effort")
        if reasoning_effort is not None and reasoning_effort not in REASONING_EFFORTS:
            raise RpcError(
                ErrorCode.INVALID_PARAMS,
                f"reasoning_effort must be one of {', '.join(REASONING_EFFORTS)}",
                {"reasoning_effort": reasoning_effort},
            )

        images = params.get("images")
        if images is not None and (
            not isinstance(images, list) or not all(isinstance(i, str) for i in images)
        ):
            raise RpcError(ErrorCode.INVALID_PARAMS, "images must be a list of base64 strings")

        voice = params.get("voice", False)
        if not isinstance(voice, bool):
            raise RpcError(ErrorCode.INVALID_PARAMS, "voice must be true or false")

        pilot = params.get("pilot", False)
        if not isinstance(pilot, bool):
            raise RpcError(ErrorCode.INVALID_PARAMS, "pilot must be true or false")
        if pilot and (conn.remote or not pilot_hands.available()):
            # A phone may start work on this Mac, but not move its mouse.
            raise RpcError(ErrorCode.INVALID_PARAMS, "this Mac's screen cannot be worked from here")

        max_turns = params.get("max_turns", self.settings.max_turns)
        if not isinstance(max_turns, int) or max_turns < 1:
            raise RpcError(ErrorCode.INVALID_PARAMS, "max_turns must be a positive integer")

        ref = await self._resolve_model(params.get("model"))
        supported = ref.caps.reasoning_efforts
        if reasoning_effort is not None and supported and reasoning_effort not in supported:
            # The backend would refuse it mid-run with a 400; say so up front.
            raise RpcError(
                ErrorCode.INVALID_PARAMS,
                f"{ref.key} supports reasoning_effort {', '.join(supported)}",
                {"reasoning_effort": reasoning_effort, "supported": list(supported)},
            )
        resume = params.get("session_id")
        session_id = sessions.check_session_id(resume) if resume else sessions.new_session_id()
        if session_id in self._live:
            busy = self._live[session_id]
            raise RpcError(
                ErrorCode.SESSION_BUSY,
                "that session already has a run on it",
                {"session_id": session_id, "run_id": busy.run_id if busy else None},
            )
        # Claimed here, before the provider is built: `_build_provider` is an
        # await, and a `session.delete` landing in that window would find no run
        # anywhere, unlink the file, and have this run's post-run save write it
        # back. A session that returns from the dead after the user pressed
        # Delete is the bug this line prevents.
        self._live[session_id] = None
        try:
            session = (
                sessions.load_or_start(session_id)
                if resume
                else Session(system_prompt=self._system_prompt())
            )
            if not pilot or not session.model:  # a coding session worked by voice for a moment stays with its model
                session.model = ref.key
            provider = await self._build_provider(ref)
            run_id = next_id("run")
            background = self._jobs_for(conn, session_id)
            runner: Any = PilotRunner(
                provider,
                hands=self._hands,
                session=session,
                # Never the run's own mode: what it asks about cannot be undone.
                ask_person=conn.ask_permission,
                device_lock=self._device_lock,
                session_id=session_id,
                next_id=next_id,
            ) if pilot else AgentRunner(
                provider,
                session=session,
                tools=self._tools(ref, devices=not conn.remote),
                tool_context=ToolContext(
                    working_dir=str(working_dir),
                    enforce_scope=conn.run_scope(mode),
                    outputs_dir=str(sessions.outputs_dir(session_id)),
                    background=background,
                ),
                background=background,
                background_after=self.settings.background_after,
                device_lock=self._device_lock,
                vision=ref.key not in self._blind_models,
                video=ref.caps.video,
                max_turns=max_turns,
                permission_gate=conn.run_gate(mode),
                reasoning_effort=reasoning_effort,
                context_window=ref.caps.context_window or None,
                max_output_tokens=ref.caps.max_output_tokens or None,
                session_id=session_id,
                system_note=_voice_note() if voice else None,
            )
            run = _Run(
                run_id=run_id,
                runner=runner,
                provider=provider,
                session=session,
                session_id=session_id,
            )
        except BaseException:
            # The claim has to die with the run that never was, or the id is
            # unrunnable and undeletable for the life of the service.
            self._live.pop(session_id, None)
            raise
        self._live[session_id] = run
        conn.runs[run_id] = run
        # Set before create_task, which copies the context.
        session_task_manager.set(self._todos.setdefault(session_id, TaskManager()))
        if self.settings.browser_use and not conn.remote:
            from openagent.tools import browser

            # Set before create_task, which copies the context: the limits and
            # the frame sink are this run's, whatever runs next on the service.
            browser.snapshot_limits.set(
                browser.COMPACT_LIMITS if ref.is_local else browser.SnapshotLimits()
            )
            run.frames = _FrameRelay(conn, run.run_id)
            browser.frame_sink.set(run.frames.push)
        run.task = asyncio.create_task(self._pump(conn, run, prompt, images))
        return {
            "run_id": run_id,
            "session_id": session_id,
            "model": ref.key,
            "working_dir": str(working_dir),
        }

    async def _pump(self, conn: Connection, run: _Run, prompt: str | None, images: Any) -> None:
        """Stream one run to its terminal event, then clean up.

        Cleanup is unconditional: the session is saved even when the run
        failed, because the work done before the failure is the thing the user
        wants back after a reconnect.
        """
        try:
            async for event in run.runner.stream(prompt, images=images, run_id=run.run_id):
                await conn.send_event(event)
        except asyncio.CancelledError:
            pass
        except Exception as exc:
            try:
                await conn.send_event(
                    RunFailed(run_id=run.run_id, error=f"{type(exc).__name__}: {exc}")
                )
            except ConnectionError:
                pass
        finally:
            try:
                sessions.save(run.session, run.session_id)
            except OSError:
                pass
            # Released after the save, with no await between the two: a delete
            # that unlinked while the save was in flight would be undone by it.
            if self._live.get(run.session_id) is run:
                self._live.pop(run.session_id, None)
            run.runner.release_device()
            if not run.runner.vision and run.session.model:
                self._blind_models.add(run.session.model)
            await _close_provider(run.provider)
            if run.frames is not None:
                run.frames.close()
            conn.deny_pending("run ended", run.run_id)
            conn.runs.pop(run.run_id, None)

    # -------------------------------------------------------------- background

    def _jobs_for(self, conn: Connection, session_id: str) -> BackgroundJobs:
        jobs = self._background.setdefault(session_id, BackgroundJobs(session_id))
        jobs.owner = conn
        jobs.on_finished = lambda job: self._announce_finished(conn, session_id, job)
        return jobs

    def _announce_finished(self, conn: Connection, session_id: str, job: BackgroundJob) -> None:
        async def send() -> None:
            try:
                await conn.send_event(
                    BackgroundTaskFinished(
                        run_id=job.run_id,
                        session_id=session_id,
                        task_id=job.id,
                        tool_call_id=job.tool_call_id,
                        tool_name=job.tool_name,
                        state=job.state,
                        output=job.output[-MAX_RESULT_CHARS:],
                        wake=job.wakes,
                    )
                )
            except (ConnectionError, RuntimeError):
                pass  # the client left; its jobs are being stopped

        task = asyncio.ensure_future(send())
        self._bg_tasks.add(task)
        task.add_done_callback(self._bg_tasks.discard)

    def drop_background(self, conn: Connection) -> None:
        """Stop the jobs of a client that has gone."""
        for session_id, jobs in list(self._background.items()):
            if jobs.owner is conn:
                self._discard_jobs(session_id)

    def _discard_jobs(self, session_id: str) -> None:
        jobs = self._background.pop(session_id, None)
        if jobs is not None:
            jobs.on_finished = None
            jobs.cancel_all()

    async def _background_list(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        session_id = sessions.check_session_id(params.get("session_id"))
        jobs = self._background.get(session_id)
        return {
            "session_id": session_id,
            "tasks": [job.info() for job in jobs.running] if jobs else [],
            "wake_due": bool(jobs and jobs.wake_due),
        }

    async def _background_cancel(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        session_id = sessions.check_session_id(params.get("session_id"))
        task_id = str(params.get("task_id") or "")
        jobs = self._background.get(session_id)
        return {"task_id": task_id, "cancelled": bool(jobs and jobs.cancel(task_id))}

    async def _browser_show(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        """Bring the agent's browser window forward, for the user to take over.

        ``open`` is false when no page is open; ``headless`` true when there is
        no window to bring forward (the client can open ``url`` elsewhere).
        """
        if not self.settings.browser_use:
            return {"open": False, "headless": False, "url": "", "pid": 0}
        from openagent.tools.browser import show_browser

        return await show_browser()

    def _connection_run(self, conn: Connection, params: dict[str, Any]) -> _Run:
        run_id = params.get("run_id")
        run = conn.runs.get(run_id) if isinstance(run_id, str) else None
        if run is None:
            raise RpcError(
                ErrorCode.RUN_NOT_FOUND,
                "no run with that id on this connection",
                {"run_id": run_id, "active": sorted(conn.runs)},
            )
        return run

    async def _run_permission_mode(
        self, conn: Connection, params: dict[str, Any]
    ) -> dict[str, Any]:
        """Change the live run's approval mode and file scope.

        The gate and the tool context were fixed at `run.start`; a UI toggle
        made mid-run would otherwise only auto-answer prompts while the built-in
        file tools kept their old scope. This method changes both.
        """
        run = self._connection_run(conn, params)
        mode = params.get("permission_mode")
        if mode not in PERMISSION_MODES:
            raise RpcError(
                ErrorCode.INVALID_PARAMS,
                f"permission_mode must be one of {', '.join(PERMISSION_MODES)}",
                {"permission_mode": mode},
            )
        if isinstance(run.runner, AgentRunner):  # a pilot run asks about the same few in every mode
            run.runner.permission_gate = conn.run_gate(mode)
            run.runner.tool_context.enforce_scope = conn.run_scope(mode)
        return {
            "run_id": run.run_id,
            "permission_mode": mode,
        }

    async def _run_cancel(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        run = self._connection_run(conn, params)
        # Cooperative first, then the hard cancel: the flag is what makes the
        # runner end on run_cancelled instead of vanishing mid-generator.
        run.runner.cancel("cancelled by client")
        if run.task is not None:
            run.task.cancel()
        return {"cancelled": True, "run_id": run.run_id}

    async def _run_steer(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        """Hand the running agent a message for its next turn.

        Refused (``accepted: false``) once the run has decided to end; the
        client then starts a run with the message instead.
        """
        text = params.get("text") or ""
        images = params.get("images") or []
        if not isinstance(text, str):
            raise RpcError(ErrorCode.INVALID_PARAMS, "text must be a string")
        if not isinstance(images, list) or not all(isinstance(i, str) for i in images):
            raise RpcError(ErrorCode.INVALID_PARAMS, "images must be a list of base64 strings")
        if not text.strip() and not images:
            raise RpcError(ErrorCode.INVALID_PARAMS, "nothing to send")
        run_id = params.get("run_id")
        run = conn.runs.get(run_id) if isinstance(run_id, str) else None
        steer_id = run.runner.steer(text.strip(), images) if run is not None else None
        return {"run_id": run_id, "accepted": steer_id is not None, "steer_id": steer_id}

    async def _permission_respond(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        request_id = str(params.get("request_id") or "")
        granted = bool(params.get("granted"))
        scope = str(params.get("scope") or "once")
        if scope not in ("once", "session", "never"):
            raise RpcError(
                ErrorCode.INVALID_PARAMS,
                "scope must be once, session, or never",
                {"scope": scope},
            )
        future = conn.pending.get(request_id)
        if future is None or future.done():
            raise RpcError(
                ErrorCode.INVALID_PARAMS,
                f"no pending permission request {request_id!r} "
                "(it timed out, was already answered, or never existed)",
                {"request_id": request_id},
            )
        future.set_result(PermissionDecision(granted=granted, scope=scope))
        return {"ok": True, "granted": granted, "scope": scope}

    # ------------------------------------------------------------------ models

    async def _resolve_model(self, key: Any) -> ModelRef:
        """An explicit ``provider/model``, or the router's choice for the main role."""
        if isinstance(key, str) and key.strip():
            wanted = key.strip()
            ref = self.catalog.get(wanted)
            if ref is None:
                # A model on a server the user added is only in the catalog
                # after discovery, and `run.start` must not require the client
                # to have listed models first.
                await self.catalog.discover()
                ref = self.catalog.get(wanted)
            if ref is None:
                raise RpcError(
                    ErrorCode.MODEL_UNAVAILABLE,
                    f"unknown model {wanted!r}; call model.list",
                    {"model": wanted},
                )
            return ref
        requirement = Capabilities(tools=True)
        try:
            return self._router().select(requirement, role="main")
        except NoCapableModel as exc:
            raise RpcError(
                ErrorCode.MODEL_UNAVAILABLE,
                str(exc),
                {"policy": str(self._router().rules.policy)},
            ) from exc

    def _router(self) -> ModelRouter:
        from openagent.core.config import get_config

        models = get_config().models
        return ModelRouter(
            self.catalog,
            rules=RoutingRules.from_dict(
                {
                    "policy": models.policy,
                    "default_key": models.default_model,
                    "roles": models.roles,
                }
            ),
        )

    def _system_prompt(self) -> str:
        """The prompt a fresh session starts with.

        The service runs the same product as the CLI, so it uses the same
        prompt; ``ServiceSettings.system_prompt`` exists so tests and the app
        can narrow the persona without touching the CLI.
        """
        if self.settings.system_prompt is not None:
            return self.settings.system_prompt
        from openagent.prompts import load_prompt

        return load_prompt("solocoder")

    async def _build_provider(self, ref: ModelRef) -> Any:
        if self.settings.provider_factory is not None:
            return self.settings.provider_factory(ref)
        try:
            return await self.registry.build_async(ref)
        except ProviderDependencyError as exc:
            raise RpcError(ErrorCode.DEPENDENCY_MISSING, str(exc)) from exc
        except Exception as exc:
            if isinstance(exc, AuthRequired):
                raise RpcError(
                    ErrorCode.NOT_AUTHENTICATED,
                    f"{ref.provider} needs credentials: {exc}",
                    {"provider": ref.provider, "sign_in_hint": getattr(exc, "sign_in_hint", "")},
                ) from exc
            raise RpcError(ErrorCode.PROVIDER_ERROR, f"cannot build {ref.key}: {exc}") from exc

    async def _model_list(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        refs = list(self.catalog.all_models())
        if bool(params.get("discover")):
            discovered = await self.catalog.discover()
            seen = {r.key for r in refs}
            for models in discovered.values():
                for ref in models:
                    if ref.key not in seen:
                        seen.add(ref.key)
                        refs.append(ref)
        router = self._router()
        selected: str | None = None
        try:
            selected = router.select(Capabilities(tools=True), role="main").key
        except NoCapableModel:
            selected = None
        default_key = router.rules.default_key
        # A saved default outlives the curated table it was picked from: change
        # the built-ins and the stored key names a model that is not in the pool.
        # Handing the client a default it cannot select is how the app ends up
        # sending `run.start` for a model it never listed, so the default is
        # reported only when it is one of the rows.
        if default_key and default_key not in {ref.key for ref in refs}:
            default_key = None
        return {
            # The provider's name rides with each row: the app's model menu is
            # one submenu per provider, titled with it.
            "models": [{**r.to_dict(), "provider_label": self._provider_label(r.provider)} for r in refs],
            "policy": str(router.rules.policy),
            "default_model": default_key,
            "selected": selected,
            "discovery_errors": dict(self.catalog.discovery_errors),
        }

    def _provider_label(self, provider: str) -> str:
        spec = self.registry.endpoints.get(provider)
        return spec.label if spec and spec.label else provider

    async def _model_probe(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        ref = await self._resolve_model(params.get("model"))
        result = await self.catalog.probe(ref)
        return {
            "model": ref.key,
            "ok": result.ok,
            "tools": result.tools_ok,
            "latency_ms": result.latency_ms,
            "detail": result.error,
        }

    async def _model_select(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        from openagent.core.config import ConfigManager

        ref = await self._resolve_model(params.get("model"))
        ConfigManager.update_config(default_model=ref.key)
        return {"default_model": ref.key}

    async def _model_add_endpoint(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        """Add a user model server, persist it, and discover what it serves.

        One call does both: a client that only wrote config would still be looking
        at the registry built at process start, and a client that only discovered
        would forget the endpoint on the next launch. The config is the durable
        record; the live registry and catalog are updated together.
        """
        entry: dict[str, Any] = {
            "name": params.get("name"),
            "base_url": params.get("base_url"),
            "wire_api": params.get("wire_api") or "openai-chat",
            "label": params.get("label") or None,
            "local": bool(params.get("local", True)),
            "requires_key": bool(params.get("requires_key", False)),
            "tools": bool(params.get("tools", True)),
            "context_window": int(params.get("context_window", 32768)),
        }
        try:
            spec = spec_from_config(entry)
            add_endpoint_config(entry)
        except (ValueError, TypeError) as exc:
            raise RpcError(ErrorCode.INVALID_PARAMS, str(exc)) from exc

        self.registry.add_endpoint(spec)
        self.catalog.forget(spec.provider)
        discovered = await self.catalog.discover(spec.provider)
        refs = discovered.get(spec.provider, [])
        return {
            "endpoint": {
                "name": spec.provider,
                "label": spec.label,
                "base_url": spec.base_url,
                "wire_api": str(spec.wire_api),
                "local": spec.local,
                "requires_key": spec.auth_mode == AuthMode.API_KEY,
            },
            "models": [ref.to_dict() for ref in refs],
            "discovery_error": self.catalog.discovery_errors.get(spec.provider),
        }

    async def _model_remove_endpoint(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        name = str(params.get("name") or "").strip().lower()
        if not name:
            raise RpcError(ErrorCode.INVALID_PARAMS, "name is required")
        try:
            removed = remove_endpoint_config(name)
        except ValueError as exc:
            raise RpcError(ErrorCode.INVALID_PARAMS, str(exc)) from exc
        self.registry.remove_endpoint(name)
        self.catalog.forget(name)
        return {"name": name, "removed": removed}

    # ------------------------------------------------------------------- auth

    async def _auth_status(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        rows = [
            {**dataclasses.asdict(row), "mode": str(row.mode)}
            for row in self.broker.status()
        ]
        servers = []
        for spec in self.registry.endpoints.values():
            if spec.provider in BUILTIN_PROVIDERS:
                continue
            creds = self.broker.load_credentials(spec.provider)
            has_key = bool(getattr(creds, "api_key", None) or getattr(creds, "bearer_token", None))
            servers.append(
                {
                    "provider": spec.provider,
                    "label": spec.label,
                    "base_url": spec.base_url,
                    "key_set": has_key,
                    "local": spec.local,
                }
            )
        return {"providers": rows, "servers": servers}

    async def _auth_logout(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        provider = str(params.get("provider") or "")
        if not provider:
            raise RpcError(ErrorCode.INVALID_PARAMS, "provider is required")
        removed = self.broker.delete_credentials(provider)
        # Models listed with the key must leave the table with it.
        self.catalog.forget(provider)
        return {"provider": provider, "removed": removed}

    async def _auth_set_key(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        """Store an API key in the Keychain, then list what it can call.

        The key arrives over the user's own 0600 socket and goes straight to
        the Keychain; it is never logged and never answered back.
        """
        from openagent.provider.auth.broker import API_KEY_PROVIDERS

        provider = str(params.get("provider") or "").strip()
        api_key = str(params.get("api_key") or "").strip()
        if not provider or not api_key:
            raise RpcError(ErrorCode.INVALID_PARAMS, "provider and api_key are required")
        try:
            spec = self.registry.endpoint(provider)
        except KeyError as exc:
            raise RpcError(ErrorCode.INVALID_PARAMS, str(exc)) from exc
        if spec.auth_mode is not AuthMode.API_KEY:
            raise RpcError(ErrorCode.INVALID_PARAMS, f"'{provider}' takes no API key ({spec.auth_mode})")

        known = API_KEY_PROVIDERS.get(provider)
        self.broker.save_api_key(provider, api_key, label=known.label if known else spec.label)
        self.catalog.forget(provider)
        models = 0
        # Gemini's ids rotate, and a user server is listed only by discovery;
        # the other built-ins keep their curated rows.
        if spec.discover_path and (spec.wire_api is WireAPI.GEMINI or provider not in BUILTIN_PROVIDERS):
            models = len((await self.catalog.discover(provider)).get(provider, []))
        return {
            "provider": provider,
            "saved": True,
            "models": models,
            "discovery_error": self.catalog.discovery_errors.get(provider),
        }

    async def _auth_login(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        raise RpcError(
            ErrorCode.NOT_IMPLEMENTED,
            "sign-in needs an interactive browser; run `openagent auth login <provider>` in a terminal",
        )

    # ------------------------------------------------------------------ tools

    def _tools(self, ref: Any = None, *, devices: bool = True) -> list[Callable[..., Any]]:
        """``devices`` false leaves out the screen, other apps and the browser."""
        if self.settings.tools is not None:
            return list(self.settings.tools)
        from openagent.apps.solocoder.agent import build_solocoder_tools

        # local models pay for every tool schema in prefill time on each new conversation
        local = bool(getattr(ref, "is_local", False))
        return build_solocoder_tools(
            computer_use=devices and self.settings.computer_use,
            notebooks=not local,
            browser_use=devices and self.settings.browser_use,
            git=not local,
            desktop_use=devices and self.settings.desktop_use,
            video=bool(getattr(getattr(ref, "caps", None), "video", False)),
        )

    async def _tool_list(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        from openagent.core.tool import ToolRegistry

        registry = ToolRegistry()
        for fn in self._tools():
            registry.register(fn)
        return {
            "tools": [
                {
                    "name": entry.name,
                    "description": entry.description,
                    "risk": tool_risk(entry.name),
                    "requires_permission": tool_risk(entry.name) in ASK_BY_DEFAULT,
                    "reason": risk_reason(entry.name),
                }
                for entry in registry.entries
            ]
        }

    # --------------------------------------------------------------- sessions

    async def _session_list(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        return {"sessions": sessions.list_sessions()}

    async def _session_load(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        session_id = sessions.check_session_id(params.get("session_id"))
        session = sessions.load(session_id)
        return {
            "session_id": session_id,
            "system_prompt": session.system_prompt,
            "messages": session.to_list(),
            "model": session.model,
            # The same estimate `context_usage` reports, so a reopened session
            # shows how full it is before its next run.
            "context_tokens": session.token_count + self._request_overhead(session),
        }

    def _request_overhead(self, session: Session) -> int:
        from openagent.core.tool import ToolRegistry
        from openagent.runtime.runner import _fixed_overhead

        registry = ToolRegistry()
        for fn in self._tools():
            registry.register(fn)
        return _fixed_overhead(session.system_prompt, registry.definitions)

    async def _session_save(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        wanted = params.get("session_id")
        run = next(
            (r for r in reversed(list(conn.runs.values())) if not wanted or r.session_id == wanted),
            None,
        )
        if run is None:
            raise RpcError(
                ErrorCode.INVALID_REQUEST,
                "nothing to save on this connection: session.save runs after a run",
            )
        target = sessions.save(run.session, run.session_id)
        return {"path": str(target), "session_id": run.session_id}

    async def _session_delete(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        """Remove one session's file, and report whether there was one.

        One id per call. A list would need partial-failure semantics — three
        removed, one refused, and which of the four did the sidebar drop? — for a
        client that can loop.

        A missing file is not an error: the caller wants the session gone, and a
        row another client already deleted should refresh, not complain.
        """
        session_id = sessions.check_session_id(params.get("session_id"))
        busy = self._live.get(session_id)
        if session_id in self._live:
            raise RpcError(
                ErrorCode.SESSION_BUSY,
                "that session has a run on it; cancel the run first",
                {"session_id": session_id, "run_id": busy.run_id if busy else None},
            )
        self._discard_jobs(session_id)
        self._todos.pop(session_id, None)
        return {"session_id": session_id, "deleted": sessions.delete(session_id)}

    # ----------------------------------------------------------------- config

    async def _config_get(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        from openagent.core.config import get_config

        data = get_config().to_dict()
        keys = params.get("keys")
        if isinstance(keys, list) and keys:
            data = {k: v for k, v in data.items() if k in keys}
        return {"config": data}

    #: What a client may change. Credentials are not on this list: they go
    #: through the CLI, where a human types them.
    MUTABLE_CONFIG = ("policy", "default_model", "roles", "provider")

    async def _config_set(self, conn: Connection, params: dict[str, Any]) -> dict[str, Any]:
        from openagent.core.config import ConfigManager

        values = params.get("values")
        if not isinstance(values, dict) or not values:
            raise RpcError(ErrorCode.INVALID_PARAMS, "values must be a non-empty object")
        unknown = [k for k in values if k not in self.MUTABLE_CONFIG]
        if unknown:
            raise RpcError(
                ErrorCode.INVALID_PARAMS,
                f"not settable over the socket: {', '.join(unknown)}; "
                f"allowed: {', '.join(self.MUTABLE_CONFIG)}",
                {"rejected": unknown},
            )
        ConfigManager.update_config(**values)
        from openagent.core.config import get_config

        return {"config": get_config().to_dict()}


async def _socket_alive(path: Path) -> bool:
    writer = None
    try:
        _, writer = await asyncio.open_unix_connection(path=str(path))
        return True
    except (ConnectionRefusedError, FileNotFoundError, OSError):
        return False
    finally:
        if writer is not None:
            writer.close()


async def _close_provider(provider: Any) -> None:
    closer = getattr(provider, "close", None)
    if not callable(closer):
        return
    try:
        result = closer()
        if hasattr(result, "__await__"):
            await result
    except Exception:
        pass


async def serve(settings: ServiceSettings | None = None) -> AgentService:
    """Start the service and return it (the caller keeps it running)."""
    service = AgentService(settings)
    await service.start()
    return service


__all__ = [
    "AgentService",
    "Connection",
    "DEFAULT_MAX_TURNS",
    "DEFAULT_PERMISSION_TIMEOUT",
    "PERMISSION_MODES",
    "SERVER_VERSION",
    "ServiceSettings",
    "serve",
]
