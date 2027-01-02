"""The pilot loop: look, have the model write commands, run each as its line ends, look again.

It is a run of the agent service like ``AgentRunner``: the same events, so a client draws
and speaks it as it does any other, and the same ``cancel`` and ``steer``. What the person
says during it does not wait for a turn to end: the model is stopped mid-line and asked
again with the new words.
"""

from __future__ import annotations

import asyncio
import logging
import os
import re
import time
from collections.abc import AsyncIterator, Awaitable, Callable, Sequence
from dataclasses import replace
from typing import Any

from openagent.core.session import Session
from openagent.core.types import ImageBlock, Message, TextBlock, VideoBlock
from openagent.prompts import load_prompt
from openagent.provider.base import BaseProvider
from openagent.provider.openai import OpenAIProvider
from openagent.providers import ProviderError, ProviderTextDelta
from openagent.runtime.events import (
    AgentResult,
    MessageCompleted,
    MessageDelta,
    MessageStarted,
    PermissionRequested,
    PermissionResolved,
    RunCancelled,
    RunCompleted,
    RunFailed,
    RunStarted,
    RuntimeEvent,
    SteeringDelivered,
    ToolCallCompleted,
    ToolCallFailed,
    ToolCallStarted,
)
from openagent.runtime.permissions import PermissionDecision, PermissionRequest

from . import games, safety
from .commands import BadCommand, Command, instant, parse
from .hands import Hands, HandsError, Look

logger = logging.getLogger("openagent.pilot")

#: The one tool name of this mode. Clients ask about it in every approval mode.
TOOL = "computer"
MAX_LOOKS = 40
#: Lines of one answer that are run; later ones were planned too far ahead.
MAX_LINES = 8
#: How long a step may go on changing the screen before the next look.
SETTLE = {"open": 2.5, "press": 1.2, "click": 1.0, "drag": 0.8, "scroll": 0.5, "type": 0.5, "hold": 0.0, "go": 0.0}
#: From a look at a game to the command that comes of it, about.
THINKING = 0.6
#: Playing by itself: how long at the most, and the looks one goal may take.
PLAY_FOR = 20 * 60.0
GIVE_UP = 12
#: Less of the screen than this and a step did nothing worth seeing.
UNCHANGED = 0.0003
#: More of the screen than this and it is a new page, where the same button is a new step.
NEW_PAGE = 0.02
_MODEL_SILENCE = 90.0


class _Clip(VideoBlock):
    """A clip that is never a file of ours: what was on the screen is not kept."""

    def __init__(self, data: str) -> None:
        super().__init__(path="the last second", fps=4, max_frames=4)
        self.data = data

    def data_url(self) -> str:
        return f"data:{self.mime_type};base64,{self.data}"


class PilotRunner:
    def __init__(
        self,
        provider: BaseProvider,
        *,
        hands: Hands,
        session: Session,
        ask_person: Callable[[PermissionRequest], Awaitable[PermissionDecision]],
        device_lock: asyncio.Lock | None = None,
        session_id: str | None = None,
        next_id: Callable[[str], str],
    ) -> None:
        self.provider = provider
        self.hands = hands
        self.session = session
        self.ask_person = ask_person
        self.vision = True
        self.device_lock = device_lock
        self.session_id = session_id
        self._next_id = next_id
        self._holds_device = False
        self._cancel_reason: str | None = None
        self._person: str | None = None
        self._steering: list[tuple[str, str]] = []
        self._news = asyncio.Event()
        self._steerable = True
        self._host = int(pid) if (pid := os.environ.get("OPENAGENT_HOST_PID", "")).isdigit() else None
        self._said: list[str] = []
        self._chinese = False
        #: Whether the checkbox under the last click was on, if it was one.
        self._state: bool | None = None
        #: The words there.
        self._under = ""
        #: Games are shown with their last second, until a server refuses one.
        self._film = isinstance(provider, OpenAIProvider)
        #: Until when the character walks, and with which keys.
        self._walk: tuple[float, frozenset[str]] = (0.0, frozenset())
        #: The person refused a step.
        self._no = False

    # ------------------------------------------------- the service's side of it

    def cancel(self, reason: str = "Run cancelled") -> None:
        self._cancel_reason = reason
        self._news.set()

    def steer(self, text: str, images: Sequence[str] | None = None) -> str | None:
        if not self._steerable or self._cancel_reason or not text.strip():
            return None
        steer_id = self._next_id("steer")
        self._steering.append((steer_id, text.strip()))
        self._news.set()
        return steer_id

    def release_device(self) -> None:
        if self._holds_device and self.device_lock is not None:
            self.device_lock.release()
        self._holds_device = False

    def _person_did(self, what: str) -> None:
        self._person = what
        self._news.set()

    # ------------------------------------------------------------------- the run

    async def stream(self, prompt: str | None, *, images: Any = None, run_id: str) -> AsyncIterator[RuntimeEvent]:
        self._chinese = bool(re.search(r"[\u4e00-\u9fff]", prompt or ""))
        earlier = self._earlier()
        self.session.add("user", prompt or "")
        yield RunStarted(run_id=run_id)
        try:
            if self.device_lock is not None:
                await self.device_lock.acquire()
                self._holds_device = True
            self.hands.on_person = self._person_did
            await self.hands.check_allowed()
            await self.hands.call("begin", hide=True)
            async for event in self._work(run_id, prompt or "", earlier):
                yield event
        except asyncio.CancelledError:
            self._remember("Stopped.")
            yield RunCancelled(run_id=run_id, reason=self._cancel_reason or "Run cancelled")
            return
        except HandsError as error:
            async for event in self._say(run_id, str(error)):
                yield event
        except _Stopped as why:
            self._remember(str(why))
            yield RunCancelled(run_id=run_id, reason=str(why))
            return
        except _ModelFailed as error:
            self._remember("The model failed.")
            yield RunFailed(run_id=run_id, error=str(error))
            return
        finally:
            self._steerable = False
            self.hands.on_person = None
            try:
                await asyncio.shield(self.hands.call("end"))
            except (HandsError, asyncio.CancelledError):
                pass
        text = " ".join(self._said) or "Done."
        self._remember(text)
        yield RunCompleted(run_id=run_id, final_message_id=self._next_id("msg"), result=AgentResult(run_id, "", text))

    async def _work(self, run_id: str, prompt: str, earlier: str) -> AsyncIterator[RuntimeEvent]:
        requests = [prompt]
        steps: list[str] = []
        front = (await self.hands.call("focus")).get("front") or {}
        if games.about(prompt):  # full screen, it is nowhere to be seen while another app is in front
            front = await self._game_for(prompt) or front
        game = games.playing(front)
        if game and self._film:
            await self.hands.call("film")  # so that there is a last second when one is wanted
        to_play = prompt if games.wants(prompt) or game and games.asks_to_play(prompt) is not None else ""
        if to_play and (found := await self._game_for(to_play)):
            async for event in self._play_alone(run_id, found, games.besides(to_play)):
                yield event
            return
        if game and (keys := game.hear(prompt)):
            async for event in self._play(run_id, game, str(front["bundle"]), keys, prompt):
                yield event
            self._check()
            if not self._steering:
                return
            # Said meanwhile, and more than keys: the model goes on from here.
            steps.append(f"played: {prompt}")
        elif not to_play and (command := instant(prompt)):
            look = await self.hands.look(side=320)
            worked = False
            self._no = False
            async for event in self._run(run_id, command, look, steps):
                worked = worked or isinstance(event, ToolCallCompleted)
                # Not an app after all: the model reads the request instead.
                if command.verb != "open" or worked or not isinstance(event, (ToolCallStarted, ToolCallFailed)):
                    yield event
            if worked:
                return
            steps.clear()

        settle, idle = 0.0, 0
        repeats: dict[str, int] = {}
        todo = ""
        playing = game is not None
        for _ in range(MAX_LOOKS):
            if to_play and steps and (found := await self._game_for(to_play)):
                async for event in self._play_alone(run_id, found, games.besides(to_play)):
                    yield event
                return
            look = await self.hands.look(settle=settle, film=self._film and playing)
            playing = games.playing(look.front) is not None
            self._check()
            for steer_id, text in self._take_steering():
                requests.append(text)
                todo = ""  # to be thought out again
                if games.wants(text):
                    to_play = text
                    steps.append("[they want a game played]")
                elif games.enough(text):
                    to_play = ""
                yield SteeringDelivered(run_id=run_id, steer_id=steer_id, text=text)
            # A letter typed is too little to see at this size.
            still = bool(steps) and settle > 0 and look.changed < UNCHANGED and steps[-1].split()[0] not in ("type", "press")
            idle = idle + 1 if still else 0
            if to_play and still:
                await self._quiet(2)  # a game takes its time to start
            if idle >= (12 if to_play else 4):
                async for event in self._say(run_id, self._words("I am stuck: what I do changes nothing on the screen. What should I try?", "我卡住了：我做的操作在屏幕上没有反应。你想让我怎么做？")):
                    yield event
                return
            if look.changed > NEW_PAGE:
                repeats.clear()
            clicked: set[str] = set()
            settle, acted, finished, spoke, lines, wrong, last = 0.0, False, False, False, 0, [], ""
            async for line in self._answer(look, lambda seen: self._question(requests, steps, earlier, seen, still, todo, bool(to_play))):
                try:
                    command = parse(line)
                except BadCommand as error:
                    wrong.append(str(error))
                    continue
                if command is None:
                    continue
                if command.verb == "todo":
                    todo = todo or command.text
                    continue
                if command.verb == "ignore" and not steps and len(requests) == 1:
                    return
                if command.verb == "done":
                    # Not yet seen, if this answer also did something: look first.
                    if not acted:
                        if command.text:
                            async for event in self._say(run_id, command.text):
                                yield event
                        finished = True
                    break
                if command.verb == "say":
                    async for event in self._say(run_id, command.text):
                        yield event
                    spoke = True
                    continue
                if command.verb == "wait":
                    settle, acted = max(settle, command.ms / 1000), True
                    await asyncio.sleep(command.ms / 1000)
                    continue
                if lines and command.points and command.verb != "scroll" and await self._moved_on(last):
                    break  # it points at a picture that is no longer true
                if command.verb == "click" and str(command) not in clicked:
                    # Clicks in one answer may be a count the person gave. The same one
                    # planned again and again is a model going round: a third Save, or order.
                    clicked.add(str(command))
                    repeats[str(command)] = repeats.get(str(command), 0) + 1
                    if repeats[str(command)] > 2:
                        async for event in self._say(run_id, self._words(
                            f"I keep coming back to {command.text or 'the same place'}, so I stopped. Please check it, and tell me what is left.",
                            f"我一直在重复点击{command.text or '同一个地方'}，所以先停下来了。请看一下，还差什么告诉我。",
                        )):
                            yield event
                        return
                lines += 1
                last = command.verb
                before = len(steps)
                async for event in self._run(run_id, command, look, steps):
                    yield event
                acted = True
                settle = max(settle, SETTLE.get(command.verb, 0.5))
                if self._news.is_set() or lines >= MAX_LINES:
                    break
                if command.verb == "go":
                    break  # everything has moved
                # What followed counted on this one.
                if steps[before:] and steps[-1].endswith("]"):
                    break
                if command.verb == "open":
                    break
            self._check()
            if self._steering:
                self._no = False
                continue
            if self._no:  # not to be talked round by a second try
                if any('click' in step for step in steps[-2:-1]):
                    await self._close_menu()
                async for event in self._say(run_id, self._words("All right, I left it.", "好的，我没有动它。")):
                    yield event
                return
            if finished or (spoke and not acted):
                return
            if not acted:
                idle += 1
                if idle >= 3:
                    raise _ModelFailed("The model wrote nothing that could be done.")
                steps.append(f"[your last answer was not understood: {'; '.join(wrong)[:300] or 'it was empty'}]")
        async for event in self._say(run_id, self._words("This is taking more steps than it should, so I stopped. Tell me how to go on.", "步骤太多了，我先停下来。请告诉我怎么继续。")):
            yield event

    async def _run(self, run_id: str, command: Command, look: Look, steps: list[str]) -> AsyncIterator[RuntimeEvent]:
        """One command, checked, shown, asked about when it has to be, and done."""
        call_id, message_id = self._next_id("call"), self._next_id("msg")
        points = [look.point(p) for p in command.points]
        arguments = {"command": str(command)}
        yield ToolCallStarted(run_id=run_id, message_id=message_id, tool_call_id=call_id, tool_name=TOOL, arguments=arguments)

        def failed(why: str) -> ToolCallFailed:
            steps.append(f"{command} [{why}]")
            return ToolCallFailed(run_id=run_id, message_id=message_id, tool_call_id=call_id, error=why, tool_name=TOOL)

        try:
            verdict = await self._judge(command, points, look)
            if verdict.kind == "never":
                yield failed(f"not allowed: {verdict.why}")
                return
            if points and command.verb not in ("scroll", "go"):
                await self.hands.call("show", x=points[0][0], y=points[0][1], label=command.text)
            if verdict.kind == "ask":
                granted = False
                async for event in self._ask_person(run_id, arguments, verdict.why):
                    if isinstance(event, PermissionResolved):
                        granted = event.granted
                    yield event
                if not granted:
                    self._no = True
                    yield failed("the person said no")
                    return
                if points and (await self._judge(command, points, look)).kind == "never":
                    yield failed("the screen has changed")
                    return
            self._check()
            if command.verb == "click" and command.want is None and self._state is not None:
                yield failed(f"not clicked: this checkbox is {'on' if self._state else 'off'} now; use tick or untick")
                return
            if command.verb == "click" and (there := self._other(command.text)):
                yield failed(f'not clicked: "{there[:80]}" is at that point. Look for the right one, scrolling if it is not in the picture')
                return
            already = command.want is not None and command.want == self._state
            if not already:
                await self._do(command, points, look)
        except HandsError as error:
            yield failed(str(error))
            return
        steps.append(f"{command} (it already was)" if already else str(command))
        yield ToolCallCompleted(
            run_id=run_id, message_id=message_id, tool_call_id=call_id, tool_name=TOOL, result="It already was" if already else "Done"
        )

    async def _judge(self, command: Command, points: list[tuple[float, float]], look: Look) -> safety.Verdict:
        if command.verb in ("click", "drag"):
            x, y = points[0]
            under = await self.hands.call("at", x=x, y=y)
            self._state = under["element"].get("on")
            self._under = str(under["element"].get("text") or under["element"].get("label") or "")
            return safety.check(command, element=under["element"], window=under["window"], front=look.front, host_pid=self._host)
        if command.verb in ("type", "press"):
            focus = await self.hands.call("focus")
            return safety.check(command, element=focus["element"], window={}, front=focus["front"], host_pid=self._host)
        return safety.GO

    async def _do(self, command: Command, points: list[tuple[float, float]], look: Look) -> None:
        at = {"x": points[0][0], "y": points[0][1]} if points else {}
        match command.verb:
            case "click":
                await self.hands.call("click", **at, button=command.button, count=command.count)
            case "drag":
                await self.hands.call("drag", **at, x2=points[1][0], y2=points[1][1])
            case "scroll":
                await self.hands.call("scroll", **at, dx=command.dx, dy=command.dy)
            case "type":
                await self.hands.call("type", text=command.text)
            case "press":
                await self.hands.call("press", keys=command.text)
            case "open":
                await self.hands.call("open", what=command.text)
            case "hold" | "go":
                front = (await self.hands.call("focus")).get("front") or {}
                game = games.playing(front)
                if game is None:
                    raise HandsError(f"{command.verb} is for games, and no game is in front")
                keys = games.toward(games.feet(game, command.points[0]), command.points[1]) if command.verb == "go" else game.steps(command.text, command.ms)
                if command.verb == "go" and not keys:
                    raise HandsError("both points are the same place: the character is there")
                if not keys:
                    raise HandsError(f"no control called {command.text}")
                wait = games.end(keys) / 1000
                if command.verb == "go":
                    ways, now = frozenset(key for key, _, _ in keys), time.monotonic()
                    if ways == self._walk[1] and look.at < self._walk[0]:
                        # It was already on its way there when the picture was taken.
                        wait = max(0.08, wait - (min(now, self._walk[0]) - look.at))
                        keys = [(key, at, int(wait * 1000)) for key, at, _ in keys]
                    self._walk = (now + wait, ways)
                if command.also:
                    ways = {"w", "a", "s", "d"}
                    keys += [(key, 200 + at, ms) for key, at, ms in game.steps(command.also) or [] if key not in ways]
                    wait = max(wait, games.end(keys) / 1000)
                await self._press(str(front["bundle"]), keys, instead=command.verb == "go")
                # The next look is taken on the way: by its answer this walk is over.
                if not await self._quiet(max(0.05, wait - THINKING) if command.verb == "go" else wait):
                    await self.hands.call("release")

    async def _play(self, run_id: str, game: games.Game, app: str, keys: list[games.Step], said: str) -> AsyncIterator[RuntimeEvent]:
        """Keys for as long as they were asked for. What is said meanwhile joins in ("jump"),
        or takes over ("go left"); what is not about keys is left for the model."""
        until = 0.0
        while True:
            call_id, message_id = self._next_id("call"), self._next_id("msg")
            yield ToolCallStarted(run_id=run_id, message_id=message_id, tool_call_id=call_id, tool_name=TOOL, arguments={"command": f"play {said}"})
            self._news.clear()
            self._check()
            try:
                await self._press(app, keys)
            except HandsError as error:
                yield ToolCallFailed(run_id=run_id, message_id=message_id, tool_call_id=call_id, error=str(error), tool_name=TOOL)
                raise
            yield ToolCallCompleted(run_id=run_id, message_id=message_id, tool_call_id=call_id, tool_name=TOOL, result="Done")
            until = max(until, time.monotonic() + games.end(keys) / 1000)
            if self._steering or not await self._quiet(until - time.monotonic()):
                self._check()
            if not self._steering:
                return
            heard = game.hear(self._steering[0][1])
            if heard is None:
                await self.hands.call("release")
                return
            keys = heard
            if any(ms >= 500 for _, _, ms in keys):  # somewhere else, not something on the way
                await self.hands.call("release")
                until = 0.0
            steer_id, said = self._steering.pop(0)
            yield SteeringDelivered(run_id=run_id, steer_id=steer_id, text=said)

    async def _game_for(self, said: str) -> dict[str, Any] | None:
        """The game that is meant, brought to the front if it runs behind something else."""
        front = (await self.hands.call("focus")).get("front") or {}
        if games.playing(front) and games.choose(said, [front]):
            return front
        game = games.choose(said, [g for g in (await self.hands.call("games")).get("games") or [] if games.playing(g)])
        if game is None:
            return None
        await self.hands.call("activate", pid=game["pid"])
        await asyncio.sleep(0.8)  # a full-screen game slides in; until then the picture is of what was there
        return game

    async def _play_alone(self, run_id: str, front: dict[str, Any], hint: str) -> AsyncIterator[RuntimeEvent]:
        """Plays by itself until told to stop: picks something, goes for it, and remembers what did not work.

        One tool call for a goal and not for a step: there are forty steps a minute."""
        app = str(front["bundle"])
        try:
            kept = await asyncio.to_thread(games.keep_save, front)
        except OSError:
            logger.exception("the save could not be copied")
            kept = None
        if kept is None:
            async for event in self._say(run_id, self._words("I could not make a copy of the saved game first, so I am not playing.", "我没能先备份存档，所以没有开始玩。")):
                yield event
            return
        async for event in self._say(run_id, self._words("I am playing. Say stop when you want me to stop.", "我开始玩了。想让我停就说停。")):
            yield event
        goal, spent, steps, tried, notes, silent = "", 0, [], [], [], 0
        ends = time.monotonic() + PLAY_FOR
        while time.monotonic() < ends:
            look = await self.hands.look(film=self._film)
            self._check()
            for steer_id, text in self._take_steering():
                yield SteeringDelivered(run_id=run_id, steer_id=steer_id, text=text)
                if games.enough(text):
                    return
                game = games.playing(look.front)
                if game and (keys := game.hear(text)):
                    self._news.clear()
                    await self._press(app, keys, instead=True)
                    await self._quiet(games.end(keys) / 1000)
                    steps.append(f"the person had you: {text}")
                elif not text.strip().lower().startswith(("play", "keep playing", "继续玩")):
                    hint, goal, spent = text, "", 0
            game = games.playing(look.front)
            if game is None or str(look.front.get("bundle")) != app:
                async for event in self._say(run_id, self._words("The game is no longer in front, so I stopped playing.", "游戏不在最前面了，所以我停下来了。")):
                    yield event
                return
            if spent >= GIVE_UP:
                tried.append(f"{goal} (did not get there)")
                goal, spent = "", 0
            acts = 0
            async for line in self._answer(look, lambda seen: self._alone(game, seen, hint, goal, spent, steps, tried, notes), "play"):
                try:
                    command = parse(line)
                except BadCommand as error:
                    steps.append(f"[{error}]")
                    continue
                if command is None:
                    continue
                if command.verb == "goal":
                    if command.text and command.text != goal:
                        if goal:
                            tried.append(goal)
                        goal, spent = command.text, 0
                        call_id, message_id = self._next_id("call"), self._next_id("msg")
                        yield ToolCallStarted(run_id=run_id, message_id=message_id, tool_call_id=call_id, tool_name=TOOL, arguments={"command": f"play: {goal}"})
                        yield ToolCallCompleted(run_id=run_id, message_id=message_id, tool_call_id=call_id, tool_name=TOOL, result="Done")
                elif command.verb == "note":
                    if command.text and command.text not in notes:
                        notes.append(command.text[:80])
                elif command.verb in ("go", "hold"):
                    try:
                        await self._do(command, [], look)
                        steps.append(str(command))
                    except HandsError as error:
                        steps.append(f"{command} [{error}]")
                    acts += 1
                    if acts >= 2 or command.verb == "go" or self._news.is_set():
                        break
            spent += 1
            silent = 0 if acts else silent + 1
            if silent and not self._news.is_set():
                if silent >= 12:
                    raise _ModelFailed("The model wrote nothing that could be done.")
                steps.append("[you did nothing: every answer needs a go or a hold line]")
                if silent % 2 == 0:
                    # The same picture gets the same answer: give it another.
                    if goal:
                        tried.append(goal)
                    goal, spent = "", 0
                    try:
                        await self._do(Command("hold", text="camera left", ms=700), [], look)
                    except HandsError:
                        pass  # the next look says why
            del steps[:-8], tried[:-10], notes[:-8]
        async for event in self._say(run_id, self._words("I have played for a while, so I stopped. Say play the game to go on.", "我玩了一段时间，先停下来了。想继续就说继续玩。")):
            yield event

    @staticmethod
    def _alone(game: games.Game, look: Look, hint: str, goal: str, spent: int, steps: list[str], tried: list[str], notes: list[str]) -> Message:
        text = [f"The game is {game.name}. {game.tips}".strip(), f"Moves for hold: {', '.join(['camera left', 'camera right', 'a', 'b', *game.moves])}."]
        if hint:
            text.append(f"The person said: {hint}")
        if notes:
            text.append("Your notes: " + "; ".join(notes))
        if tried:
            text.append("Tried already, so take something else: " + "; ".join(tried))
        if steps:
            text.append("Your last steps: " + "; ".join(steps))
        text.append(f"Your goal: {goal} ({spent} steps so far; it is given up at {GIVE_UP})." if goal else "You have no goal: begin with a goal line, then act.")
        text.append("Your next command lines:")
        return PilotRunner._seen(look, text)

    async def _press(self, app: str, keys: list[games.Step], instead: bool = False) -> None:
        await self.hands.call("play", app=app, instead=instead, steps=[{"key": key, "at": at, "ms": ms} for key, at, ms in keys])

    async def _quiet(self, seconds: float) -> bool:
        """Waits; False as soon as the person says or does something."""
        try:
            await asyncio.wait_for(self._news.wait(), max(0.0, seconds))
        except asyncio.TimeoutError:
            return True
        return False

    async def _ask_person(self, run_id: str, arguments: dict[str, Any], why: str) -> AsyncIterator[RuntimeEvent]:
        request_id = self._next_id("req")
        # Their click on Approve is not them taking over.
        await self.hands.call("end")
        yield PermissionRequested(run_id=run_id, request_id=request_id, tool_name=TOOL, arguments=arguments, reason=why)
        decision = await self.ask_person(
            PermissionRequest(tool_name=TOOL, arguments=arguments, risk="gui", reason=why, run_id=run_id, request_id=request_id)
        )
        # Every one is asked about: a yes to one send is not a yes to the next.
        yield PermissionResolved(run_id=run_id, request_id=request_id, granted=decision.granted, scope="once", reason=decision.reason)
        await self.hands.call("begin", hide=True)
        await asyncio.sleep(0.25)  # the app behind takes the keyboard back

    async def _say(self, run_id: str, text: str) -> AsyncIterator[RuntimeEvent]:
        message_id = self._next_id("msg")
        self._said.append(text)
        yield MessageStarted(run_id=run_id, message_id=message_id)
        yield MessageDelta(run_id=run_id, message_id=message_id, delta=text)
        yield MessageCompleted(run_id=run_id, message_id=message_id, output_text=text)

    # ----------------------------------------------------------------- the model

    async def _answer(self, look: Look, question: Callable[[Look], Message], prompt: str = "pilot") -> AsyncIterator[str]:
        """``_ask``, and once more without the clip when the server will not read one."""
        begun = False
        try:
            async for line in self._ask(question(look), prompt):
                begun = True
                yield line
            return
        except _ModelFailed:
            if begun or not look.clip:
                raise
        logger.info("pilot: %s does not read a clip; pictures only from here", self.provider.model)
        self._film = False
        async for line in self._ask(question(replace(look, clip="")), prompt):
            yield line

    async def _ask(self, question: Message, prompt: str = "pilot") -> AsyncIterator[str]:
        """The model's answer a line at a time, cut short when the person says or does something."""
        self._news.clear()
        if self._steering or self._cancel_reason or self._person:
            return
        started, first = time.monotonic(), None
        options: dict[str, Any] = {"max_tokens": 700, "reasoning_effort": "none"}
        if isinstance(self.provider, OpenAIProvider):
            options["temperature"] = 0
        if self.session_id:
            options["session_id"] = f"{self.session_id}-{prompt}"
        stream = self.provider.stream([question], None, load_prompt(prompt), **options)
        news = asyncio.create_task(self._news.wait())
        left = ""
        try:
            while True:
                coming = asyncio.ensure_future(anext(stream, None))
                await asyncio.wait({coming, news}, timeout=_MODEL_SILENCE, return_when=asyncio.FIRST_COMPLETED)
                if not coming.done():
                    coming.cancel()
                    await asyncio.gather(coming, return_exceptions=True)
                    if news.done():
                        return
                    raise _ModelFailed(f"The model has been silent for {_MODEL_SILENCE:.0f} seconds.")
                try:
                    event = coming.result()
                except Exception as error:
                    raise _ModelFailed(f"{type(error).__name__}: {error}") from error
                if event is None:
                    break
                if isinstance(event, ProviderError):
                    raise _ModelFailed(event.error)
                if isinstance(event, ProviderTextDelta):
                    if first is None:
                        first = time.monotonic() - started
                        logger.info("pilot: first word after %d ms", first * 1000)
                    left += event.delta
                    while "\n" in left:
                        line, left = left.split("\n", 1)
                        yield line
                        if self._news.is_set():
                            return
            if left.strip():
                yield left
        finally:
            news.cancel()
            await stream.aclose()

    @staticmethod
    def _question(requests: list[str], steps: list[str], earlier: str, look: Look, still: bool, todo: str = "", to_play: bool = False) -> Message:
        front = look.front
        text = [f"In front: {front.get('app') or 'nothing'}" + (f", window \"{front['title'][:100]}\"" if front.get("title") else "")]
        if game := games.playing(front):
            text.append(game.controls)
        if earlier:
            text.append(f"Earlier in this conversation:\n{earlier}")
        text.append(f"The person said: {requests[0]}")
        text += [f"Then, while you worked, they added: {r}" for r in requests[1:]]
        if to_play:
            text.append(
                "You can play games here: once the game's own window is in front, you are given its controls by themselves. Your part now is only to start it. "
                'Games are in the app NX2Apple: open "NX2Apple", click the game, then click its Play button once, and wait 3000. If the game is not there, say so with done.'
            )
        if todo:
            text.append(f"Your list: {todo}")
        if steps:
            first = max(0, len(steps) - 20)
            text.append("You have done, in order:\n" + "\n".join(f"{i + 1}. {s}" for i, s in enumerate(steps) if i >= first))
            text.append("Nothing on the screen changed after the last step." if still else "The picture shows the screen now, after those steps.")
        text.append("Speak Chinese in say and done." if re.search(r"[\u4e00-\u9fff]", requests[-1]) else "Speak English in say and done.")
        text.append("Your next command lines:")
        return PilotRunner._seen(look, text)

    @staticmethod
    def _seen(look: Look, text: list[str]) -> Message:
        picture = ImageBlock(data=look.jpeg, mime_type="image/jpeg")
        if look.clip:
            text.insert(0, "The clip is the last second, to see what moves and which way. The picture after it is the screen now: point only in that.")
        return Message(role="user", content=[*([_Clip(look.clip)] if look.clip else []), picture, TextBlock(text="\n\n".join(text))])

    # -------------------------------------------------------------------- helpers

    def _other(self, name: str) -> str:
        """What is under the point, when its numbers say it is not what the model named:
        row 19 for "Order 30". Words differ too often between a screen and a description."""
        meant, there = (set(re.findall(r"\d+", text)) for text in (name, self._under))
        return self._under if meant and there and not meant & there else ""

    async def _moved_on(self, last: str) -> bool:
        """What the last command surely did to the places of things: scrolled them, or put a menu over them."""
        if last == "scroll":
            return True
        if last != "click":
            return False
        await asyncio.sleep(0.06)  # a menu's window comes a moment after the click
        return bool((await self.hands.call("menu")).get("open"))

    async def _close_menu(self) -> None:
        """A menu open at the refused choice would swallow the next click."""
        under = await self.hands.call("menu")
        if under.get("open"):
            await self.hands.call("press", keys="escape")

    def _words(self, english: str, chinese: str) -> str:
        return chinese if self._chinese else english

    def _take_steering(self) -> list[tuple[str, str]]:
        taken, self._steering = self._steering, []
        return taken

    def _check(self) -> None:
        if self._cancel_reason:
            raise _Stopped(self._cancel_reason)
        if self._person == "stop":
            raise _Stopped("You pressed Esc twice.")
        if self._person:
            raise _Stopped("You took the mouse or keyboard, so I let go.")

    def _earlier(self) -> str:
        """The last few things said, so that "the other one" means something."""
        lines = []
        for message in self.session.messages[-6:]:
            text = message.content if isinstance(message.content, str) else message.text
            text = re.sub(r"\s+", " ", text or "").strip()
            if text and message.role in ("user", "assistant"):
                lines.append(f"{'Person' if message.role == 'user' else 'You'}: {text[:300]}")
        return "\n".join(lines)

    def _remember(self, text: str) -> None:
        self.session.add("assistant", text)


class _Stopped(Exception):
    """The run ends here, by the person's wish."""


class _ModelFailed(Exception):
    pass
