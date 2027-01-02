from __future__ import annotations

import asyncio
import json

import pytest

from openagent.pilot import games
from openagent.pilot.commands import parse

from .test_runner import Script, collect, desk, spoken  # noqa: F401

MARIO = games.playing({"bundle": "org.nxnative.0100000000010000", "app": "SUPER MARIO ODYSSEY"})


@pytest.mark.parametrize("said, keys", [
    ("Run forward for 3 seconds.", [("w", 0, 3000)]),
    ("run forward for three seconds", [("w", 0, 3000)]),
    ("向前跑三秒", [("w", 0, 3000)]),
    ("往前跑3秒钟。", [("w", 0, 3000)]),
    ("Go left a little bit", [("a", 0, 500)]),
    ("向左走一点", [("a", 0, 500)]),
    ("Jump!", [("k", 0, 250)]),
    ("跳", [("k", 0, 250)]),
    ("跳一下", [("k", 0, 250)]),
    ("jump twice", [("k", 0, 250), ("k", 750, 250)]),
    ("keep running", [("w", 0, 10_000)]),
    ("一直往前跑", [("w", 0, 10_000)]),
    ("turn the camera left", [("shift+left", 0, 500)]),
    ("镜头向右转", [("shift+right", 0, 500)]),
    ("run forward and jump", [("w", 0, 1500), ("k", 400, 250)]),
    ("run forward for 2 seconds, then jump", [("w", 0, 2000), ("k", 2080, 250)]),
    ("向前跑两秒然后跳", [("w", 0, 2000), ("k", 2080, 250)]),
    ("long jump", [("w", 0, 1500), ("z", 450, 250), ("k", 530, 400)]),
    ("扔帽子", [("i", 0, 130)]),
    ("pause", [("return", 0, 130)]),
])
def test_what_is_said_plainly_is_keys(said, keys):
    assert MARIO.hear(said) == keys


@pytest.mark.parametrize("said", ["walk to that door", "open Safari", "beat this level", "跳到那个平台上", "run forward for 60 seconds", "what is on the right", "", "jump 50 times"])
def test_the_rest_is_for_the_model(said):
    assert MARIO.hear(said) is None


def test_only_games_are_games():
    assert games.playing({"bundle": "org.nxnative.NSPortBuilder"}) is None
    assert games.playing({"bundle": "com.apple.Terminal"}) is None
    assert games.playing({}) is None
    assert games.playing({"bundle": "org.nxnative.0400DDB020648000", "app": "Cyberpunk"}).hear("jump") == [("k", 0, 250)]
    assert MARIO.steps("fly") is None


def test_hold_is_read():
    command = parse("hold forward+jump 1200")
    assert (command.verb, command.text, command.ms) == ("hold", "forward+jump", 1200)
    assert parse("hold camera left 90000").ms == 10_000
    assert parse("hold a").ms == 130


GAME = {"bundle": "org.nxnative.0100000000010000", "app": "SUPER MARIO ODYSSEY", "pid": 60}


def sent(desk) -> list:
    return [[(s["key"], s["ms"]) for s in r["steps"]] if r["do"] == "play" else r["do"]
            for r in map(json.loads, desk.log.read_text().splitlines()) if r["do"] in ("play", "release", "end")]


async def test_keys_go_without_the_model(desk):  # noqa: F811
    model = Script()
    events = await collect(desk.runner(model, front=GAME), "jump")
    assert sent(desk) == [[("k", 250)], "end"] and not model.asked
    assert events[-1].type == "run_completed"


async def test_a_word_joins_in_and_another_way_takes_over(desk):  # noqa: F811
    runner = desk.runner(Script(), front=GAME)

    async def talk():
        await asyncio.sleep(0.5)
        runner.steer("jump")
        await asyncio.sleep(0.2)
        runner.steer("go left a bit")

    talking = asyncio.create_task(talk())
    await collect(runner, "keep running")
    await talking
    assert sent(desk) == [[("w", 10_000)], [("k", 250)], "release", [("a", 500)], "end"]


async def test_stop_lets_go_at_once(desk):  # noqa: F811
    runner = desk.runner(Script(), front=GAME)
    asyncio.get_running_loop().call_later(0.4, runner.cancel)
    events = await asyncio.wait_for(collect(runner, "keep running"), 3)
    assert sent(desk) == [[("w", 10_000)], "end"] and events[-1].type == "run_cancelled"


async def test_the_model_plays_what_needs_looking(desk):  # noqa: F811
    model = Script("hold forward 100\nhold fly 100\n", 'done "I am there."')
    events = await collect(desk.runner(model, front=GAME), "walk to that door")
    assert sent(desk) == [[("w", 100)], "end"] and spoken(events) == ["I am there."]
    assert "Super Mario Odyssey" in model.asked[0] and "no control called fly" in model.asked[1]


async def test_no_hold_outside_a_game(desk):  # noqa: F811
    model = Script("hold forward 100\n", 'done "No game is open."')
    await collect(desk.runner(model), "walk to that door")
    assert sent(desk) == ["end"]


@pytest.mark.parametrize("there, keys", [((500, 300), "w"), ((900, 700), "d"), ((100, 700), "a"), ((500, 950), "s"), ((700, 500), "wd"), ((300, 500), "wa")])
def test_the_way_to_a_point(there, keys):
    steps = games.toward((500, 700), there)
    assert "".join(key for key, _, _ in steps) == keys and all(120 <= ms <= 900 for _, _, ms in steps)


async def test_the_model_points_and_the_way_is_worked_out(desk):  # noqa: F811
    model = Script('go {"label": "door", "point_2d": [500, 700], "to": [900, 700]}\nhold a 100\n', 'done "There."')
    await collect(desk.runner(model, front=GAME), "walk to the door")
    assert sent(desk) == [[("d", 900)], "end"] and 'go towards "door"' in model.asked[1]


class Seeing(Script):
    """Keeps the kinds of block it was sent, and may refuse a video as a server does."""

    def __init__(self, *answers: str, refuses: bool = False) -> None:
        super().__init__(*answers)
        self.refuses, self.kinds = refuses, []

    async def stream(self, messages, tools=None, system_prompt="", **kwargs):
        self.kinds.append([b.type for b in messages[0].content])
        if self.refuses and "video" in self.kinds[-1]:
            raise RuntimeError("400: no video here")
        async for event in super().stream(messages, tools, system_prompt, **kwargs):
            yield event


async def test_a_game_is_shown_with_its_last_second(desk):  # noqa: F811
    model = Seeing('done "I see it."')
    runner = desk.runner(model, front=GAME)
    runner._film = True
    await collect(runner, "which way does it go")
    assert model.kinds == [["video", "image_url", "text"]] and "last second" in model.asked[0]


async def test_a_server_that_takes_no_video_gets_the_picture(desk):  # noqa: F811
    model = Seeing("hold forward 100\n", 'done "There."', refuses=True)
    runner = desk.runner(model, front=GAME)
    runner._film = True
    events = await collect(runner, "walk to the door")
    assert model.kinds == [["video", "image_url", "text"], ["image_url", "text"], ["image_url", "text"]]
    assert spoken(events) == ["There."] and "last second" not in model.asked[0]


async def test_other_apps_get_one_picture(desk):  # noqa: F811
    model = Seeing('done "Hello."')
    runner = desk.runner(model)
    runner._film = True
    await collect(runner, "read this to me")
    assert model.kinds == [["image_url", "text"]]


@pytest.mark.parametrize("said, hint", [
    ("Play the game.", ""), ("play mario", ""), ("Can you play the game by yourself?", ""), ("keep playing", ""), ("自己玩吧", ""), ("玩游戏", ""), ("继续玩", ""),
    ("play the game and collect coins", "and collect coins"), ("jump", None), ("display settings", None), ("go to the door", None),
])
def test_being_told_to_play(said, hint):
    assert games.asks_to_play(said) == hint


def test_enough_is_enough():
    assert all(map(games.enough, ("stop playing", "Stop.", "that's enough", "别玩了", "停下来", "不玩了")))
    assert not any(map(games.enough, ("stop at the door", "go left", "keep playing")))


@pytest.fixture
def saves(tmp_path, monkeypatch):
    monkeypatch.setattr(games, "HOME", tmp_path / "nx")
    monkeypatch.setattr(games, "KEPT", tmp_path / "kept")
    save = tmp_path / "nx" / "0100000000010000" / "save"
    save.mkdir(parents=True)
    (save / "File1.bin").write_text("moons")
    return save


def test_the_save_is_copied_and_old_copies_go(saves, monkeypatch):
    for n in range(12):
        monkeypatch.setattr(games.time, "strftime", lambda _, n=n: f"2026-01-{n + 1:02}")
        copy = games.keep_save(GAME)
    assert (copy / "File1.bin").read_text() == "moons" and (saves / "File1.bin").exists()
    assert len(list(copy.parent.iterdir())) == 10
    assert games.keep_save({"bundle": "org.nxnative.0400DDB020648000"}) is None


async def test_it_plays_until_told_to_stop(desk, saves):  # noqa: F811
    go = 'go {"label": "coin", "point_2d": [500, 700], "to": [900, 700]}'
    model = Script(f'goal "the coin"\n{go}\n', f'note "water kills"\n{go} jump\n', *["hold camera left 100\n"] * 50)
    runner = desk.runner(model, front=GAME)

    async def talk():
        await asyncio.sleep(1.2)
        runner.steer("get the moon")
        await asyncio.sleep(0.5)
        runner.steer("stop playing")

    talking = asyncio.create_task(talk())
    events = await asyncio.wait_for(collect(runner, "play the game"), 10)
    await talking
    played = [s for s in sent(desk) if isinstance(s, list)]
    assert [k for k, _ in played[0]] == ["d"] and [k for k, _ in played[1]] == ["d", "k"] and played[2] == [("shift+left", 100)]
    assert events[-1].type == "run_completed" and sent(desk)[-1] == "end"
    assert "Your goal: the coin" in model.asked[1] and "water kills" in model.asked[2]
    assert any("The person said: get the moon" in a for a in model.asked)


async def test_a_goal_that_does_not_work_is_given_up(desk, saves, monkeypatch):  # noqa: F811
    monkeypatch.setattr("openagent.pilot.runner.GIVE_UP", 2)
    monkeypatch.setattr("openagent.pilot.runner.PLAY_FOR", 1.0)
    model = Script('goal "the moon"\nhold a 50\n', *["hold a 50\n"] * 200)
    await collect(desk.runner(model, front=GAME), "play the game")
    assert "the moon (did not get there)" in model.asked[2] and "You have no goal" in model.asked[2]


async def test_no_copy_no_play(desk, tmp_path, monkeypatch):  # noqa: F811
    monkeypatch.setattr(games, "HOME", tmp_path / "none")
    events = await collect(desk.runner(Script(), front=GAME), "play the game")
    assert sent(desk) == ["end"] and "not playing" in spoken(events)[0]


def test_a_guess_far_from_the_character_is_put_right():
    assert games.feet(MARIO, (480, 660)) == (480, 660)
    assert games.feet(MARIO, (793, 160)) == games.feet(MARIO, (500, 500)) == MARIO.feet


async def test_a_model_that_only_talks_is_turned_round(desk, saves, monkeypatch):  # noqa: F811
    monkeypatch.setattr("openagent.pilot.runner.PLAY_FOR", 1.5)
    model = Script('goal "away from it"\n', 'goal "away from it"\n', *["hold a 100\n"] * 200)
    await collect(desk.runner(model, front=GAME), "play the game")
    assert sent(desk)[0] == [("shift+left", 700)] and "every answer needs a go or a hold" in model.asked[1]
    assert "take something else: away from it" in model.asked[2]


@pytest.mark.parametrize("said", [
    "Play Super Mario Odyssey", "Take control of the game and play Super Mario Odyssey", "Open NX2 Apple and play the game Mario Odyssey",
    "control Mario yourself", "start playing zelda", "play the game", "玩马里奥", "打开NX2Apple，帮我玩马里奥奥德赛", "控制游戏",
])
def test_a_game_is_wanted(said):
    assert games.wants(said)


@pytest.mark.parametrize("said", [
    "play some music", "play the mario trailer on youtube", "stop playing the game", "don't play mario", "how do I play zelda", "open the game folder",
    "别玩马里奥了", "怎么玩这个游戏", "open Safari",
])
def test_no_game_is_wanted(said):
    assert not games.wants(said)


ODYSSEY, OCARINA = ({"app": a, "bundle": f"org.nxnative.{t}", "pid": n} for a, t, n in (("SUPER MARIO ODYSSEY", "0100000000010000", 7), ("Ocarina of Time", "0400486024dec000", 8)))


def test_the_game_that_was_named():
    assert games.choose("play mario", [OCARINA, ODYSSEY]) is ODYSSEY and games.choose("玩塞尔达", [ODYSSEY, OCARINA]) is OCARINA
    assert games.choose("play the game", [OCARINA, ODYSSEY]) is OCARINA
    assert games.choose("play mario", [OCARINA]) is None and games.choose("play the game", []) is None
    assert games.besides("play super mario odyssey") == "" and "purple coins" in games.besides("play the game and get purple coins")


def test_swimming():
    mario = games.playing(ODYSSEY)
    keys = mario.hear("Just swim, otherwise he will die")
    assert ("w", 0, 1800) in keys and sum(key == "k" for key, *_ in keys) == 3
    assert mario.hear("游上去，不然他会死")


def test_a_question_about_the_picture():
    assert all(map(games.about, ("can you see the game?", "you can't see game playing screen?", "what do you see in Mario", "你能看到游戏吗")))
    assert not any(map(games.about, ("open Safari", "what do you see", "look at the mario video")))
    assert games.wants("Keep playing") and games.wants("continue. play the \\game")
