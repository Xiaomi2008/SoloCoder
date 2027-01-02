from __future__ import annotations

import asyncio
import itertools
import json
import sys
from pathlib import Path

import pytest

from openagent.core.session import Session
from openagent.pilot.hands import Hands
from openagent.pilot.runner import PilotRunner
from openagent.provider.base import BaseProvider
from openagent.providers import ProviderTextDelta
from openagent.runtime.permissions import PermissionDecision


class Script(BaseProvider):
    """Writes each answer in small pieces, and keeps what it was asked."""

    def __init__(self, *answers: str, pause: float = 0) -> None:
        super().__init__("script")
        self.answers, self.pause, self.asked = list(answers), pause, []

    async def chat(self, *args, **kwargs):
        raise NotImplementedError

    async def stream(self, messages, tools=None, system_prompt="", **kwargs):
        self.asked.append(messages[0].text)
        answer = self.answers.pop(0)
        for i in range(0, len(answer), 5):
            await asyncio.sleep(self.pause)
            yield ProviderTextDelta(message_id="m", delta=answer[i : i + 5])


class Desk:
    def __init__(self, tmp_path: Path) -> None:
        self.log, self.hands, self.asked, self.yes = tmp_path / "log", None, [], True
        self.session = Session(system_prompt="")

    def runner(self, provider: Script, **screen) -> PilotRunner:
        self.hands = Hands([sys.executable, str(Path(__file__).with_name("fake_hands.py")), str(self.log), json.dumps(screen)])

        async def ask(request):
            self.asked.append(request.reason)
            return PermissionDecision(granted=self.yes)

        count = itertools.count()
        return PilotRunner(provider, hands=self.hands, session=self.session, ask_person=ask, next_id=lambda kind: f"{kind}{next(count)}")

    @property
    def did(self) -> list[str]:
        """What reached the screen, without the looking."""
        quiet = ("ready", "begin", "end", "look", "at", "focus", "show", "menu")
        return [f"{r['do']} {r.get('what') or r.get('text') or r.get('keys') or int(r.get('x', 0))}" for r in map(json.loads, self.log.read_text().splitlines()) if r["do"] not in quiet]


@pytest.fixture
async def desk(tmp_path):
    desk = Desk(tmp_path)
    yield desk
    if desk.hands:
        await desk.hands.close()


async def collect(runner: PilotRunner, prompt: str, during=None) -> list:
    events = []
    async for event in runner.stream(prompt, run_id="r"):
        events.append(event)
        if during:
            during(event, events)
    return events


def spoken(events) -> list[str]:
    return [e.output_text for e in events if e.type == "message_completed"]


async def test_a_request_from_words_to_done(desk):
    model = Script('open "Notes"\nclick 5 5 "too early"\n', 'click 500 100 "New Note"\ntype "milk"\ndone "Done."', 'done "It is written down."')
    events = await collect(desk.runner(model), "write down milk")
    # Nothing planned for a window that had not opened yet is done, and "done" waits for a look.
    assert desk.did == ["open Notes", "click 1000", "type milk"]
    assert spoken(events) == ["It is written down."]
    assert events[-1].type == "run_completed" and events[-1].result.output_text == "It is written down."
    assert '2. click "New Note"' in model.asked[2]
    assert [m.text for m in desk.session.messages] == ["write down milk", "It is written down."]


async def test_the_next_request_knows_the_last(desk):
    await collect(desk.runner(Script('done "Two notes: milk and eggs."')), "what notes are there?")
    await desk.hands.close()
    model = Script('done "OK"')
    await collect(desk.runner(model), "the second one")
    assert "You: Two notes: milk and eggs." in model.asked[0]


async def test_a_line_is_run_before_the_next_is_written(desk):
    model = Script('press cmd+n\ntype "a long line that takes the model a while to write"\n', "done", pause=0.02)
    seen = []

    def during(event, events):
        if event.type == "tool_call_completed":
            seen.append(asyncio.get_running_loop().time())

    await collect(desk.runner(model), "go", during)
    assert seen[1] - seen[0] > 0.15


async def test_simple_requests_ask_no_model(desk):
    await collect(desk.runner(Script()), "往下滚")
    assert desk.did == ["scroll 1000"]


async def test_an_open_that_names_no_app_goes_to_the_model(desk):
    model = Script('done "There is nothing by that name."')
    events = await collect(desk.runner(model), "open nothing")
    assert spoken(events) == ["There is nothing by that name."]
    assert not [e for e in events if e.type.startswith("tool")]


@pytest.mark.parametrize("yes", [True, False])
async def test_sending_is_asked_about(desk, yes):
    desk.yes = yes
    model = Script('click 500 500 "OK"\npress tab\n', *['done "Sent."'] * yes)
    events = await collect(desk.runner(model, **{"1000": "Send"}), "send it")
    assert desk.did == (["click 1000", "press tab"] if yes else [])
    assert len(desk.asked) == 1 and '"Send"' in desk.asked[0]
    assert [e.granted for e in events if e.type == "permission_resolved"] == [yes]
    assert spoken(events) == ["Sent." if yes else "All right, I left it."]


async def test_new_words_stop_the_model_mid_sentence(desk):
    slow = 'press cmd+n\ntype "' + "blah " * 60 + '"\n'
    model = Script(slow, 'type "short"\n', "done", pause=0.01)
    runner = desk.runner(model)

    def during(event, events):
        if event.type == "tool_call_completed" and len(events) < 5:
            assert runner.steer("no, write short instead")

    events = await collect(runner, "write a poem", during)
    assert desk.did == ["press cmd+n", "type short"]
    assert "they added: no, write short instead" in model.asked[1]
    assert [e.text for e in events if e.type == "steering_delivered"] == ["no, write short instead"]
    assert runner.steer("too late") is None


async def test_the_persons_own_hand_ends_it(desk):
    model = Script('click 999 5 "corner"\ntype "more"\n')
    events = await collect(desk.runner(model), "go")
    assert events[-1].type == "run_cancelled" and "You took the mouse" in events[-1].reason
    assert desk.did == ["click 1998"]


async def test_cancel_reaches_a_silent_model(desk):
    runner = desk.runner(Script("x" * 500, pause=0.5))
    asyncio.get_running_loop().call_later(0.3, runner.cancel, "enough")
    events = await asyncio.wait_for(collect(runner, "go"), 3)
    assert (events[-1].type, events[-1].reason) == ("run_cancelled", "enough")


async def test_without_the_permission_it_says_which(desk):
    events = await collect(desk.runner(Script(), accessibility=False), "go")
    assert "SoloCoder in Accessibility" in spoken(events)[0]


async def test_steps_that_change_nothing_end_in_a_question(desk):
    model = Script(*["scroll 5 5 down 5\n"] * 10)
    events = await collect(desk.runner(model, changed=0), "go")
    assert "stuck" in spoken(events)[0]
    assert "Nothing on the screen changed" in model.asked[1]


@pytest.mark.parametrize(("first", "menu"), [("scroll 500 500 down 5", False), ("click 5 5 \"Contact by\"", True)])
async def test_it_looks_again_before_pointing_at_what_has_moved(desk, first, menu):
    model = Script(f'{first}\nclick 500 500 "Order 35"\n', "done")
    await collect(desk.runner(model, menu=menu), "go")
    assert len(desk.did) == 1 and "Order 35" not in model.asked[1]


async def test_it_answers_in_the_language_of_the_newest_words(desk):
    model = Script("done")
    await collect(desk.runner(model), "关掉它")
    assert "Speak Chinese" in model.asked[0]


@pytest.mark.parametrize("on", [True, False])
async def test_a_checkbox_that_is_right_already_is_left_alone(desk, on):
    model = Script('tick {"label": "VIP", "point_2d": [5, 5]}\n', "done")
    await collect(desk.runner(model, on=on), "tick VIP")
    assert len(desk.did) == (0 if on else 1)
    assert ("already was" in model.asked[1]) is on


async def test_a_checkbox_is_not_flipped_blindly(desk):
    model = Script('click 5 5 "VIP"\n', 'done "It is off."')
    await collect(desk.runner(model, on=False), "untick VIP")
    assert desk.did == [] and "is off now" in model.asked[1]


@pytest.mark.parametrize(("changed", "clicks"), [(0.01, 2), (0.5, 4)])
async def test_the_same_button_again_and_again_is_stopped(desk, changed, clicks):
    model = Script(*['click 5 5 "Save"\n'] * 4, "done")
    events = await collect(desk.runner(model, changed=changed), "go")
    assert len(desk.did) == clicks  # on new pages each "Next" is another step
    assert ("keep coming back" in " ".join(spoken(events))) is (clicks == 2)


async def test_a_row_with_another_number_is_not_clicked(desk):
    model = Script('click 500 500 "Order 30"\n', "done")
    await collect(desk.runner(model, **{"1000": "Order 19 Apples $57"}), "order 30")
    assert desk.did == [] and "Order 19" in model.asked[1]


async def test_its_list_is_kept_until_the_request_changes(desk):
    model = Script('todo "one; two"\npress a\n', "done")
    events = await collect(desk.runner(model), "one and two")
    assert "Your list: one; two" in model.asked[1] and spoken(events) == []


async def test_talk_that_is_not_for_it(desk):
    events = await collect(desk.runner(Script("ignore")), "and now the weather")
    assert spoken(events) == [] and desk.did == []


async def test_an_answer_that_is_no_command_is_sent_back(desk):
    model = Script("Sure! I will do that.", 'done "OK"')
    await collect(desk.runner(model), "go")
    assert "was not understood" in model.asked[1]


MARIO = {"app": "SUPER MARIO ODYSSEY", "bundle": "org.nxnative.0100000000010000", "pid": 7}


async def test_a_game_behind_a_window_is_brought_forward_and_played(desk, monkeypatch, tmp_path):
    monkeypatch.setattr("openagent.pilot.games.keep_save", lambda front: tmp_path)
    runner = desk.runner(script := Script('goal "the flag"\nhold forward 300\n'), games=[MARIO])
    events = await collect(runner, "Play Super Mario Odyssey", during=lambda e, _: runner.cancel() if e.type == "tool_call_completed" else None)
    assert spoken(events)[0].startswith("I am playing") and "The game is Super Mario Odyssey" in script.asked[0]
    assert [d.split()[0] for d in desk.did if not d.startswith("release")][:2] == ["games", "activate"]


async def test_a_game_that_does_not_run_is_started_first(desk):
    script = Script('open "NX2Apple"\n', 'done "Mario is not in the list."\n')
    events = await collect(desk.runner(script), "Open NX2 Apple and play Mario")
    assert "You can play games here" in script.asked[0] and "open NX2Apple" in desk.did
    assert spoken(events) == ["Mario is not in the list."]


async def test_another_game_is_not_played_instead(desk):
    zelda = MARIO | {"bundle": "org.nxnative.0400486024dec000", "pid": 8}
    await collect(desk.runner(Script('done "It is not here."\n'), games=[zelda]), "play mario")
    assert not any(d.startswith("activate") for d in desk.did)


async def test_asked_about_the_game_it_looks_at_the_game(desk):
    script = Script('done "Yes, Mario is on a beach."\n')
    events = await collect(desk.runner(script, games=[MARIO]), "can you see the game?")
    assert "In front: SUPER MARIO ODYSSEY" in script.asked[0] and spoken(events) == ["Yes, Mario is on a beach."]
