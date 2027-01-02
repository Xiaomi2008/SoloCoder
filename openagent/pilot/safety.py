"""What pilot mode asks about first, and what it never does.

These rules look at the control under the point and the app in front, as macOS reports
them, besides what the model calls its target: a model can be wrong about a button, or
talked into one by a page. They hold in every approval mode, "allow all" included,
because each is about something that cannot be taken back.
"""

from __future__ import annotations

import re
from dataclasses import dataclass
from typing import Any, Literal

from .commands import Command


@dataclass(frozen=True)
class Verdict:
    kind: Literal["go", "ask", "never"]
    why: str = ""


GO = Verdict("go")

_EN = (
    r"send|post|publish|tweet|reply all|submit|delete|remove|erase|discard|empty trash|empty bin|move to (?:trash|bin)|"
    r"buy|pay|purchase|order now|place (?:your )?order|check ?out|subscribe|donate|transfer|confirm (?:payment|order|purchase)|"
    r"uninstall|format|reset|factory|sign out|log ?out|shut down|restart|unsubscribe|block|accept (?:and|all)|agree|authori[sz]e|allow|grant"
)
_ZH = "发送|发布|发表|提交|删除|移除|抹掉|清空|清倒|废纸篓|购买|支付|付款|下单|结算|订阅|转账|捐款|卸载|格式化|还原|退出登录|注销|关机|重新启动|退订|拉黑|同意|授权|允许"
_FINAL = re.compile(rf"(?<![a-z])(?:{_EN})(?![a-z])|{_ZH}", re.I)
#: Rows of a list and plain words are what they name, not what they do.
_INERT = {"AXStaticText", "AXRow", "AXCell", "AXOutline", "AXTable", "AXList", "AXTextField", "AXTextArea", "AXImage", "AXHeading", "AXMenuBarItem"}
#: A link longer than this is a headline or a title, not an action.
_ACTION_WORDS = 30

_CHAT = re.compile(
    r"MobileSMS|WeChat|xinWeChat|WhatsApp|Telegram|slack|discord|teams|lark|feishu|DingTalk|\bqq\b|signal|messenger|\bline\b|skype", re.I
)
_CHAT_PAGE = re.compile(r"whatsapp|messenger|slack|discord|telegram|microsoft teams|google chat|微信|飞书|钉钉", re.I)
_PAYING_PAGE = re.compile(r"check ?out|payment|place (?:your )?order|billing|支付|付款|结算|收银台|确认订单", re.I)
_TERMINAL = re.compile(r"com\.apple\.Terminal|iterm2|ghostty|warp|kitty|alacritty|wezterm|hyper", re.I)
#: macOS asking the person, and the person only.
_SYSTEM = re.compile(
    r"SecurityAgent|coreauth|UserNotificationCenter|universalAccessAuthWarn|loginwindow|CoreServicesUIAgent|LocalAuthentication|KeychainAccess|com\.apple\.Passwords|tccd", re.I
)
_PRIVACY = re.compile(r"privacy|security|passwords|touch id|隐私|安全性|密码", re.I)
_KEYS = {
    "cmd+q": "This quits the app.",
    "cmd+shift+q": "This logs you out.",
    "cmd+option+shift+q": "This logs you out at once.",
    "cmd+delete": "This can move things to the Trash.",
    "cmd+backspace": "This can move things to the Trash.",
    "cmd+option+delete": "This deletes at once.",
    "cmd+shift+delete": "This empties the Trash.",
    "cmd+shift+backspace": "This empties the Trash.",
    "cmd+shift+d": "In Mail this sends the message.",
    "cmd+return": "In many apps this sends.",
    "cmd+enter": "In many apps this sends.",
}


def _in(front: dict[str, Any]) -> str:
    return f"{front.get('app', '')} {front.get('bundle', '')}"


def check(
    command: Command, *, element: dict[str, Any], window: dict[str, Any], front: dict[str, Any], host_pid: int | None
) -> Verdict:
    """``element``: under the point, or for keys the one that has the keyboard."""
    if not command.acts or command.verb in ("scroll",):
        return GO
    where = window if command.verb in ("click", "drag") else front
    if host_pid is not None and where.get("pid") == host_pid:
        return Verdict("never", "That is SoloCoder's own window, where the person answers you. Leave it alone.")
    if _SYSTEM.search(f"{where.get('app', '')} {where.get('bundle', '')}"):
        return Verdict("never", "macOS is asking the person there. Tell them, and stop.")
    if "systempreferences" in str(where.get("bundle", "")).lower() and _PRIVACY.search(str(where.get("title", ""))):
        return Verdict("never", "Privacy and security settings are for the person to change. Tell them where, and stop.")

    if command.verb == "click":
        label, role = str(element.get("label") or ""), element.get("role") or ""
        inert = role in _INERT
        inert = inert or role == "AXLink" and len(label) > _ACTION_WORDS
        named = _FINAL.search(label) if label and not inert else None
        # Many apps and most web pages do not name their controls: then the model's word counts.
        meant = _FINAL.search(command.text) if not inert or not label else None
        if found := named or meant:
            shown = label if named else command.text
            return Verdict("ask", f'This is "{shown[:80]}", which may not be undone ({found[0].lower()}).')
        return GO
    if command.verb == "drag" and re.search(r"trash|bin|废纸篓", command.text, re.I):
        return Verdict("ask", "This moves something to the Trash.")
    if command.verb in ("type", "press") and element.get("secure"):
        return Verdict("never", "A password field has the keyboard. The person types passwords, never you.")
    enters = command.verb == "type" and "\n" in command.text or command.verb == "press" and command.text in ("return", "enter")
    if (enters or command.verb == "type") and _TERMINAL.search(_in(front)):
        # Often the wrong window, too: another agent's prompt, or a server's.
        return Verdict("ask", "This runs a command in the terminal." if enters else "This types into the terminal.")
    if enters and (_CHAT.search(_in(front)) or _CHAT_PAGE.search(str(front.get("title", "")))):
        return Verdict("ask", "This may send the message.")
    if enters and _PAYING_PAGE.search(str(front.get("title", ""))):
        return Verdict("ask", "This may place an order or pay.")
    if command.verb == "press" and (why := _KEYS.get(_tidy(command.text))):
        return Verdict("ask", why)
    return GO


def _tidy(keys: str) -> str:
    """The same shortcut always written the same way."""
    names = {"command": "cmd", "meta": "cmd", "alt": "option", "opt": "option", "control": "ctrl"}
    *mods, key = [names.get(k, k) for k in keys.split("+")]
    return "+".join([m for m in ("cmd", "ctrl", "option", "shift") if m in mods] + [key])
