"""Playing a game by voice: which key does what, and what "run forward for 3 seconds" means.

A picture and a model take about a second, too long for a jump. So whatever says plainly
which controls to use becomes key presses here; only the rest goes to the model, which
then has ``hold`` for the same controls.

The keys are those of the games NX2Apple builds (its ``input_map.h``): a Switch
controller on the keyboard, wherever the person has not moved them.
"""

from __future__ import annotations

import math
import re
import shutil
import time
from dataclasses import dataclass, field
from pathlib import Path

#: One key: when it goes down and for how long, in milliseconds.
Step = tuple[str, int, int]

TAP = 130
#: The helper lets go after this in any case (``Input.longest``).
LONGEST = 10_000
#: One request; more than this is a plan, and out of date before its end.
WHOLE = 30_000

_BUTTONS = {
    "forward": "w", "back": "s", "left": "a", "right": "d",
    "camera left": "shift+left", "camera right": "shift+right", "camera up": "shift+up", "camera down": "shift+down",
    "a": "j", "b": "k", "x": "u", "y": "i", "l": "q", "r": "e", "zl": "z", "zr": "c", "ls": "f", "rs": "g",
    "plus": "return", "minus": "tab", "up arrow": "up", "down arrow": "down", "left arrow": "left", "right arrow": "right", "shake": "space",
}
_WAYS = ("forward", "back", "left", "right")


@dataclass(frozen=True)
class Game:
    name: str
    #: What a move is made of, in buttons: (button, at, ms).
    moves: dict[str, tuple[Step, ...]] = field(default_factory=dict)
    #: What a player knows, for when it plays by itself.
    tips: str = ""
    #: Where the camera keeps the character's feet, on the grid.
    feet: tuple[float, float] = (500, 630)

    def steps(self, controls: str, ms: int | None = None) -> list[Step] | None:
        """``forward+jump`` as keys: ways are held for ``ms``, moves are done during it."""
        names = [n.strip().lower() for n in controls.split("+") if n.strip()]
        steps: list[Step] = []
        ways = [n for n in names if n in _BUTTONS and (n in _WAYS or n.startswith("camera"))]
        acts = [n for n in names if n not in ways]
        length = min(LONGEST, max(50, ms if ms is not None else 1500 if set(ways) & set(_WAYS) else 500))
        for name in acts:
            start = min(400, length // 2) if ways else 0
            if move := self.moves.get(name):
                steps += [(_BUTTONS[b], start + at, long) for b, at, long in move]
            elif name in _BUTTONS:
                steps.append((_BUTTONS[name], start, TAP if ways or ms is None else length))
            else:
                return None
        if ways:
            length = max(length, end(steps))  # still running when it lands
        # A move that brings its own direction gives way to one that was said.
        if set(ways) & set(_WAYS):
            steps = [s for s in steps if s[0] not in {_BUTTONS[w] for w in _WAYS}]
        return [(_BUTTONS[w], 0, length) for w in ways] + steps

    @property
    def controls(self) -> str:
        """For the model."""
        moves = f" Moves: {', '.join(self.moves)}." if self.moves else ""
        return (
            f"This is a game, {self.name}. You can play it: these commands are its controller, so never say that you cannot, or that one is needed. Clicking, typing and press do nothing in it. Use instead, one a line:\n"
            "hold NAME MS      (hold forward 1500; hold forward+jump 1200; hold a 130. NAME is one control or a few joined by +, MS up to 10000)\n"
            'go {"label": "the door", "point_2d": [X1, Y1], "to": [X2, Y2]}      (to walk to something you see: the first point is the feet of your character, the second where the thing meets the ground)\n'
            f"Controls: {', '.join(_BUTTONS)}.{moves}\n"
            "The game goes on while you look, so do one thing at a time, then look again. To reach something in the picture always use go, one line, "
            "then look: it goes the right way and no farther. If water, a gap or a wall is in between, go to a safe place beside it first. "
            "Only when the thing is not in the picture, turn: hold camera left 500. You are there, and write done, when the character stands on it or touches it. "
            "A black picture is the game loading or changing scenes: wait 1500 and look again, and do not say that you cannot see it. "
            "In a menu, up arrow and down arrow move the choice and a confirms. Never choose New Game, Save, Overwrite, Delete or Quit unless they asked for it. "
            "If they asked for something that takes fast reactions, do the part you can and say so with done."
        )

    def hear(self, said: str) -> list[Step] | None:
        """The keys for a request that says plainly what to press. None: it takes a look at the screen."""
        said = said.strip().lower()
        said = re.sub(r"[,， ]*(?:\botherwise\b|\bor (?:he|she|you|it|else)\b|\bbecause\b|不然|否则|要不然).*$", "", said, flags=re.S)  # why, not what
        said = re.sub(r"^(?:please|okay|ok|now|just|mario|请|现在|马里奥|让马里奥|帮我)[ ,，]*|[ ,，]*(?:please|now|吧|了)?[.。!！?？ ]*$", "", said)
        steps: list[Step] = []
        for part in re.split(r"\s*(?:[,，;；。]|\band then\b|\bthen\b|然后|接着|之后|再)\s*", said):
            if not part:
                continue
            found = self._part(part)
            if found is None:
                return None
            after = end(steps) + 80 if steps else 0
            steps += [(key, after + at, ms) for key, at, ms in found]
        return steps if steps and end(steps) <= WHOLE else None

    def _part(self, part: str) -> list[Step] | None:
        """What is done at one time: "run forward and jump"."""
        ways: dict[str, int | None] = {}
        acts: list[tuple[str, int]] = []
        for atom in re.split(r"\s*(?:\band\b|\bwhile\b|\bwith\b|\+|并且|同时|一边|并)\s*", part):
            if not atom:
                continue
            found = self._atom(atom)
            if found is None:
                return None
            name, ms, count = found
            if name in _WAYS or name.startswith("camera"):
                ways[name] = ms
            else:
                acts.append((name, count))
        if len(acts) == 1 and not ways:
            name, count = acts[0]
            once = self.steps(name) or []
            apart = end(once) + (500 if "jump" in name else 150)
            return [(key, at + n * apart, ms) for n in range(count) for key, at, ms in once] or None
        if any(count > 1 for _, count in acts):
            return None
        said = [ms for ms in ways.values() if ms is not None]
        return self.steps("+".join([*ways, *(name for name, _ in acts)]), max(said) if said else None)

    def _atom(self, atom: str) -> tuple[str, int | None, int] | None:
        """One control, how long, and how many times."""
        ms, count = None, 1
        number = r"(\d+(?:\.\d+)?|half a|an?|one|two|three|four|five|six|seven|eight|nine|ten|[半一二两三四五六七八九十])"
        if found := re.search(rf"\s*(?:for )?(?:about )?{number}\s*(?:more )?(?:seconds?|secs?|s\b|秒钟?|秒)", atom):
            ms, atom = int(_number(found[1]) * 1000), atom[: found.start()] + atom[found.end():]
        elif found := re.search(rf"\s*{number}\s*(?:times|次|下)$|\s*\b(once|twice)$", atom):
            count, atom = {"once": 1, "twice": 2}.get(found[2]) or int(_number(found[1])), atom[: found.start()]
        elif found := re.search(r"\s*\b(?:just )?a (?:tiny |little )?(?:bit|little|step)(?: more)?$|(?:一点点?|一步|一小步|一下)$", atom):
            ms, atom = 500, atom[: found.start()]
        if found := re.match(r"(?:keep|continue)\s+|一直|继续|不停地?", atom):
            ms, atom = ms or LONGEST, atom[found.end():]
        atom = re.sub(r"\s+", " ", atom).strip()
        if not 1 <= count <= 8 or (ms is not None and not 0 < ms <= LONGEST):
            return None
        for name, pattern in _WORDS.items():
            if (name in _BUTTONS or name in self.moves) and re.fullmatch(pattern, atom):
                if name.startswith("camera") and ms == 500:
                    ms = 250
                return name, ms, count
        return None


def feet(game: Game, said: tuple[float, float]) -> tuple[float, float]:
    """Where the character stands: as the model says when that can be, since it often
    names the target twice, or the middle of the picture."""
    return said if math.dist(said, game.feet) <= 110 else game.feet


def toward(here: tuple[float, float], there: tuple[float, float]) -> list[Step]:
    """The way from one point of the picture to another, on the ground, as keys.

    The models point well and steer badly: asked for left or forward they run past.
    The picture is a wide one squeezed square, and the ground in it is seen at a slant."""
    right, away = (there[0] - here[0]) * 1.78, (here[1] - there[1]) * 1.8
    far = math.hypot(right, away)
    if far < 25:
        return []
    turn = round(math.atan2(away, right) / (math.pi / 4)) % 8
    keys = ("d", "wd", "w", "wa", "a", "sa", "s", "sd")[turn]
    # Short of it rather than past it: the next look corrects both.
    return [(key, 0, int(min(900, max(120, far * 1.3)))) for key in keys]


def end(steps: list[Step]) -> int:
    return max((at + ms for _, at, ms in steps), default=0)


def _number(word: str) -> float:
    if word[0].isdigit():
        return float(word)
    if word in ("half a", "半"):
        return 0.5
    if word in ("a", "an", "两"):
        return 2 if word == "两" else 1
    names = ("one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten")
    return 1 + (names.index(word) if word in names else "一二三四五六七八九十".index(word))


_GO = r"(?:go|goes|going|run|running|walk|walking|move|moving|head)"
_ZH_GO = r"(?:跑|走|移动|前进|冲)"
_LOOK = r"(?:turn|move|rotate|pan|swing) (?:the )?(?:camera|view)|(?:camera|look|view)"
_ZH_LOOK = r"(?:把)?(?:镜头|视角|视野)(?:向|往|朝)?"
#: Tried in this order; the moves are for the games that have them.
_WORDS = {
    "forward": rf"{_GO}|{_GO} (?:straight )?(?:forwards?|ahead|straight|up)|forwards?|(?:向|往|朝)前(?:方)?(?:面)?{_ZH_GO}?|{_ZH_GO}|前进",
    "back": rf"{_GO} (?:back|backwards?|down)|backwards?|back up|(?:向|往|朝)后(?:面)?(?:{_ZH_GO}|退)?|后退",
    "left": rf"{_GO} (?:to the )?left|left|(?:向|往|朝)左(?:边)?{_ZH_GO}?",
    "right": rf"{_GO} (?:to the )?right|right|(?:向|往|朝)右(?:边)?{_ZH_GO}?",
    "camera left": rf"(?:{_LOOK}) (?:to the )?left|{_ZH_LOOK}左(?:转|移)?",
    "camera right": rf"(?:{_LOOK}) (?:to the )?right|{_ZH_LOOK}右(?:转|移)?",
    "camera up": rf"(?:{_LOOK}) up|{_ZH_LOOK}上(?:转|移)?",
    "camera down": rf"(?:{_LOOK}) down|{_ZH_LOOK}下(?:转|移)?",
    "center camera": r"(?:center|centre|reset) (?:the )?camera|(?:重置|回正)(?:镜头|视角)",
    "long jump": r"(?:do )?(?:a )?long[ -]?jump|(?:跳远|远跳)",
    "high jump": r"(?:do )?(?:a )?(?:high|big)[ -]?jump|jump (?:high|higher)|(?:高跳|跳高(?:一点)?|大跳)",
    "backflip": r"(?:do )?(?:a )?back ?flip|后空翻",
    "ground pound": r"(?:do )?(?:a )?(?:ground|butt)[ -]?pound|(?:坐地|下砸|砸地|屁股墩)",
    "jump": r"(?:do )?(?:a )?(?:jump|hop)|起?跳(?:起来|跃)?",
    "throw cap": r"throw (?:the |your |his )?(?:cap|hat|cappy)|(?:cap|hat) throw|(?:扔|丢|甩)(?:出)?帽子?",
    "swim": r"swim(?:ming)?(?: up| forwards?| ahead| to the (?:surface|top))?|(?:往上|向上|往前|向前)?游(?:泳|上去|起来|过去)?",
    "crouch": r"(?:crouch|duck|squat)(?: down)?|蹲(?:下)?",
    "attack": r"(?:attack|hit|swing(?: the sword)?|slash)|(?:攻击|砍|打)",
    "sheathe": r"(?:sheathe|put away)(?: the)?(?: sword| weapon)?|收(?:起)?(?:武器|剑)",
    "talk": r"(?:talk|interact|pick (?:it )?up|open it)|(?:对话|说话|互动|捡起来)",
    "plus": r"(?:open |close )?(?:the )?(?:pause(?: menu| the game)?|menu)|unpause|(?:press )?(?:the )?plus(?: button)?|(?:打开|关闭)?菜单|暂停(?:游戏)?|加号",
    "minus": r"(?:open |close )?(?:the )?map|(?:press )?(?:the )?minus(?: button)?|(?:打开|关闭)?地图|减号",
    "a": r"(?:confirm|(?:press |push |hit )(?:the )?a(?: button)?)|确认|确定|按 ?a(?:键)?",
    **{b: rf"(?:press |push |hit )(?:the )?{b}(?: button)?|按 ?{b}(?:键)?" for b in ("b", "x", "y", "l", "r", "zl", "zr")},
    "up arrow": r"(?:press )?up(?: arrow)?|上",
    "down arrow": r"(?:press )?down(?: arrow)?|下",
}

_BASIC = {"jump": (("b", 0, 250),)}
_ODYSSEY = {
    "jump": (("b", 0, 250),),
    "high jump": (("b", 0, 650),),
    "long jump": (("forward", 0, 1500), ("zl", 450, 250), ("b", 530, 400)),
    "backflip": (("zl", 0, 600), ("b", 300, 400)),
    "ground pound": (("b", 0, 250), ("zl", 420, 200)),
    "throw cap": (("y", 0, TAP),),
    "crouch": (("zl", 0, 800),),
    "swim": (("forward", 0, 1800), ("b", 0, 200), ("b", 600, 200), ("b", 1200, 200)),
    "center camera": (("l", 0, TAP),),
    "talk": (("a", 0, TAP),),
}
_ODYSSEY_TIPS = (
    "Mario's life is the number in the ring at the top right: at 1, keep away from enemies and look for a heart. Collect gold coins, purple coins and Power Moons "
    "(large, bright, shaped like a moon). Hit blocks and small enemies with hold throw cap 130, or land on them. The big black ball on a chain (a Chain Chomp) lunges: stay out of its reach. "
    "A flag on a pole is a checkpoint: touch it. Fast rivers and white falling water take him away. In deep water his air runs out: hold swim 1800, again and again, until he is on land."
)
_WILD = {
    "jump": (("x", 0, 200),),
    "attack": (("y", 0, TAP),),
    "crouch": (("ls", 0, TAP),),
    "sheathe": (("b", 0, TAP),),
    "center camera": (("zl", 0, TAP),),
    "talk": (("a", 0, TAP),),
}
_PREFIX = "org.nxnative."
_GAMES = {
    "0100000000010000": Game("Super Mario Odyssey", _ODYSSEY, _ODYSSEY_TIPS),
    "01007ef00011e000": Game("Breath of the Wild", _WILD),
    "0100f2c0115b6000": Game("Tears of the Kingdom", _WILD),
}


_PLAY = re.compile(r"(?:please |just |can you |could you |go on and |keep |continue )*play(?:ing)?\b(?: the| this)?(?: game| mario| it)?(?: (?:for me|by yourself|on your own|now))*(?P<en>.*)|(?:请|帮我|继续|你|自己|来|开始|随便|一直)*玩(?:一下|吧|一会儿?|下去)?(?:这个)?(?:游戏|马里奥)?(?P<zh>.*)", re.S)
_ENOUGH = re.compile(r"(?:please )?(?:stop|quit|end)(?: playing)?(?: the game| now| it)?|that'?s enough|enough|(?:别|不要|不)(?:再)?玩了?|停(?:止|下)?(?:来)?(?:玩)?(?:游戏)?(?:吧|了)?|够了", re.I)


def asks_to_play(said: str) -> str | None:
    """Told to play by itself: what it was told besides, or None when it was not."""
    found = _PLAY.fullmatch(_plain(said))
    return (found["en"] or found["zh"] or "").strip(" ,，吧啊呀") if found else None


_TITLES = {
    "0100000000010000": r"mario|odyssey|马里奥|马力欧|奥德赛",
    "01007ef00011e000": r"zelda|breath|\bwild\b|塞尔达|旷野|荒野",
    "0100f2c0115b6000": r"zelda|tears|kingdom|塞尔达|王国之泪",
    "0400486024dec000": r"zelda|ocarina|塞尔达|时之笛",
}
_TITLE = "|".join(dict.fromkeys("|".join(_TITLES.values()).split("|")))
_WANTS = re.compile(rf"\bplay(?:ing)?\b.*?(?:\bgame\b|{_TITLE})|\b(?:take (?:over|control)|control)\b.*?(?:\bgame\b|{_TITLE})|(?:玩|控制|操作).*?(?:游戏|{_TITLE})|(?:游戏|{_TITLE}).*?玩|^(?:please )?(?:keep|continue|go on) playing$|^继续玩$", re.S)
_ABOUT = re.compile(rf"\b(?:see|look|watch|show)\b.*?(?:\bgame\b|{_TITLE})|(?:\bgame\b|{_TITLE}).*?\b(?:see|look|screen)\b|看.*?(?:游戏|{_TITLE})|(?:游戏|{_TITLE}).*?(?:看|画面|屏幕)", re.S)
_NOT_WANTED = re.compile(r"\b(?:don'?t|do not|stop|quit|never|how (?:do|to|can)|video|youtube|trailer|music|song|movie)\b|别|不要|不玩|不想|停|怎么|视频|音乐|歌|预告")


def wants(said: str) -> bool:
    """A game is to be played, whatever else is asked: "open NX2Apple and play Mario"."""
    said = _plain(said)
    return bool(_WANTS.search(said)) and not _NOT_WANTED.search(said)


def about(said: str) -> bool:
    """Asked what is to be seen in the game: "can you see the game?"."""
    said = _plain(said)
    return bool(_ABOUT.search(said)) and not _NOT_WANTED.search(said)


def title_of(front: dict) -> str:
    return str(front.get("bundle") or "").lower().removeprefix(_PREFIX)


def choose(said: str, running: list[dict]) -> dict | None:
    """The game that was meant, of those running, the newest first. None when it is another one."""
    said = _plain(said)
    if not re.search(_TITLE, said):
        return running[0] if running else None
    return next((g for g in running if re.search(_TITLES.get(title_of(g), "(?!)"), said)), None)


def besides(said: str) -> str:
    """What it was told besides to play this game."""
    return re.sub(rf"\bsuper\b|{_TITLE}|\bof (?:the|time)\b|超级", "", asks_to_play(said) or "").strip(" ,，.。:：")


def enough(said: str) -> bool:
    return bool(_ENOUGH.fullmatch(_plain(said)))


def _plain(said: str) -> str:
    return said.strip().strip(".。!！?？,， ").lower()


#: Where NX2Apple's games keep their things, a folder for each title.
HOME = Path.home() / "Library" / "Application Support" / "nxnative"
KEPT = Path.home() / ".openagent" / "game-saves"
_COPIES = 10


def keep_save(front: dict) -> Path | None:
    """A copy of the game's save, before a machine plays on with it. None when there is none to copy."""
    title = str(front.get("bundle") or "").lower().removeprefix(_PREFIX)
    if not re.fullmatch(r"[0-9a-f]{16}", title):
        return None
    home = HOME / title.upper()
    try:
        named = (home / "save-location").read_text().strip()
    except OSError:
        named = ""
    save = next((p for p in (Path(named) if named else None, home / "save") if p and p.is_dir() and any(p.iterdir())), None)
    if save is None:
        return None
    into = KEPT / title.upper()
    copy = into / time.strftime("%Y-%m-%d %H.%M.%S")
    shutil.copytree(save, copy)
    for old in sorted(p for p in into.iterdir() if p.is_dir())[:-_COPIES]:
        shutil.rmtree(old)
    return copy


def playing(front: dict) -> Game | None:
    """The game in front, if what is in front is one whose keys are known."""
    bundle = str(front.get("bundle") or "").lower()
    title = bundle.removeprefix(_PREFIX)
    if title == bundle or not re.fullmatch(r"[0-9a-f]{16}", title):
        return None  # NX2Apple itself, among others
    return _GAMES.get(title) or Game(str(front.get("app") or "a game"), _BASIC)
