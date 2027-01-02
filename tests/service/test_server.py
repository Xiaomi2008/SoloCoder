"""The Unix-socket service, end to end.

These are contract tests, not unit tests: they speak to a real server on a real
socket with the real client, because what goes wrong in a sidecar is framing,
ordering, and lifecycle — the things a mocked-stream unit test cannot see. The
SwiftUI ``AgentClient`` is written against ``dev_docs/agent-service-protocol.md``;
these tests execute the same document.
"""

from __future__ import annotations

import asyncio
import dataclasses
import json
import shutil
import sys
import tempfile
from pathlib import Path
from typing import Any

import pytest

from openagent.core.session import Session
from openagent.core.tool import ToolContext, tool
from openagent.provider.auth.tokens import AuthRequired
from openagent.provider.catalog import ModelCatalog
from openagent.service.client import ServiceClient
from openagent.service.protocol import (
    PROTOCOL_VERSION,
    TERMINAL_EVENT_TYPES,
    ErrorCode,
    Method,
    RpcError,
    encode,
    request,
)
from openagent.service.server import AgentService, ServiceSettings
from tests.support.streaming_provider import (
    HangingProvider,
    ScriptedStreamProvider,
    error_turn,
    text_turn,
    tool_turn,
)

TIMEOUT = 10.0


@pytest.fixture(autouse=True)
def isolated_state(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    """Keep the suite out of the real ~/.openagent.

    Every run saves a session, so without this the contract tests litter the
    developer's own session store with fixtures named after test cases.
    """
    home = tmp_path / "home"
    home.mkdir()
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.setenv("XDG_CONFIG_HOME", str(home / ".config"))


@tool
def echo(text: str) -> str:
    """Echo the text back."""
    return f"echo:{text}"


@tool
def peek(text: str) -> str:
    """A tool the risk classifier has never seen, so it needs approval."""
    return f"peeked:{text}"


@tool
def recall(text: str) -> str:
    """A tool classified read-only, so 'ask' mode never prompts for it."""
    return f"recalled:{text}"


class Harness:
    """Services and clients that are guaranteed to be shut down.

    Every test here owns a socket and a client. Leaking one leaves a server
    task running into the next test, and the failure it produces is a timeout
    in an unrelated file.
    """

    def __init__(self, tmp_path: Path) -> None:
        self.tmp_path = tmp_path
        # AF_UNIX paths are capped at 104 bytes on macOS and pytest's tmp_path
        # is ~100 already, so sockets get a short folder of their own.
        self.sock_dir = Path(tempfile.mkdtemp(prefix="oa"))
        self.providers: list[Any] = []
        self._services: list[AgentService] = []
        self._clients: list[ServiceClient] = []

    async def serve(self, **overrides: Any) -> AgentService:
        index = len(self._services)
        settings = ServiceSettings(
            socket_path=self.sock_dir / f"a{index}.sock",
            tools=[echo, peek, recall],
            provider_factory=self.script(
                [tool_turn("peek", {"text": "x"}), text_turn("done")]
            ),
            permission_timeout=0.3,
            # The suite must not probe localhost for models it does not use.
            discover_on_start=False,
        )
        for key, value in overrides.items():
            setattr(settings, key, value)
        service = AgentService(settings)
        await service.start()
        self._services.append(service)
        return service

    def script(self, turns: list[list[Any]]):
        """A provider factory that replays ``turns`` and remembers the provider."""

        def build(ref):
            provider = ScriptedStreamProvider(turns)
            self.providers.append(provider)
            return provider

        return build

    async def connect(self, service: AgentService, **kwargs: Any) -> ServiceClient:
        client = await ServiceClient.connect(
            service.settings.socket_path, client="pytest", **kwargs
        )
        self._clients.append(client)
        return client

    async def run(self, client: ServiceClient, working_dir: Path, **kwargs: Any) -> list[Any]:
        """Start a run and drain its events, with the run's start result attached."""
        started = await client.start_run("go", working_dir, **kwargs)
        events = await collect_events(client)
        return [started, *events]

    async def aclose(self) -> None:
        for client in self._clients:
            await client.close()
        for service in self._services:
            await service.stop()
        shutil.rmtree(self.sock_dir, ignore_errors=True)


async def collect_events(client: ServiceClient) -> list[Any]:
    """Drain one run's events. Times out loudly; a hang in CI is a bug report."""
    async with asyncio.timeout(TIMEOUT):
        return [event async for event in client.events()]


@pytest.fixture
async def harness(tmp_path: Path):
    runner = Harness(tmp_path)
    try:
        yield runner
    finally:
        await runner.aclose()


@pytest.fixture
def workdir(tmp_path: Path) -> Path:
    folder = tmp_path / "project"
    folder.mkdir()
    return folder


@pytest.fixture
async def connected(harness: Harness, workdir: Path):
    """A client on a service whose default script calls a tool that needs approval.

    It grants, because the interesting default is the approved path; the tests
    about refusal build their own client.
    """
    service = await harness.serve()
    return await harness.connect(service, permission_handler=_grant_once)


async def _grant_once(event):
    return True, "once"


# --------------------------------------------------------------- handshake


async def test_hello_reports_the_contract(connected: ServiceClient):
    info = connected.info
    assert info["protocol_version"] == PROTOCOL_VERSION
    assert info["server"] == "openagent"
    assert Method.RUN_START in info["methods"]
    assert "permission_requested" in info["events"]
    assert info["permission_modes"] == ["allow_all", "allow_readonly", "ask"]
    # A client ends a stream on the union of its own terminal set and this one,
    # which is what makes a terminal event added in a later version additive.
    assert sorted(info["terminal_event_types"]) == sorted(TERMINAL_EVENT_TYPES)


async def test_a_protocol_version_the_server_does_not_serve_is_refused(
    harness: Harness,
):
    service = await harness.serve()
    with pytest.raises(RpcError) as exc:
        await harness.connect(service, protocol_version=99)
    assert exc.value.code == ErrorCode.PROTOCOL_MISMATCH
    assert exc.value.data["protocol_version"] == PROTOCOL_VERSION


async def test_the_first_call_must_be_hello(harness: Harness):
    service = await harness.serve()
    reader, writer = await asyncio.open_unix_connection(path=str(service.settings.socket_path))
    try:
        writer.write(encode(request(Method.PING, id="c1").to_dict()))
        await writer.drain()
        async with asyncio.timeout(TIMEOUT):
            reply = json.loads(await reader.readline())
        assert reply["error"]["code"] == ErrorCode.INVALID_REQUEST
        assert reply["id"] == "c1"
    finally:
        writer.close()
        await service.stop()


async def test_ping(connected: ServiceClient):
    assert (await connected.ping())["pong"] is True


async def test_unknown_method_is_reported(connected: ServiceClient):
    with pytest.raises(RpcError) as exc:
        await connected.call("does.not.exist")
    assert exc.value.code == ErrorCode.METHOD_NOT_FOUND
    assert Method.RUN_START in exc.value.data["known"]


async def test_a_malformed_frame_is_answered_then_the_socket_closes(harness: Harness):
    """One bad frame must not take the sidecar down while the app is connected."""
    service = await harness.serve()
    reader, writer = await asyncio.open_unix_connection(path=str(service.settings.socket_path))
    try:
        writer.write(b"this is not json\n")
        await writer.drain()
        async with asyncio.timeout(TIMEOUT):
            reply = json.loads(await reader.readline())
        assert reply["error"]["code"] == ErrorCode.PARSE_ERROR
        assert not await reader.readline()  # the server hung up
    finally:
        writer.close()
        await service.stop()


# --------------------------------------------------------------------- runs


async def test_run_streams_the_documented_sequence(
    harness: Harness, connected: ServiceClient, workdir: Path
):
    """The ordering in §4, asserted literally.

    ``permission_requested`` / ``permission_resolved`` precede the tool events:
    the prompt gates execution, so a client that rendered the tool row first
    would show work that had not been approved.
    """
    started, *events = await harness.run(connected, workdir, permission_mode="ask")
    assert [e.type for e in events] == [
        "run_started",
        "context_usage",
        "message_started",
        "message_completed",
        "permission_requested",
        "permission_resolved",
        "tool_call_started",
        "tool_call_completed",
        "context_usage",
        "message_started",
        "message_delta",
        "message_completed",
        "context_usage",
        "run_completed",
    ]
    assert events[-1].result.stop_reason == "end_turn"
    assert events[-1].run_id == started["run_id"]


async def test_run_start_answers_before_the_first_token(
    harness: Harness, connected: ServiceClient, workdir: Path
):
    """The client needs run_id and session_id to render a cancellable spinner."""
    started = await connected.start_run("go", workdir)
    assert started["run_id"]
    assert started["session_id"]
    assert started["working_dir"] == str(workdir.resolve())
    assert started["model"]
    await collect_events(connected)


async def test_run_start_requires_a_prompt(connected: ServiceClient, workdir: Path):
    with pytest.raises(RpcError) as exc:
        await connected.start_run("   ", workdir)
    assert exc.value.code == ErrorCode.INVALID_PARAMS


async def test_working_dir_must_be_absolute_existing_and_not_root(
    connected: ServiceClient, tmp_path: Path
):
    for bad, why in [
        ("relative/dir", "relative path"),
        (str(tmp_path / "missing"), "missing directory"),
        ("/", "filesystem root"),
    ]:
        with pytest.raises(RpcError) as exc:
            await connected.start_run("go", bad)
        assert exc.value.code == ErrorCode.WORKING_DIR_DENIED, why


async def test_roots_are_enforced(harness: Harness, tmp_path: Path):
    allowed = tmp_path / "granted"
    allowed.mkdir()
    outside = tmp_path / "elsewhere"
    outside.mkdir()
    service = await harness.serve(roots=(str(allowed),))
    client = await harness.connect(service)

    with pytest.raises(RpcError) as exc:
        await client.start_run("go", str(outside))
    assert exc.value.code == ErrorCode.WORKING_DIR_DENIED
    assert str(allowed) in exc.value.data["roots"]

    nested = allowed / "nested"
    nested.mkdir()
    started = await client.start_run("go", str(nested), permission_mode="allow_all")
    assert started["working_dir"] == str(nested.resolve())
    await collect_events(client)


async def test_reasoning_effort_reaches_the_provider(
    connected: ServiceClient, harness: Harness, workdir: Path
):
    """The knob that stops a reasoning model from thinking away the run.

    Measured on `swift-1.5-iq3_s`: the default spent 686,439 characters on
    private reasoning and emitted no answer at all; `reasoning_effort="none"`
    answered in 1.1 seconds. The value has to reach the provider request, not
    just be accepted by the service.
    """
    await harness.run(connected, workdir, reasoning_effort="none")

    kwargs = harness.providers[0].calls[0]["kwargs"]
    assert kwargs.get("reasoning_effort") == "none"


async def test_an_unknown_reasoning_effort_is_refused(connected: ServiceClient, workdir: Path):
    """The literals are wire values; a typo must not silently mean "the model decides"."""
    with pytest.raises(RpcError) as exc:
        await connected.start_run("go", workdir, reasoning_effort="sideways")
    assert exc.value.code == ErrorCode.INVALID_PARAMS
    assert "reasoning_effort" in exc.value.message


async def test_a_level_the_model_does_not_list_is_refused_up_front(harness: Harness, workdir: Path):
    """The ChatGPT backend lists each model's levels and 400s the rest mid-run."""
    from openagent.provider.model_ref import Capabilities, ModelRef

    class ListedCatalog:
        def get(self, key):
            caps = Capabilities(tools=True, reasoning=True, reasoning_efforts=("low", "high"))
            return ModelRef(model="gpt", provider="openai_oauth", wire_api="openai-responses", caps=caps)

        async def discover(self):
            pass

        def all_models(self):
            return []

    settings = ServiceSettings(
        socket_path=harness.sock_dir / "listed.sock",
        tools=[echo],
        provider_factory=harness.script([text_turn("ok")]),
        discover_on_start=False,
    )
    service = AgentService(settings, catalog=ListedCatalog())  # type: ignore[arg-type]
    await service.start()
    try:
        client = await harness.connect(service)
        with pytest.raises(RpcError) as exc:
            await client.start_run("go", workdir, model="openai_oauth/gpt", reasoning_effort="none")
        assert exc.value.code == ErrorCode.INVALID_PARAMS
        assert exc.value.data["supported"] == ["low", "high"]

        await client.start_run("go", workdir, model="openai_oauth/gpt", reasoning_effort="high")
        assert (await collect_events(client))[-1].type == "run_completed"
    finally:
        await service.stop()


async def test_working_dir_reaches_the_tools(harness: Harness, tmp_path: Path):
    """The run's scope is what a relative path means — the point of §5.

    A tool that wrote through the process CWD would write into the .app bundle
    when launchd starts the sidecar.
    """
    seen: list[str] = []

    @tool
    def touch(name: str, tool_context: ToolContext) -> str:
        """Write a file inside the run's working directory."""
        path = tool_context.resolve(name)
        seen.append(str(path))
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("hi")
        return f"wrote {path.name}"

    project = tmp_path / "project"
    (project / "sub").mkdir(parents=True)
    service = await harness.serve(
        tools=[touch],
        provider_factory=harness.script(
            [tool_turn("touch", {"name": "sub/note.txt"}), text_turn("done")]
        ),
    )
    client = await harness.connect(service)
    started, *events = await harness.run(client, project, permission_mode="allow_all")

    assert "tool_call_completed" in [e.type for e in events]
    assert seen == [str(project / "sub" / "note.txt")]
    assert (project / "sub" / "note.txt").read_text() == "hi"


async def test_a_second_run_on_a_busy_session_is_refused(harness: Harness, workdir: Path):
    """A queue here is a UI that silently loses work; refuse it out loud."""
    service = await harness.serve(provider_factory=lambda ref: HangingProvider())
    client = await harness.connect(service)

    started = await client.start_run("go", workdir)
    with pytest.raises(RpcError) as exc:
        await client.start_run("second", workdir, session_id=started["session_id"])
    assert exc.value.code == ErrorCode.SESSION_BUSY
    assert exc.value.data["run_id"] == started["run_id"]

    await client.cancel(started["run_id"])
    events = await collect_events(client)
    assert events[-1].type == "run_cancelled"


async def test_run_failed_survives_the_wire(harness: Harness, workdir: Path):
    """A provider failure is an event, not a closed socket: the client needs to
    render the error and keep the session it built."""
    service = await harness.serve(
        provider_factory=harness.script([error_turn("upstream exploded")])
    )
    client = await harness.connect(service)
    _, *events = await harness.run(client, workdir)

    assert events[-1].type == "run_failed"
    assert "upstream exploded" in events[-1].error
    assert "run_completed" not in [e.type for e in events]


# -------------------------------------------------------------- permissions


async def test_permission_grant_runs_the_tool(harness: Harness, workdir: Path):
    asked: list[str] = []

    async def grant(event):
        asked.append(event.tool_name)
        return True, "once"

    service = await harness.serve()
    client = await harness.connect(service, permission_handler=grant)
    _, *events = await harness.run(client, workdir, permission_mode="ask")

    types = [e.type for e in events]
    assert asked == ["peek"]
    assert types.index("permission_resolved") < types.index("tool_call_started")
    resolved = next(e for e in events if e.type == "permission_resolved")
    assert (resolved.granted, resolved.scope) == (True, "once")


async def test_denial_is_a_tool_result_and_no_tool_event_is_emitted(
    harness: Harness, workdir: Path
):
    """A refusal is not a crash: the model must be told, and the UI must not
    show a tool that never ran."""
    service = await harness.serve()
    client = await harness.connect(service, permission_handler=_deny)
    _, *events = await harness.run(client, workdir, permission_mode="ask")

    types = [e.type for e in events]
    assert "tool_call_started" not in types
    assert types[-1] == "run_completed"
    shown_to_model = carried_history(harness.providers[0].calls[1]["messages"])
    assert "Permission denied" in shown_to_model


async def _deny(event):
    return False, "once"


def carried_history(messages: list[Any]) -> str:
    """JSON for a message list, in the shape the model is given.

    Takes provider ``Message`` objects — serialized through ``Session``, the same
    path the providers themselves use — or already-serialized session dicts from
    ``session.load``. Both answer the same question: did this reach the model?
    """
    if messages and not dataclasses.is_dataclass(messages[0]):
        return json.dumps(messages)
    session = Session()
    session.replace_history(messages)
    return json.dumps(session.to_list())


async def test_an_unanswered_prompt_refuses_the_tool(harness: Harness, workdir: Path):
    """No answer is not consent. The run continues, on a denial."""
    service = await harness.serve(permission_timeout=0.3)
    client = await harness.connect(service)  # no permission handler
    _, *events = await harness.run(client, workdir, permission_mode="ask")

    resolved = next(e for e in events if e.type == "permission_resolved")
    assert resolved.granted is False
    assert "no answer" in resolved.reason
    assert events[-1].type == "run_completed"


async def test_session_scope_stops_asking_after_the_first_yes(harness: Harness, workdir: Path):
    asked: list[str] = []

    async def grant(event):
        asked.append(event.tool_name)
        return True, "session"

    service = await harness.serve(
        provider_factory=harness.script(
            [
                tool_turn("peek", {"text": "a"}, id="c1"),
                tool_turn("peek", {"text": "b"}, id="c2"),
                text_turn("done"),
            ]
        )
    )
    client = await harness.connect(service, permission_handler=grant)
    _, *events = await harness.run(client, workdir, permission_mode="ask")

    assert asked == ["peek"], "the second call must reuse the session grant"
    assert [e.type for e in events].count("permission_requested") == 1
    assert [e.type for e in events].count("tool_call_completed") == 2


async def test_allow_readonly_never_prompts_and_refuses_writes(harness: Harness, workdir: Path):
    asked: list[str] = []

    async def grant(event):
        asked.append(event.tool_name)
        return True, "once"

    service = await harness.serve()
    client = await harness.connect(service, permission_handler=grant)
    _, *events = await harness.run(client, workdir, permission_mode="allow_readonly")

    assert asked == [], "nobody is asked in this mode"
    assert "permission_requested" not in [e.type for e in events]
    assert "tool_call_started" not in [e.type for e in events]
    assert events[-1].type == "run_completed"


# ------------------------------------------------------------- cancellation


async def test_run_permission_mode_changes_the_live_run(harness: Harness, workdir: Path):
    """A mid-run Tools toggle must change the gate and the file scope together.

    `run.start` fixes both; without this method the app could switch to Auto
    while the built-in file tools kept their old scope.
    """
    service = await harness.serve(provider_factory=lambda ref: HangingProvider())
    client = await harness.connect(service)
    started = await client.start_run("go", workdir, permission_mode="ask")

    changed = await client.set_permission_mode(started["run_id"], "allow_all")
    assert changed["run_id"] == started["run_id"]
    assert changed["permission_mode"] == "allow_all"

    changed_back = await client.set_permission_mode(started["run_id"], "ask")
    assert changed_back["permission_mode"] == "ask"

    await client.cancel(started["run_id"])
    await collect_events(client)


async def test_cancel_ends_the_run_on_run_cancelled(harness: Harness, workdir: Path):
    service = await harness.serve(provider_factory=lambda ref: HangingProvider())
    client = await harness.connect(service)

    started = await client.start_run("go", workdir)
    await client.cancel(started["run_id"])
    events = await collect_events(client)

    assert events[-1].type == "run_cancelled"
    assert events[-1].reason


async def test_cancelling_an_unknown_run_is_reported(connected: ServiceClient):
    with pytest.raises(RpcError) as exc:
        await connected.cancel("run_nope")
    assert exc.value.code == ErrorCode.RUN_NOT_FOUND


async def test_disconnect_cancels_the_run_and_closes_the_provider(
    harness: Harness, workdir: Path
):
    """A dead client must not leave an agent running bash with nobody watching."""
    provider = HangingProvider()
    service = await harness.serve(provider_factory=lambda ref: provider)
    client = await harness.connect(service)
    await client.start_run("go", workdir)
    await client.close()

    async with asyncio.timeout(TIMEOUT):
        while service.active_connections:
            await asyncio.sleep(0.02)
    assert provider.closed, "the provider is closed even when the client vanishes"


async def test_the_provider_is_closed_after_every_run(harness: Harness, workdir: Path):
    service = await harness.serve()
    client = await harness.connect(service)
    await harness.run(client, workdir, permission_mode="allow_all")

    assert harness.providers, "the service built a provider"
    assert all(p.closed for p in harness.providers), "a long-lived app leaks a pool per run"


# ----------------------------------------------------------- sessions, models


async def test_a_session_survives_a_reconnect(harness: Harness, workdir: Path):
    """The event stream is not resumable; the session is. That is what a reconnect is."""
    first = await harness.connect(await harness.serve())
    started = await first.start_run(
        "first question", workdir, permission_mode="allow_all"
    )
    await collect_events(first)
    await first.close()

    second = await harness.connect(await harness.serve())
    rows = await second.sessions()
    ids = [row["session_id"] for row in rows]
    assert started["session_id"] in ids
    row = rows[ids.index(started["session_id"])]
    assert row["message_count"] > 0, "the session was saved empty"

    loaded = await second.load_session(started["session_id"])
    assert loaded[0]["content"] == "first question"

    await second.start_run(
        "second question", workdir, session_id=started["session_id"], permission_mode="allow_all"
    )
    events = await collect_events(second)
    assert events[-1].type == "run_completed"

    resumed = harness.providers[1].calls[0]["messages"]
    history = carried_history(resumed)
    assert "first question" in history, "the resumed run must carry the conversation"
    assert "second question" in history


async def test_a_session_remembers_the_model_it_ran_on(harness: Harness, workdir: Path):
    """Sessions run side by side on different servers; reopening one keeps its own."""
    client = await harness.connect(await harness.serve())
    started = await client.start_run("go", workdir, permission_mode="allow_all")
    await collect_events(client)

    loaded = await client.call(Method.SESSION_LOAD, {"session_id": started["session_id"]})
    assert loaded["model"] == started["model"]


async def test_session_ids_are_validated(connected: ServiceClient, workdir: Path):
    for bad in ["../../etc/passwd", "a/b", "sess/../x", "x" * 65, "..", ".hidden"]:
        with pytest.raises(RpcError) as exc:
            await connected.start_run("go", workdir, session_id=bad)
        assert exc.value.code == ErrorCode.INVALID_PARAMS, bad


async def test_an_empty_session_id_starts_a_fresh_session(harness: Harness, workdir: Path):
    """`""` is not a resume target: it means "start fresh".

    Forwarding it as a resume id would be a session-not-found error, which is
    not what the client means and not what the user asked for.
    """
    service = await harness.serve()
    client = await harness.connect(service)

    started = await client.start_run("go", workdir, session_id="")
    assert started["session_id"]
    events = await collect_events(client)
    assert events[-1].type == "run_completed"


# ------------------------------------------------------------------ delete
#
# The sidebar names sessions and removes them, and the two facts it needs are
# the title and the refusal. A delete that lands during a run is the one that
# can lose data: the run saves its session when it ends, so a file the user
# watched disappear would come back a second later.


async def test_the_list_names_each_session(harness: Harness, workdir: Path):
    client = await harness.connect(await harness.serve())
    started = await client.start_run(
        "why the tests are flaky", workdir, permission_mode="allow_all"
    )
    await collect_events(client)

    rows = await client.sessions()
    ids = [row["session_id"] for row in rows]
    row = rows[ids.index(started["session_id"])]
    assert row["title"] == "why the tests are flaky"


async def test_session_delete_removes_the_session(harness: Harness, workdir: Path):
    client = await harness.connect(await harness.serve())
    started = await client.start_run("a question worth naming", workdir, permission_mode="allow_all")
    await collect_events(client)

    assert await client.delete_session(started["session_id"]) is True
    assert started["session_id"] not in [row["session_id"] for row in await client.sessions()]


async def test_deleting_a_session_that_is_not_there_is_answered_not_refused(harness: Harness):
    """A row another client deleted is a refresh, not an error."""
    client = await harness.connect(await harness.serve())
    assert await client.delete_session("sess_ghost") is False


async def test_a_run_in_flight_holds_its_session(harness: Harness, workdir: Path):
    service = await harness.serve(provider_factory=lambda ref: HangingProvider())
    client = await harness.connect(service)
    started = await client.start_run("go", workdir)

    with pytest.raises(RpcError) as exc:
        await client.delete_session(started["session_id"])
    assert exc.value.code == ErrorCode.SESSION_BUSY
    assert exc.value.data["run_id"] == started["run_id"]

    await client.cancel(started["run_id"])
    await collect_events(client)
    assert await client.delete_session(started["session_id"]) is True, "the claim is released"


async def test_a_run_on_another_connection_holds_the_session(harness: Harness, workdir: Path):
    """The CLI and the app can resume the same id at once, and the guard is the
    service's, not the connection's."""
    service = await harness.serve(provider_factory=lambda ref: HangingProvider())
    first = await harness.connect(service)
    second = await harness.connect(service)
    started = await first.start_run("go", workdir)

    with pytest.raises(RpcError) as exc:
        await second.delete_session(started["session_id"])
    assert exc.value.code == ErrorCode.SESSION_BUSY

    await first.cancel(started["run_id"])
    await collect_events(first)


async def test_session_delete_validates_the_id(connected: ServiceClient):
    """The id is the only key a client may use; the row's `path` is a fact the
    list reports for the human, never an input."""
    for bad in ["../../etc/passwd", "a/b", "x" * 65, ".hidden"]:
        with pytest.raises(RpcError) as exc:
            await connected.delete_session(bad)
        assert exc.value.code == ErrorCode.INVALID_PARAMS, bad


async def test_session_save_after_a_run_says_the_service_already_saved_it(
    connected: ServiceClient, workdir: Path
):
    """Pinned, because the message is the contract and no test covered it.

    `_session_save` reads `conn.run`, and `_pump`'s `finally` clears it when the
    run ends — so after a run the method answers with an error. That is honest:
    the service saved the session in the same `finally`, so the client asking is
    asking for a write that has happened. A client that treats the answer as a
    failure is a client that shows an error for nothing.
    """
    await connected.start_run("go", workdir, permission_mode="allow_all")
    await collect_events(connected)

    with pytest.raises(RpcError) as exc:
        await connected.call(Method.SESSION_SAVE)
    assert exc.value.code == ErrorCode.INVALID_REQUEST
    assert "session.save runs after a run" in exc.value.message


async def test_model_list_reports_policy_and_selection(connected: ServiceClient):
    data = await connected.models()
    assert data["models"], "the catalog is static, so it is never empty"
    assert data["policy"] == "local_first"
    assert "selected" in data
    assert {m["provider"] for m in data["models"]} >= {"lmstudio", "anthropic"}
    # The app's model menu groups rows under these names.
    labels = {m["provider"]: m["provider_label"] for m in data["models"]}
    assert labels["lmstudio"] == "LM Studio"
    assert labels["gemini"] == "Google Gemini API"


async def test_add_endpoint_discovers_and_updates_the_model_list(harness: Harness):
    """Adding a base URL must persist the endpoint and show what it serves.

    The model list is not a static catalog: the service discovers the server,
    and the client's next `model.list` sees the new rows. Removing the endpoint
    must make those rows disappear, not linger from the discovery cache.
    """

    async def handler(reader: asyncio.StreamReader, writer: asyncio.StreamWriter):
        request = await reader.readline()
        while True:
            header = await reader.readline()
            if header in (b"\r\n", b"\n", b""):
                break
        body = json.dumps(
            {"data": [{"id": "tiny-model", "meta": {"context_length": 8192}}]}
        ).encode()
        response = (
            b"HTTP/1.1 200 OK\r\n"
            b"Content-Type: application/json\r\n"
            + f"Content-Length: {len(body)}\r\n".encode()
            + b"Connection: close\r\n\r\n"
            + body
        )
        writer.write(response)
        await writer.drain()
        writer.close()
        _ = request  # the path is /v1/models; no routing needed for this test

    server = await asyncio.start_server(handler, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    try:
        service = await harness.serve()
        client = await harness.connect(service)

        result = await client.add_endpoint(
            "tiny", f"http://127.0.0.1:{port}/v1", local=True
        )
        assert result["endpoint"]["name"] == "tiny"
        assert result["endpoint"]["base_url"] == f"http://127.0.0.1:{port}/v1"
        assert result["discovery_error"] is None
        assert [m["model"] for m in result["models"]] == ["tiny-model"]

        keys = {
            f"{m['provider']}/{m['model']}"
            for m in (await client.models())["models"]
        }
        assert "tiny/tiny-model" in keys

        assert await client.remove_endpoint("tiny") is True
        keys = {
            f"{m['provider']}/{m['model']}"
            for m in (await client.models())["models"]
        }
        assert "tiny/tiny-model" not in keys
    finally:
        server.close()
        await server.wait_closed()


async def test_a_stored_default_that_names_no_row_is_not_reported(
    harness: Harness, monkeypatch
):
    """A saved default outlives the curated table it was picked from.

    The app adopts `default_model` when it has no selection of its own, so a
    default the pool does not contain is a key the app will send to `run.start`
    and be answered "unknown model" — for a model it never saw in the picker.
    """
    from openagent.core import config as core_config

    cfg = core_config.Config()
    cfg.models.default_model = "anthropic_oauth/claude-sonnet-4-5"
    monkeypatch.setattr(core_config, "get_config", lambda: cfg)

    service = await harness.serve()
    client = await harness.connect(service)
    data = await client.models()
    keys = {f"{m['provider']}/{m['model']}" for m in data["models"]}
    assert "anthropic_oauth/claude-sonnet-4-5" not in keys
    assert data["default_model"] is None

    # A default that is one of the rows is reported untouched.
    cfg.models.default_model = "anthropic/claude-sonnet-5-5"
    assert (await client.models())["default_model"] == "anthropic/claude-sonnet-5-5"


async def test_startup_warms_the_catalog(harness: Harness):
    """A model server the user added is only in the catalog after discovery.

    The app opens the model picker before it runs anything, so the sidecar
    probes at startup; a client must not have to know to ask.
    """

    class SpyCatalog:
        def __init__(self):
            self.discovered = 0

        async def discover(self):
            self.discovered += 1

    spy = SpyCatalog()
    settings = ServiceSettings(
        socket_path=harness.sock_dir / "warm.sock",
        tools=[echo],
        provider_factory=harness.script([text_turn("ok")]),
    )
    service = AgentService(settings, catalog=spy)  # type: ignore[arg-type]
    await service.start()
    try:
        async with asyncio.timeout(TIMEOUT):
            while spy.discovered == 0:
                await asyncio.sleep(0.02)
    finally:
        await service.stop()

    settings_quiet = ServiceSettings(
        socket_path=harness.sock_dir / "quiet.sock",
        tools=[echo],
        provider_factory=harness.script([text_turn("ok")]),
        discover_on_start=False,
    )
    spy2 = SpyCatalog()
    quiet = AgentService(settings_quiet, catalog=spy2)  # type: ignore[arg-type]
    await quiet.start()
    await quiet.stop()
    assert spy2.discovered == 0, "tests and embedders can turn probing off"


async def test_naming_a_session_starts_it(connected: ServiceClient, workdir: Path):
    """`--session my-name` on a first run must work, not report not-found."""
    started = await connected.start_run(
        "first", workdir, session_id="proj_alpha", permission_mode="allow_all"
    )
    assert started["session_id"] == "proj_alpha"
    await collect_events(connected)

    rows = await connected.sessions()
    assert "proj_alpha" in {row["session_id"] for row in rows}

    # ...and the next run on that name carries the first one.
    second = await connected.start_run(
        "second", workdir, session_id="proj_alpha", permission_mode="allow_all"
    )
    assert second["session_id"] == "proj_alpha"
    await collect_events(connected)
    carried = await connected.load_session("proj_alpha")
    # Tool results are user-role messages with list content; the prompts are the
    # plain strings, in order.
    prompts = [m["content"] for m in carried if m["role"] == "user" and isinstance(m["content"], str)]
    assert prompts == ["first", "second"]


async def test_a_model_the_catalog_only_knows_after_discovery_can_be_selected(
    harness: Harness, workdir: Path
):
    """``run.start(model=...)`` must not require the client to have listed first."""

    class LateCatalog:
        def __init__(self):
            self.calls = 0

        def get(self, key):
            if self.calls == 0:
                return None
            from openagent.provider.model_ref import ModelRef

            return ModelRef(model="late", provider="lan", wire_api="openai-chat")

        async def discover(self):
            self.calls += 1

        def all_models(self):
            return []

    catalog = LateCatalog()
    settings = ServiceSettings(
        socket_path=harness.sock_dir / "late.sock",
        tools=[echo],
        provider_factory=harness.script([text_turn("ok")]),
        discover_on_start=False,
    )
    service = AgentService(settings, catalog=catalog)  # type: ignore[arg-type]
    await service.start()
    try:
        client = await harness.connect(service)
        started = await client.start_run("go", workdir, model="lan/late")
        assert started["model"] == "lan/late"
        events = await collect_events(client)
        assert events[-1].type == "run_completed"
        assert catalog.calls == 1
    finally:
        await service.stop()


async def test_an_unknown_model_is_reported_as_unavailable(
    connected: ServiceClient, workdir: Path
):
    with pytest.raises(RpcError) as exc:
        await connected.start_run("go", workdir, model="nosuchprovider/nosuchmodel")
    assert exc.value.code == ErrorCode.MODEL_UNAVAILABLE


async def test_missing_credentials_become_not_authenticated(harness: Harness, workdir: Path):
    """The app's sign-in screen is driven by this error, so it must carry the hint."""

    class NoAuthRegistry:
        endpoints: dict = {}

        def __init__(self):
            self.broker = None

        async def build_async(self, ref):
            raise AuthRequired(
                "anthropic",
                "no API key for anthropic",
                "openagent auth login anthropic",
            )

    registry = NoAuthRegistry()
    from openagent.provider.auth.broker import AuthBroker
    from openagent.provider.registry import ProviderRegistry

    signed_out = AgentService(
        ServiceSettings(
            socket_path=harness.sock_dir / "noauth.sock",
            tools=[echo],
        ),
        registry=registry,  # type: ignore[arg-type]
        # A real catalog: the model must resolve and the *credential* must be
        # what fails, which is the case the app's sign-in screen handles.
        catalog=ModelCatalog(ProviderRegistry(broker=AuthBroker())),
    )
    await signed_out.start()
    try:
        client = await harness.connect(signed_out)
        with pytest.raises(RpcError) as exc:
            await client.start_run("go", workdir, model="anthropic/claude-sonnet-5-5")
        assert exc.value.code == ErrorCode.NOT_AUTHENTICATED
        assert exc.value.data["sign_in_hint"] == "openagent auth login anthropic"
    finally:
        await signed_out.stop()


async def test_tool_list_names_the_risk_of_every_tool(connected: ServiceClient):
    tools = {row["name"]: row for row in await connected.tools()}
    assert set(tools) == {"echo", "peek", "recall"}
    # An unclassified tool is the fail-closed case: it needs approval.
    assert tools["peek"]["risk"] == "unknown"
    assert tools["peek"]["requires_permission"] is True
    assert tools["recall"]["risk"] == "read"
    assert tools["recall"]["requires_permission"] is False


async def test_config_get_and_set_are_narrow(connected: ServiceClient):
    config = await connected.config(["models"])
    assert config["models"]["policy"] == "local_first"

    with pytest.raises(RpcError) as exc:
        await connected.call(Method.CONFIG_SET, {"values": {"tavily_api_key": "sk-nope"}})
    assert exc.value.code == ErrorCode.INVALID_PARAMS
    assert "tavily_api_key" in exc.value.data["rejected"]

    updated = await connected.call(Method.CONFIG_SET, {"values": {"policy": "cloud_first"}})
    assert updated["config"]["models"]["policy"] == "cloud_first"


async def test_auth_status_reports_providers_and_servers(connected: ServiceClient):
    data = await connected.auth_status()
    assert data["providers"], "the built-in providers are always listed"
    assert {"provider", "mode", "configured"} <= set(data["providers"][0])
    assert isinstance(data["servers"], list)


async def test_auth_login_is_refused_with_a_usable_hint(connected: ServiceClient):
    with pytest.raises(RpcError) as exc:
        await connected.call(Method.AUTH_LOGIN, {"provider": "anthropic"})
    assert exc.value.code == ErrorCode.NOT_IMPLEMENTED
    assert "openagent auth login" in exc.value.message


async def test_an_api_key_is_stored_listed_and_removed(harness: Harness, monkeypatch):
    """The app stores a Gemini key over the socket; the key is never answered
    back, its models are read at once, and logout takes them away again."""
    from openagent.provider.auth.broker import AuthBroker

    class Store(dict):
        get_secret = dict.get

        def set_secret(self, name, value):
            self[name] = value
            return True

        def delete_secret(self, name):
            return self.pop(name, None) is not None

        def quarantine_secret(self, name):
            return self.pop(name, None)

    service = await harness.serve()
    broker = AuthBroker(store=Store(), env={})  # never the real Keychain
    service.broker = broker
    service.registry.broker = broker
    asked: list[str] = []
    forgotten: list[str] = []

    async def discover(provider=None, **kwargs):
        asked.append(provider)
        return {provider: [service.registry.ref(provider, "gemini-3-flash-preview")]}

    monkeypatch.setattr(service.catalog, "discover", discover)
    monkeypatch.setattr(service.catalog, "forget", forgotten.append)
    client = await harness.connect(service)

    result = await client.call(Method.AUTH_SET_KEY, {"provider": "gemini", "api_key": " AIza-secret "})
    assert result == {"provider": "gemini", "saved": True, "models": 1, "discovery_error": None}
    assert "AIza" not in json.dumps(result)
    assert broker.load_credentials("gemini").api_key == "AIza-secret"
    assert asked == ["gemini"]
    row = next(r for r in (await client.auth_status())["providers"] if r["provider"] == "gemini")
    assert row["configured"] is True

    removed = await client.call(Method.AUTH_LOGOUT, {"provider": "gemini"})
    assert removed["removed"] is True
    assert forgotten == ["gemini", "gemini"]

    for bad in ({"provider": "gemini"}, {"provider": "nope", "api_key": "k"},
                {"provider": "anthropic_oauth", "api_key": "k"}):
        with pytest.raises(RpcError) as exc:
            await client.call(Method.AUTH_SET_KEY, bad)
        assert exc.value.code == ErrorCode.INVALID_PARAMS


async def test_a_run_compacts_against_the_models_own_window(
    connected: ServiceClient, harness: Harness, workdir: Path, monkeypatch
):
    """Every model used to get the 128k default: a 32k local model overflowed
    before compaction ran, and a 500k one was summarised at a fifth of its
    window."""
    from openagent.service import server as server_module

    built: list[Any] = []

    class Recording(server_module.AgentRunner):
        def __init__(self, *args: Any, **kwargs: Any) -> None:
            super().__init__(*args, **kwargs)
            built.append(self)

    monkeypatch.setattr(server_module, "AgentRunner", Recording)
    events = await harness.run(connected, workdir, permission_mode="allow_all")

    service = harness._services[0]
    ref = await service._resolve_model(events[0]["model"])
    assert built[0].context_window == ref.caps.context_window
    assert built[0].max_output_tokens == ref.caps.max_output_tokens
    usage = [e for e in events if getattr(e, "type", None) == "context_usage"]
    assert usage and usage[-1].context_window == ref.caps.context_window
    assert 0 < usage[-1].used_tokens < usage[-1].compact_at < ref.caps.context_window


async def test_a_server_that_needs_a_key_is_added_then_unlocked_and_can_move(harness: Harness):
    """The app's Add form: add the server, save its key, read its models. Adding
    the same name again at a new address keeps the key."""
    from openagent.provider.auth.broker import AuthBroker

    class Store(dict):
        get_secret = dict.get

        def set_secret(self, name, value):
            self[name] = value
            return True

        def delete_secret(self, name):
            return self.pop(name, None) is not None

        def quarantine_secret(self, name):
            return self.pop(name, None)

    async def handler(reader: asyncio.StreamReader, writer: asyncio.StreamWriter):
        head = (await reader.readuntil(b"\r\n\r\n")).decode().lower()
        allowed = "authorization: bearer right-key\r\n" in head
        body = json.dumps({"data": [{"id": "big"}, {"id": "small"}]} if allowed else {"error": "no"}).encode()
        status = "200 OK" if allowed else "401 Unauthorized"
        writer.write(
            f"HTTP/1.1 {status}\r\nContent-Type: application/json\r\n"
            f"Content-Length: {len(body)}\r\nConnection: close\r\n\r\n".encode() + body
        )
        await writer.drain()
        writer.close()

    servers = [await asyncio.start_server(handler, "127.0.0.1", 0) for _ in range(2)]
    old, new = (f"http://127.0.0.1:{s.sockets[0].getsockname()[1]}/v1" for s in servers)
    try:
        service = await harness.serve()
        broker = AuthBroker(store=Store(), env={})  # never the real Keychain
        service.broker = broker
        service.registry.broker = broker
        client = await harness.connect(service)

        added = await client.add_endpoint("nas", old, local=True, requires_key=True)
        assert added["models"] == []
        # The app recognises these words and points at its own key field.
        assert "needs an API key" in added["discovery_error"]

        wrong = await client.call(Method.AUTH_SET_KEY, {"provider": "nas", "api_key": "wrong"})
        assert wrong["models"] == 0 and "needs an API key" in wrong["discovery_error"]

        right = await client.call(Method.AUTH_SET_KEY, {"provider": "nas", "api_key": "right-key"})
        assert right == {"provider": "nas", "saved": True, "models": 2, "discovery_error": None}

        moved = await client.add_endpoint("nas", new, local=True, requires_key=True)
        assert moved["endpoint"]["base_url"] == new
        assert len(moved["models"]) == 2
    finally:
        for server in servers:
            server.close()


async def test_voice_runs_answer_for_speech_without_changing_the_saved_prompt(
    harness: Harness, workdir: Path
):
    """`voice` adds the spoken-answer note to what the model sees, not to the session:
    reopening the conversation shows the prompt it was started with."""
    service = await harness.serve(provider_factory=harness.script([text_turn("hi")]))
    client = await harness.connect(service)
    started = await client.start_run("hello", workdir, voice=True)
    await collect_events(client)
    sent = harness.providers[-1].calls[0]["system_prompt"]
    assert sent.startswith("# Voice mode") and "No markdown" in sent
    loaded = await client.call(Method.SESSION_LOAD, {"session_id": started["session_id"]})
    assert "Voice mode" not in loaded["system_prompt"]

    service.settings.provider_factory = harness.script([text_turn("typed")])
    await client.start_run("and now typed", workdir, session_id=started["session_id"])
    await collect_events(client)
    assert "Voice mode" not in harness.providers[-1].calls[0]["system_prompt"]


async def test_voice_must_be_a_boolean(connected: ServiceClient, workdir: Path):
    with pytest.raises(RpcError) as exc:
        await connected.call(
            Method.RUN_START, {"prompt": "go", "working_dir": str(workdir), "voice": "yes"}
        )
    assert exc.value.code == ErrorCode.INVALID_PARAMS


def _pilot_hands(monkeypatch: pytest.MonkeyPatch, tmp_path: Path, **screen: Any) -> Path:
    """A service whose screen helper is a script."""
    from openagent.pilot import hands

    helper, log = tmp_path / "solocoder-hands", tmp_path / "hands.log"
    script = Path(__file__).parents[1] / "pilot" / "fake_hands.py"
    helper.write_text(f"#!/bin/sh\nexec '{sys.executable}' '{script}' '{log}' '{json.dumps(screen)}'\n")
    helper.chmod(0o755)
    monkeypatch.setenv("OPENAGENT_HANDS", str(helper))
    monkeypatch.setattr(hands.sys, "platform", "darwin")
    return log


async def test_a_pilot_run_works_the_screen_and_asks_even_in_allow_all(
    harness: Harness, workdir: Path, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    log = _pilot_hands(monkeypatch, tmp_path, **{"1000": "Send"})
    service = await harness.serve(
        provider_factory=harness.script([text_turn('press cmd+n\nclick 500 500 "Send"\n'), text_turn('done "Sent."')]),
        permission_timeout=5,
    )
    client = await harness.connect(service)
    assert (await client.call(Method.RUN_START, {"prompt": "x", "working_dir": str(workdir), "pilot": False}))["run_id"]
    await collect_events(client)
    started = await client.call(
        Method.RUN_START, {"prompt": "send it", "working_dir": str(workdir), "pilot": True, "permission_mode": "allow_all"}
    )
    seen = []
    async with asyncio.timeout(TIMEOUT):
        async for event in client.events():
            seen.append(event)
            if event.type == "permission_requested":
                assert event.tool_name == "computer" and "Send" in event.reason
                await client.call(Method.PERMISSION_RESPOND, {"request_id": event.request_id, "granted": True, "scope": "session"})
    assert seen[-1].type == "run_completed" and seen[-1].result.output_text == "Sent."
    assert [json.loads(line)["do"] for line in log.read_text().splitlines()].count("click") == 1
    loaded = await client.call(Method.SESSION_LOAD, {"session_id": started["session_id"]})
    assert [m["role"] for m in loaded["messages"]] == ["user", "assistant"]


async def test_pilot_prepare_says_which_permission_is_missing(
    harness: Harness, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    _pilot_hands(monkeypatch, tmp_path, accessibility=False)
    client = await harness.connect(await harness.serve())
    answer = await client.call(Method.PILOT_PREPARE, {})
    assert answer["ready"] is False and "Accessibility" in answer["problem"]


async def test_no_pilot_without_the_helper(connected: ServiceClient, workdir: Path, monkeypatch: pytest.MonkeyPatch):
    monkeypatch.setenv("OPENAGENT_HANDS", "/nowhere")
    with pytest.raises(RpcError):
        await connected.call(Method.RUN_START, {"prompt": "go", "working_dir": str(workdir), "pilot": True})
