"""A Mac for the iPhone app's tests: remote control on this machine only, with a
scripted model, a harmless ``bash``, and nothing of the real ``~/.openagent``.

    uv run python -m tests.phone_server [real|job]     # prints a pairing link

With ``real`` the agent's own tools and models are used, in a scratch folder. With
``job`` the script has more commands, one of which is asked about in any case.
"""

from __future__ import annotations

import asyncio
import shutil
import sys
import tempfile
from pathlib import Path

from openagent.core.config import ConfigManager
from openagent.core.tool import tool
from openagent.service.server import AgentService, ServiceSettings
from tests.service.test_remote import Keys
from tests.support.streaming_provider import ScriptedStreamProvider, text_turn, tool_turn


@tool
def bash(command: str) -> str:
    """Pretends."""
    return f"ran {command}"


async def main() -> None:
    home = Path(tempfile.mkdtemp(prefix="oa"))
    project = home / "demo-project"
    project.mkdir()
    (project / "hello.py").write_text('def greet(name):\n    return "Hello " + nme\n')
    more = {}
    mode = sys.argv[1:2]
    real = ConfigManager.CONFIG_FILE
    ConfigManager.CONFIG_FILE = home / "config.json"
    if sys.argv[1:] == ["real"]:
        shutil.copy(real, ConfigManager.CONFIG_FILE)
    else:
        script = [tool_turn("bash", {"command": "make test"}), text_turn("All green.")]
        if mode == ["job"]:
            commands = ("make", "make test", "rm -rf build", "make again")
            script = [tool_turn("bash", {"command": c}) for c in commands] + [text_turn("All green.")]
        more = {"tools": [bash], "provider_factory": lambda ref: ScriptedStreamProvider(script), "discover_on_start": False}
    settings = ServiceSettings(
        socket_path=home / "a.sock", remote=True, remote_address="127.0.0.1", remote_port=0,
        remote_store=Keys(), permission_timeout=600, **more,
    )
    service = AgentService(settings)
    await service.start()
    await service.remote.configure({"enabled": True, "folders": [str(project)]})
    print(service.remote.pair()["link"], flush=True)
    await service.serve_forever()


if __name__ == "__main__":
    asyncio.run(main())
