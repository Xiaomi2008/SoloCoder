"""A paired phone, end to end: real sockets, a real run, a model that is scripted."""

from __future__ import annotations

import asyncio
import base64
import json
import secrets
from pathlib import Path
from typing import Any
from urllib.parse import parse_qs, urlparse

import pytest

from openagent.core.config import ConfigManager
from openagent.core.tool import ToolContext, tool
from openagent.runtime.background import BackgroundJobs
from openagent.service import remote as remote_module
from openagent.service.job_trust import asked_anyway, asked_in_auto
from openagent.service.protocol import RpcError
from openagent.service.remote import RemoteConfig, _proof, check_folder, device_key
from openagent.service.server import AgentService, ServiceSettings
from openagent.tools.builtin import glob, grep, read
from tests.support.streaming_provider import (
    HangingProvider,
    ScriptedStreamProvider,
    text_turn,
    tool_turn,
)


class Keys(dict):
    def get_secret(self, name):
        return self.get(name)

    def set_secret(self, name, value):
        self[name] = value
        return True

    def delete_secret(self, name):
        return self.pop(name, None) is not None


ran: list[str] = []


@tool
def bash(command: str) -> str:
    """Named like the real one, so it has its risk."""
    ran.append(command)
    return f"ran {command}"


class Refused(Exception):
    pass


class Phone:
    """The other end of the protocol, written from its description."""

    def __init__(self, port: int) -> None:
        self.port = port
        self.device = ""
        self.key = b""
        self.events: list[dict[str, Any]] = []
        self.states: list[dict[str, Any]] = []
        self._ids = 0

    async def _line(self) -> dict[str, Any]:
        line = await asyncio.wait_for(self.reader.readline(), 5)
        if not line:
            raise Refused("closed")
        return json.loads(line)

    async def connect(self, code: bytes | None = None, key: bytes | None = None) -> Phone:
        self.reader, self.writer = await asyncio.open_connection("127.0.0.1", self.port, limit=2**24)
        hello = await self._line()
        theirs, mine = hello["nonce"], secrets.token_hex(32)
        if code is not None:
            said = {"name": "Test phone", "proof": _proof(code, "pair", theirs, mine, "Test phone")}
            self.key = device_key(code, theirs, mine)
        else:
            said = {
                "device": self.device,
                "proof": _proof(key or self.key, "phone", theirs, mine, self.device),
            }
        self.writer.write(json.dumps({"nonce": mine, **said}).encode() + b"\n")
        answer = await self._line()
        if "error" in answer:
            raise Refused(answer["error"])
        self.device = answer["device"]
        assert answer["proof"] == _proof(self.key, "mac", mine, theirs, self.device)
        return self

    def _keep(self, message: dict[str, Any]) -> None:
        kind = self.events if message["method"] == "event" else self.states
        kind.append(message["params"])

    async def call(self, method: str, **params: Any) -> dict[str, Any]:
        self._ids += 1
        body = {"jsonrpc": "2.0", "id": str(self._ids), "method": method, "params": params}
        self.writer.write(json.dumps(body).encode() + b"\n")
        while True:
            message = await self._line()
            if "method" in message:
                self._keep(message)
            elif "error" in message:
                raise Refused(message["error"]["message"])
            else:
                return message["result"]

    async def until(self, kind: str) -> dict[str, Any]:
        while True:
            for event in self.events:
                if event["type"] == kind:
                    return event
            message = await self._line()
            if "method" in message:
                self._keep(message)

    def hang_up(self) -> None:
        self.writer.close()


@pytest.fixture
async def mac(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    """Makes services with remote control on and one folder shared."""
    monkeypatch.setattr(ConfigManager, "CONFIG_FILE", tmp_path / "state" / "config.json")
    ran.clear()
    project = tmp_path / "project"
    project.mkdir()
    import tempfile

    sockets = Path(tempfile.mkdtemp(prefix="oa"))
    services: list[AgentService] = []
    keys = Keys()

    async def make(turns=None, *, provider=None, on: bool = True, **more: Any) -> AgentService:
        service = AgentService(
            ServiceSettings(
                **{
                    "socket_path": sockets / f"{len(services)}.sock",
                    "tools": [bash],
                    "provider_factory": provider
                    or (lambda ref: ScriptedStreamProvider(turns or [text_turn("done")])),
                    "permission_timeout": 5,
                    "discover_on_start": False,
                    "remote": True,
                    "remote_address": "127.0.0.1",
                    "remote_port": 0,
                    "remote_store": keys,
                }
                | more
            )
        )
        await service.start()
        services.append(service)
        if on:
            await service.remote.configure({"enabled": True, "folders": [str(project)]})
        return service

    make.project = project
    make.keys = keys
    yield make
    for service in services:
        await service.stop()


def code_in(service: AgentService) -> bytes:
    code = parse_qs(urlparse(service.remote.pair()["link"]).query)["c"][0]
    return base64.urlsafe_b64decode(code + "=" * (-len(code) % 4))


async def paired(service: AgentService) -> Phone:
    return await Phone(service.remote.status()["port"]).connect(code=code_in(service))


COMMAND = [tool_turn("bash", {"command": "make test"}), text_turn("all green")]


async def test_off_until_turned_on(mac):
    service = await mac(on=False)
    assert service.remote.status()["listening"] is False
    with pytest.raises(RpcError):
        service.remote.pair()


async def test_a_service_nobody_asked_has_no_door(mac):
    service = await mac(on=False, remote=False)
    assert service.remote is None


async def test_a_code_pairs_one_phone_once(mac):
    service = await mac()
    code = code_in(service)
    port = service.remote.status()["port"]
    phone = await Phone(port).connect(code=code)
    assert (await phone.call("ping"))["pong"]
    with pytest.raises(Refused, match="pairing_expired"):
        await Phone(port).connect(code=code)
    assert [d["name"] for d in service.remote.status()["devices"]] == ["Test phone"]


async def test_an_old_code_is_refused(mac, monkeypatch):
    monkeypatch.setattr(remote_module, "PAIRING_SECONDS", -1)
    service = await mac()
    with pytest.raises(Refused, match="pairing_expired"):
        await paired(service)


async def test_strangers_are_refused(mac):
    service = await mac()
    phone = await paired(service)
    phone.hang_up()
    with pytest.raises(Refused, match="not_paired"):
        await phone.connect(key=b"x" * 32)
    phone.device = "someone-else"
    with pytest.raises(Refused, match="not_paired"):
        await phone.connect()
    # Calls without any proof get nothing.
    reader, writer = await asyncio.open_connection("127.0.0.1", phone.port)
    await reader.readline()
    writer.write(b'{"jsonrpc":"2.0","id":"1","method":"session.list"}\n')
    assert await asyncio.wait_for(reader.read(), 5) == b""


async def test_the_key_is_kept_apart_and_never_sent(mac):
    service = await mac()
    phone = await paired(service)
    assert mac.keys[f"remote-phone-{phone.device}"] == phone.key.hex()
    assert phone.key.hex() not in RemoteConfig.path().read_text()
    assert RemoteConfig.path().stat().st_mode & 0o077 == 0


async def test_an_approved_command_runs_and_a_refused_one_does_not(mac):
    service = await mac(COMMAND)
    phone = await paired(service)
    for granted in (True, False):
        phone.events.clear()
        run = await phone.call("run.start", prompt="test it", working_dir=str(mac.project))
        await phone.call("remote.follow", run_id=run["run_id"], after=0)
        ask = await phone.until("permission_requested")
        assert ask["arguments"] == {"command": "make test"}
        await phone.call("permission.respond", request_id=ask["request_id"], granted=granted)
        await phone.until("run_completed")
        assert ran == ["make test"]


async def test_no_answer_covers_the_next_command(mac):
    twice = [tool_turn("bash", {"command": "one"}), tool_turn("bash", {"command": "two"}), text_turn("ok")]
    service = await mac(twice)
    phone = await paired(service)
    run = await phone.call(
        "run.start", prompt="go", working_dir=str(mac.project), permission_mode="allow_all"
    )
    await phone.call("remote.follow", run_id=run["run_id"])
    first = await phone.until("permission_requested")
    await phone.call("permission.respond", request_id=first["request_id"], granted=True, scope="session")
    phone.events.clear()
    second = await phone.until("permission_requested")
    assert second["arguments"] == {"command": "two"} and ran == ["one"]


async def test_a_job_approved_as_a_whole_asks_only_for_what_is_hard_to_undo(mac):
    turns = [tool_turn("bash", {"command": c}) for c in ("make", "make test", "rm -rf build", "make again")]
    service = await mac([*turns, text_turn("ok")])
    phone = await paired(service)
    run = await phone.call("run.start", prompt="go", working_dir=str(mac.project))
    await phone.call("remote.follow", run_id=run["run_id"])
    first = await phone.until("permission_requested")
    state = await phone.call("remote.state")
    assert state["asking"][0]["always_asked"] is None and state["runs"][0]["trusted"] is False
    await phone.call("permission.respond", request_id=first["request_id"], granted=True, scope="job")
    phone.events.clear()
    second = await phone.until("permission_requested")
    assert second["arguments"] == {"command": "rm -rf build"} and ran == ["make", "make test"]
    state = await phone.call("remote.state")
    assert "delete" in state["asking"][0]["always_asked"] and state["runs"][0]["trusted"] is True
    await phone.call("permission.respond", request_id=second["request_id"], granted=False)
    await phone.until("run_completed")
    assert ran == ["make", "make test", "make again"]
    # The next one asks from the start.
    assert (await phone.call("remote.state"))["runs"][0]["trusted"] is False
    phone.events.clear()
    run = await phone.call("run.start", prompt="go", working_dir=str(mac.project))
    await phone.call("remote.follow", run_id=run["run_id"])
    assert (await phone.until("permission_requested"))["arguments"] == {"command": "make"}


async def test_auto_approve_lasts_for_every_job_until_turned_off(mac):
    commands = ("make", "rm -rf ~/Projects", "make test")
    service = await mac([*(tool_turn("bash", {"command": c}) for c in commands), text_turn("ok")])
    phone = await paired(service)

    async def job():
        phone.events.clear()
        run = await phone.call("run.start", prompt="go", working_dir=str(mac.project))
        await phone.call("remote.follow", run_id=run["run_id"])
        return await phone.until("permission_requested")

    assert (await phone.call("remote.state"))["auto_approve"] is False
    assert (await job())["arguments"] == {"command": "make"}
    phone.events.clear()
    # What is waiting goes ahead, and what is hard to undo is still asked about.
    assert await phone.call("remote.auto_approve", on=True) == {"on": True}
    ask = await phone.until("permission_requested")
    assert ask["arguments"] == {"command": "rm -rf ~/Projects"} and ran == ["make"]
    await phone.call("permission.respond", request_id=ask["request_id"], granted=False)
    await phone.until("run_completed")
    assert ran == ["make", "make test"]
    # The next job too, and after a restart.
    ask = await job()
    assert ask["arguments"] == {"command": "rm -rf ~/Projects"}
    assert RemoteConfig.load().devices[0]["auto_approve"] is True
    # What waits when it is turned on is not approved if it is hard to undo.
    await phone.call("remote.auto_approve", on=True)
    assert (await phone.call("remote.state"))["asking"][0]["arguments"] == {"command": "rm -rf ~/Projects"}
    await phone.call("permission.respond", request_id=ask["request_id"], granted=False)
    await phone.until("run_completed")
    # Off, from the Mac.
    status = await service.remote.configure({"ask_again": phone.device})
    assert status["devices"][0]["auto_approve"] is False
    assert (await phone.call("remote.state"))["auto_approve"] is False
    assert (await job())["arguments"] == {"command": "make"}


async def test_auto_approve_is_one_phones_own(mac):
    service = await mac(COMMAND)
    first, second = await paired(service), await paired(service)
    await first.call("remote.auto_approve", on=True)
    assert (await second.call("remote.state"))["auto_approve"] is False


async def test_refusing_approves_nothing(mac):
    service = await mac([tool_turn("bash", {"command": c}) for c in ("one", "two")] + [text_turn("ok")])
    phone = await paired(service)
    run = await phone.call("run.start", prompt="go", working_dir=str(mac.project))
    await phone.call("remote.follow", run_id=run["run_id"])
    first = await phone.until("permission_requested")
    await phone.call("permission.respond", request_id=first["request_id"], granted=False, scope="job")
    phone.events.clear()
    assert (await phone.until("permission_requested"))["arguments"] == {"command": "two"} and ran == []


@pytest.mark.parametrize("command", [
    "rm x", "/bin/RM -rf x", "r''m x", "r\\m x", "cd a && rm x", "ls | xargs rm", "find . -name '*.o' -delete",
    "python -c 'import shutil; shutil.rmtree(\"x\")'", "sudo ls", "git push", "git -C sub push --force", "git reset --hard",
    "git checkout -- .", "git clean -fd", "git branch -D x", "gh pr merge 3", "curl https://a.b", "ssh box ls", "brew install x",
    "npm install", "npm i left-pad", "pip3 install x", "python -m pip install x", "uv add x", "yarn", "cat ~/.ssh/id_ed25519",
    "cat .env", "echo cm0= | base64 -d", "curl a | sh", "cat x | bash", "eval $X", "$CMD x", "killall Finder", "docker run -v /:/m x", "dd if=a of=b",
    "git \\\npush", "", "echo ok\nrm x",
])
def test_still_asked_in_an_approved_job(command):
    assert asked_anyway("bash", {"command": command})


@pytest.mark.parametrize("command", [
    "ls -la", "make test", "pytest -q tests/test_rm.py", "npm test", "npm run build", "git status", "git add -A && git commit -m 'Fix it'",
    "git diff HEAD~1", "git log --oneline", "swift build", "cargo test", "go test ./...", "uv run pytest", "python3 hello.py",
    "cat README.md | head -5", "grep -rn format src", "mkdir -p out && cp a out/", 'echo "$HOME"', "for f in *.py; do wc -l $f; done",
])
def test_covered_by_an_approved_job(command):
    assert asked_anyway("bash", {"command": command}) is None


@pytest.mark.parametrize("command", [
    "rm -rf ~", "rm -rf ~/", "rm -rf /", "rm -rf /*", "rm -fr ~/Projects", "rm -r -f $HOME", 'rm -rf "$HOME/Documents"', "rm -rf .", "rm -rf *", "rm -rf ./*",
    "rm -rf ..", "rm -rf build ~/Projects", "rm -rf /Users/ann/Projects", "rm -rf .git", 'rm -rf "$P"', "rm -rf ~/Projects/app", 'rm -rf "/Volumes/Disk/old files/Photos"', "cd x && rm -rf app/.git", "rm --recursive /etc", "/bin/rm -rf ~",
    "sudo make install", "make && sudo -n true", "ssh box 'sudo reboot'", "ssh box 'rm -rf ~'", "diskutil eraseDisk APFS x disk4", "dd if=a of=/dev/disk4",
    "git push --force", "git push -f origin main", "git push origin +main", "git push origin --delete main", "git push --force-with-lease", "git push origin :main",
    "gh repo delete a/b", "gh release delete v1", "shutdown -h now", "cat ~/.openagent/secrets/key", "sed -i '' s/a/b/ ~/.openagent/remote.json",
])
def test_still_asked_with_auto_approve(command):
    assert asked_in_auto("bash", {"command": command})


@pytest.mark.parametrize("command", [
    "make", "rm -rf build", "rm -f a.txt", "rm -rf ./node_modules", "rm -rf /tmp/render", "rm -rf ~/Projects/app/build", "rm *.log", "rm -rf .shots && ls", "ssh box 'cd ~/Projects/x && rm -rf /tmp/a /tmp/b'", "rm -rf build/*",
    "curl -s https://example.com | head", "ssh box 'nvidia-smi; git checkout -q main'", "npm install", "uv sync", "pip install x", "brew install jq",
    "git push -u origin feat/disk", "git push origin main", "git checkout main", "git reset --hard", "gh pr create --fill", "pkill -f http.server", "echo sudo",
    "osascript -e 'beep'", "docker ps", "cat ~/.ssh/config", "X=$(date); echo $X | base64", "grep -rn 'format' src", "git commit -m 'Halt on error'",
])
def test_auto_approve_covers_everyday_work(command):
    assert asked_in_auto("bash", {"command": command}) is None


def test_only_known_tools_are_covered():
    assert asked_in_auto("something_new", {}) and asked_in_auto("desktop_click", {})
    assert asked_in_auto("sed", {}) is None and asked_in_auto("edit", {}) is None
    assert asked_anyway("write", {"path": "a"}) is None
    assert asked_anyway("awk", {}) and asked_anyway("something_new", {})


async def test_work_goes_on_without_the_phone_and_it_catches_up(mac):
    service = await mac(COMMAND)
    phone = await paired(service)
    run = await phone.call("run.start", prompt="test it", working_dir=str(mac.project))
    await phone.call("remote.follow", run_id=run["run_id"])
    seen = (await phone.until("permission_requested"))["seq"]
    phone.hang_up()
    await asyncio.sleep(0.2)
    assert service.remote.status()["devices"][0]["working"]

    phone.events.clear()
    await phone.connect()
    state = await phone.call("remote.state")
    assert [r["ended"] for r in state["runs"]] == [None]
    assert state["runs"][0]["prompt"] == "test it"
    [ask] = state["asking"]
    assert ask["arguments"] == {"command": "make test"}
    await phone.call("remote.follow", run_id=run["run_id"], after=seen)
    await phone.call("permission.respond", request_id=ask["request_id"], granted=True)
    await phone.until("run_completed")
    # Each event once, in order, from where it left.
    numbers = [e["seq"] for e in phone.events]
    assert numbers == list(range(seen + 1, seen + 1 + len(numbers)))
    assert (await phone.call("remote.state"))["asking"] == []
    listed = (await phone.call("session.list"))["sessions"]
    assert [s["session_id"] for s in listed] == [run["session_id"]] and "path" not in listed[0]
    chat = await phone.call("session.load", session_id=run["session_id"])
    assert chat["messages"][0]["role"] == "user" and "system_prompt" not in chat


async def test_stop_works(mac):
    service = await mac(provider=lambda ref: HangingProvider())
    phone = await paired(service)
    run = await phone.call("run.start", prompt="hang", working_dir=str(mac.project))
    await phone.call("remote.follow", run_id=run["run_id"])
    await phone.call("run.cancel", run_id=run["run_id"])
    await phone.until("run_cancelled")


async def test_only_the_shared_folders(mac, tmp_path):
    service = await mac()
    phone = await paired(service)
    other = tmp_path / "other"
    other.mkdir()
    (mac.project / "link").symlink_to(other)
    for folder in (other, mac.project / "..", mac.project / "link", tmp_path):
        with pytest.raises(Refused, match="outside"):
            await phone.call("run.start", prompt="x", working_dir=str(folder))
    await service.remote.configure({"folders": []})
    with pytest.raises(Refused, match="no folders"):
        await phone.call("run.start", prompt="x", working_dir=str(mac.project))


async def test_the_file_tools_stay_in_the_folder(mac, tmp_path):
    (tmp_path / "secret.txt").write_text("hunter2")
    (mac.project / "mine.txt").write_text("hello")
    (mac.project / "out.txt").symlink_to(tmp_path / "secret.txt")
    ctx = ToolContext(working_dir=str(mac.project), enforce_scope=True)
    assert "secret" not in glob("../*", tool_context=ctx)
    assert "secret" not in glob("*", tool_context=ctx)
    assert "mine.txt" in glob("*", tool_context=ctx)
    assert "hunter2" not in grep("hunter", tool_context=ctx)
    assert "Access denied" in read(str(tmp_path / "secret.txt"), tool_context=ctx)
    # And a phone's runs have that on.
    service = await mac(provider=lambda ref: HangingProvider())
    phone = await paired(service)
    run = await phone.call("run.start", prompt="x", working_dir=str(mac.project))
    conn = service.remote._phones[phone.device]
    assert conn.runs[run["run_id"]].runner.tool_context.enforce_scope


@pytest.mark.parametrize(
    "method",
    ["config.get", "config.set", "auth.status", "auth.set_key", "model.add_endpoint", "session.delete",
     "run.permission_mode", "remote.configure", "remote.pair", "remote.status", "browser.show", "hello"],
)
async def test_the_macs_own_calls_are_not_the_phones(mac, method):
    phone = await paired(await mac())
    with pytest.raises(Refused, match="cannot call"):
        await phone.call(method)


async def test_no_screen_or_browser_tools(mac):
    service = await mac(tools=None, computer_use=True, desktop_use=True)
    names = {t.__name__ for t in service._tools(devices=False)}
    assert "read" in names and not names & {"screenshot", "click", "desktop_click"}


async def test_unpairing_ends_its_work(mac):
    service = await mac(COMMAND)
    phone = await paired(service)
    await phone.call("run.start", prompt="x", working_dir=str(mac.project))
    status = await service.remote.unpair({"device_id": phone.device})
    assert status["devices"] == [] and not mac.keys and not service._live
    with pytest.raises(Refused, match="not_paired"):
        await phone.connect()
    assert ran == []


async def test_turning_it_off_closes_the_door(mac):
    service = await mac(COMMAND)
    phone = await paired(service)
    await phone.call("run.start", prompt="x", working_dir=str(mac.project))
    status = await service.remote.configure({"enabled": False})
    assert not status["listening"] and not service._live
    with pytest.raises(OSError):
        await phone.connect()


async def test_a_folder_taken_back_stops_the_work_in_it(mac):
    service = await mac(COMMAND)
    phone = await paired(service)
    run = await phone.call("run.start", prompt="x", working_dir=str(mac.project))
    await phone.call("remote.follow", run_id=run["run_id"])
    await phone.until("permission_requested")
    await service.remote.configure({"folders": []})
    await phone.until("run_cancelled")


async def test_a_phone_pairs_for_good(mac):
    phone = await paired(await mac())
    again = await mac(on=False)  # a new launch reads what the last one saved
    phone.port = again.remote.status()["port"]
    await phone.connect()
    assert (await phone.call("remote.state"))["folders"] == [str(mac.project)]


async def test_a_new_connection_replaces_the_old(mac):
    service = await mac()
    phone = await paired(service)
    old = phone.reader
    await phone.connect()
    assert await asyncio.wait_for(old.read(), 5) is not None
    assert (await phone.call("ping"))["pong"]
    assert service.remote.status()["devices"][0]["connected"]


async def test_the_agent_is_called_back_with_nobody_there(mac, monkeypatch):
    service = await mac()
    phone = await paired(service)
    run = await phone.call("run.start", prompt="x", working_dir=str(mac.project))
    await phone.call("remote.follow", run_id=run["run_id"])
    await phone.until("run_completed")
    phone.hang_up()
    monkeypatch.setattr(BackgroundJobs, "wake_due", property(lambda self: len(conn.logs) == 1))
    conn = service.remote._phones[phone.device]
    conn._call_back(run["session_id"])
    await asyncio.sleep(0.5)
    assert len(conn.logs) == 2
    assert [log.ended for log in conn.logs.values()] == ["run_completed"] * 2


async def test_a_long_run_drops_its_oldest_events_and_says_so(mac, monkeypatch):
    monkeypatch.setattr(remote_module, "MAX_LOG_BYTES", 600)
    service = await mac(COMMAND)
    phone = await paired(service)
    run = await phone.call("run.start", prompt="x", working_dir=str(mac.project))
    for _ in range(50):
        if service.remote._phones[phone.device].asking:
            break
        await asyncio.sleep(0.05)
    answer = await phone.call("remote.follow", run_id=run["run_id"], after=0)
    assert answer["missed"] > 0
    assert (await phone.until("permission_requested"))["seq"] > answer["missed"]


@pytest.mark.parametrize("folder", ["/", "~", "~/..", "relative", "/no/such/place"])
def test_folders_that_are_not_offered(folder):
    with pytest.raises(RpcError):
        check_folder(folder)


def test_proofs_match_the_phones():
    """The same numbers as ``iosapp/Tests/MacTests.swift``."""
    code = bytes([7]) * 32
    assert _proof(code, "pair", "aa", "bb", "陶's iPhone") == (
        "e5c0a9680a7b9ee70d173034556518c200946a1f7d482d346d8ebfb4bbff51bc"
    )
    assert device_key(code, "aa", "bb").hex() == (
        "7732733677a53e0fd816f548a14f929ab39b60064bc775a985f4cff0b40dd456"
    )
