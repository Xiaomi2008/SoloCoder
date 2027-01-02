"""The lines a pilot model writes, and the requests that need no model at all."""

from __future__ import annotations

import json
import re
from dataclasses import dataclass

#: Points are on this grid across the picture, whatever its size, and are written
#: ``{"label": …, "point_2d": [x, y]}``: how the Qwen models were taught to point.
#: With this and square pictures 52 of 52 made-up targets are hit; the same model
#: asked for a plain ``click X Y "name"`` hit 29.
GRID = 1000
#: One notch of ``scroll``, in points.
NOTCH = 120


class BadCommand(ValueError):
    """A line that is not a command; the message is for the model."""


@dataclass(frozen=True)
class Command:
    verb: str
    #: Grid points: one, or two for a drag.
    points: tuple[tuple[float, float], ...] = ()
    #: What is clicked, typed, pressed, opened or said.
    text: str = ""
    button: str = "left"
    count: int = 1
    dx: int = 0
    dy: int = 0
    ms: int = 0
    #: For a checkbox or switch: the state it should end in.
    want: bool | None = None
    #: ``go``: what is done on the way.
    also: str = ""

    @property
    def acts(self) -> bool:
        """It can change what is on the screen."""
        return self.verb not in ("say", "done", "ignore", "wait", "todo", "goal", "note")

    def __str__(self) -> str:
        """For the person, and for the model's list of what it has done."""
        name = f'"{self.text}"' if self.text else "this point"
        match self.verb:
            case "click":
                how = {("left", 1): "click", ("left", 2): "double-click", ("left", 3): "triple-click"}.get((self.button, self.count), f"{self.button}-click")
                return f"{how} {name}" if self.want is None else f"{'tick' if self.want else 'untick'} {name}"
            case "scroll":
                way = ("down" if self.dy > 0 else "up") if self.dy else ("right" if self.dx > 0 else "left")
                return f"scroll {way}"
            case "drag":
                return f"drag {name}" if self.text else "drag"
            case "go":
                return f"go towards {name}"
            case "wait":
                return f"wait {self.ms} ms"
            case "hold":
                return f"hold {self.text} {self.ms} ms"
            case "press":
                return f"press {self.text}"
            case _:
                return f"{self.verb} {name}" if self.text else self.verb


_QUOTED = re.compile(r'"((?:[^"\\]|\\.)*)"?\s*$', re.S)
_LABEL = re.compile(r'"label"\s*:\s*"((?:[^"\\]|\\.)*)"')
_NUMBER = re.compile(r"-?\d+(?:\.\d+)?")


def _quoted(rest: str) -> tuple[str, str]:
    """The quoted text at the end of a line, and what is before it."""
    rest = rest.replace("“", '"').replace("”", '"') if '"' not in rest else rest
    found = _QUOTED.search(rest)
    if not found:
        return "", rest
    try:
        text = json.loads(f'"{found[1]}"', strict=False)
    except ValueError:
        text = found[1]
    return text, rest[: found.start()]


def _target(rest: str) -> tuple[str, str]:
    """The name of what is pointed at, and the rest of the line with its numbers.

    ``{"label": "Save", "point_2d": [5, 6]} x2``, or the plainer ``5 6 x2 "Save"``.
    """
    found = _LABEL.search(rest)
    if not found:
        return _quoted(rest)
    name, _ = _quoted(f'"{found[1]}"')
    rest = rest[: found.start()] + rest[found.end():]
    return name, re.sub(r'"?(?:point_2d|to|from)"?\s*:', " ", rest)


def _points(rest: str, count: int, line: str) -> tuple[tuple[float, float], ...]:
    found = _NUMBER.findall(rest)[: count * 2]
    numbers = [float(n) for n in found]
    if found and all("." in n and 0 <= float(n) <= 1 for n in found):
        numbers = [n * GRID for n in numbers]  # it slipped into fractions
    if len(numbers) < count * 2:
        raise BadCommand(f"{line!r}: needs {count * 2} numbers")
    if any(not 0 <= n <= GRID for n in numbers):
        raise BadCommand(f"{line!r}: points go from 0 to {GRID}")
    return tuple(zip(numbers[::2], numbers[1::2]))


def parse(line: str) -> Command | None:
    """One line as a command. None for one with nothing in it."""
    line = line.strip().strip("`").strip()
    line = re.sub(r"^(?:[-*•]|\d+[.)])\s+", "", line)
    if not line or line in ("json", "text", "plaintext"):
        return None
    verb, _, rest = line.partition(" ")
    verb, rest = verb.lower().rstrip(":"), rest.strip()
    match verb:
        case "click" | "double" | "doubleclick" | "rightclick":
            label, rest = _target(rest)
            points = _points(rest, 1, line)
            # After the point: "right", "x2".
            tail = _NUMBER.sub("", rest, count=2).lower()
            count = re.search(r"x\s*([23])", rest.lower())
            return Command(
                "click", points, label,
                button="right" if verb == "rightclick" or "right" in tail else "middle" if "middle" in tail else "left",
                count=2 if verb.startswith("double") else int(count[1]) if count else 1,
            )
        case "tick" | "untick":
            label, rest = _target(rest)
            return Command("click", _points(rest, 1, line), label, want=verb == "tick")
        case "drag" | "go":
            label, rest = _target(rest)
            jumps = verb == "go" and re.search(r"[\]}]\s*(?:\+\s*)?jump\s*$", rest.lower())
            return Command(verb, _points(rest, 2, line), label, also="jump" if jumps else "")
        case "scroll":
            way = re.search(r"\b(up|down|left|right)\b", rest.lower())
            if way is None:
                raise BadCommand(f"{line!r}: say up, down, left or right")
            numbers = _NUMBER.findall(rest[: way.start()])
            points = _points(rest[: way.start()], 1, line) if len(numbers) >= 2 else ((GRID / 2, GRID / 2),)
            much = _NUMBER.search(rest[way.end():])
            far = NOTCH * max(1, min(20, round(float(much[0])) if much else 4))
            dx, dy = {"up": (0, -far), "down": (0, far), "left": (-far, 0), "right": (far, 0)}[way[1]]
            return Command("scroll", points, dx=dx, dy=dy)
        case "type" | "say" | "done" | "open" | "todo" | "goal" | "note":
            text, before = _quoted(rest)
            text = text if text or '"' in rest else rest
            if verb in ("type", "open", "say") and not text:
                raise BadCommand(f"{line!r}: nothing in quotes")
            if verb == "type" and before.strip():
                raise BadCommand(f'{line!r}: write type "text"; click the field first')
            return Command(verb, text=text)
        case "press":
            keys = rest.strip("\"' ").lower().replace(" ", "")
            if not keys:
                raise BadCommand(f"{line!r}: which key?")
            return Command("press", text=keys)
        case "wait":
            much = _NUMBER.search(rest)
            return Command("wait", ms=max(50, min(5000, int(float(much[0])) if much else 500)))
        case "hold":
            much = re.search(r"\d+(?:\.\d+)?\s*(?:ms)?\s*$", rest)
            names = rest[: much.start()] if much else rest
            if not names.strip():
                raise BadCommand(f"{line!r}: which control?")
            ms = int(float(_NUMBER.search(much[0])[0])) if much else 130
            return Command("hold", text=names.strip(" \"'").lower(), ms=max(50, min(10_000, ms)))
        case "ignore":
            return Command("ignore")
    raise BadCommand(f"{line[:60]!r} is not a command")


_SCROLL = {
    "down": r"(?:please )?(?:scroll|go|page) down(?: a (?:bit|little)(?: more)?| more)?|(?:请)?(?:往|向)下(?:滚动?|滑动?|翻)(?:一下|一点|一页)?|下一页",
    "up": r"(?:please )?(?:scroll|go|page) up(?: a (?:bit|little)(?: more)?| more)?|(?:请)?(?:往|向)上(?:滚动?|滑动?|翻)(?:一下|一点|一页)?|上一页",
}
_KEYS = {
    "ctrl+tab": r"next tab|下一个标签页?",
    "ctrl+shift+tab": r"previous tab|last tab|上一个标签页?",
    "cmd+t": r"(?:open )?(?:a )?new tab|(?:打开)?新(?:建)?标签页?",
    "cmd+=": r"zoom in|放大(?:一点)?",
    "cmd+-": r"zoom out|缩小(?:一点)?",
}
_OPEN = re.compile(r"(?:please )?open (?:the )?(?:app(?:lication)? )?([\w .\-]{2,30}?)(?: app)?|(?:请)?(?:帮我)?打开(?:一下)?([\w .\-]{2,20}?)(?:应用)?", re.I)


def instant(said: str) -> Command | None:
    """The command for a request that says exactly one simple thing.

    ``open`` is only a guess at an app's name: when the Mac has none by that
    name, the request goes to the model as if this had not been tried.
    """
    said = said.strip().strip(".。!！,，").strip().lower()
    for way, pattern in _SCROLL.items():
        if re.fullmatch(pattern, said):
            much = 3 if "bit" in said or "little" in said or "一点" in said else 6
            return parse(f"scroll {way} {much}")
    for keys, pattern in _KEYS.items():
        if re.fullmatch(pattern, said):
            return Command("press", text=keys)
    found = _OPEN.fullmatch(said)
    # "Open Notes and write…" is more than one thing.
    if found and not re.search(r"\b(?:and|then|in|to|with|for)\b|[然并]|里", said):
        return Command("open", text=(found[1] or found[2]).strip())
    return None
