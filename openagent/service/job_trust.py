"""What "Approve for this job" and Auto-approve on a paired phone cover, and what not.

They cover edits to files and shell commands. In a job approved by itself, commands that are hard
to take back, reach beyond this Mac, or change the system are still asked about (``asked_anyway``).
Auto-approve is meant to be like the Mac app's own "allow all", so it stops only for the few that
could lose a great deal at once (``asked_in_auto``).
That is a net and not a wall: a command can be written, or put in a script, so that
nothing here knows it. The person is told so. Whatever is not known is asked about,
and a word matched by mistake only costs a tap.
"""

from __future__ import annotations

import re
from typing import Any

#: The tools it covers. A tool added later is asked about until listed.
COVERED = frozenset({"write", "edit", "notebook_edit", "git_commit", "bash", "bash_background", "kill_shell"})


def _words(*names: str) -> str:
    """Any of the commands, as a word of its own: ``/bin/rm``, not ``--rm`` or ``rm.py``."""
    return r"(?<![\w.\-])(?:" + "|".join(names) + r")(?![\w\-]|\.\w)"


_GIT = r"(?<![\w.\-])git\b[^|;&\n]*?\s"

#: Reason shown on the phone, and what it is seen by. Case is ignored, as the
#: Mac's file system does: ``RM`` is ``rm``.
_ASKED: tuple[tuple[str, str], ...] = (
    ("it can delete files", _words("rm", "rmdir", "unlink", "srm", "shred", "trash", "truncate")),
    ("it can delete files", r"\s-delete\b|\brmtree\b|\bos\.(?:remove|unlink|rmdir)\b|\b(?:unlink|rm|rmdir)(?:Sync)?\s*\(|\.unlink\b"),
    ("it can erase a disk", _words("dd", r"mkfs\S*", r"newfs\S*", "diskutil")),
    ("it runs as administrator", _words("sudo", "doas", "su")),
    ("it changes the system", _words(
        "launchctl", "crontab", "osascript", "defaults", "security", "shutdown", "reboot", "halt",
        "killall", "pkill", "docker", "podman", "systemsetup", "networksetup", "csrutil", "chown", "chflags")),
    ("it publishes or changes the shared repository", _GIT + r"(?:push|send-email|remote|config|submodule)\b"),
    ("it can lose work kept by git",
     _GIT + r"(?:clean|restore|rebase|filter-branch|filter-repo|reflog|gc|checkout|switch|stash|worktree)\b"
     r"|" + _GIT + r"reset\b[^|;&\n]*--(?:hard|merge|keep)|" + _GIT + r"(?:branch|tag)\b[^|;&\n]*\s(?:-\w*d|--delete|-\w*f|--force)"),
    ("it reaches another computer", _words(
        "gh", "hub", "glab", "curl", "wget", "ssh", "scp", "sftp", "ftp", "rsync", "nc", "ncat", "netcat", "telnet",
        "aws", "gcloud", "az", "kubectl", "terraform", "vercel", "netlify", "wrangler", "firebase", "heroku", "flyctl")),
    ("it installs or publishes software", _words("brew", "port", "mas", "apt", "apt-get", "conda", "mamba", "gem", "pipx", "uvx", "npx", "bunx", "twine")),
    ("it installs or publishes software",
     r"\b(?:npm|pnpm|yarn|bun|pip[\d.]*|uv|cargo|go|poetry|pdm|hatch|composer|bundle|deno)\b[^|;&\n]*?\s"
     r"(?:i|ci|install|uninstall|add|remove|rm|update|upgrade|sync|get|publish|unpublish|push|login|prune|rmi|tool|dlx|exec|x|create|init)\b"),
    ("it installs or publishes software", r"^\s*(?:pnpm|yarn|bun)\s*$|[;&|]\s*yarn\s*(?:$|[;&|])|/dev/tcp/|\binstaller\s+-pkg"),
    ("it touches passwords or keys", r"\.ssh\b|\.aws\b|\.gnupg\b|\.netrc\b|\.openagent\b|\.env\b|\bkeychains?\b|\bsecrets?\b|\bid_(?:rsa|ed25519)\b"),
    ("what it runs is not plain to see",
     _words("eval") + r"|\bbase64\b|\bxxd\b|\$'|\|\s*(?:\S*/)?(?:env\s+)?(?:ba|z|da|k|c|fi)?sh\b|\|\s*(?:\S*/)?(?:python[\d.]*|perl|ruby|node|osascript)\b"
     r"|(?:ba|z|da|k)?sh\s+<\(|(?:^|[;&|(]\s*|`)\$[\w{(]"),
)
_RULES = tuple((why, re.compile(pattern, re.IGNORECASE | re.MULTILINE)) for why, pattern in _ASKED)


#: Where a command starts: a line, after ``;`` or ``&&``, in quotes given to ``ssh``, after ``do``.
_START = r"(?:^|[;&|({`'\"]|\b(?:then|do|else|xargs|exec|nohup|time|env|command)\s)\s*(?:\w+=\S*\s+)*(?:/\S*/)?"
_RM = re.compile(_START + r"rm\s+([^;&|\n]*)", re.IGNORECASE | re.MULTILINE)
#: A disk, a home, or a folder up to a whole project in one: ``~/Projects/app``, not ``~/Projects/app/build``.
_BROAD = re.compile(
    r"|\.{1,2}(?:/\.\.)*|(?:~|\$HOME)(?:/[^/]+){0,2}|/(?:Users|home|Volumes)(?:/[^/]+){0,3}|/(?!tmp$)[^/]+|/private/[^/]+|(?:.*/)?\.git|\$\w+",
    re.IGNORECASE,
)


def _deletes_broadly(command: str) -> bool:
    for found in _RM.finditer(command):
        # Quotes may hold spaces, and may be cut off where the command is one for ``ssh``.
        words = [w.replace('"', "").replace("'", "") for w in re.findall(r"(?:\"[^\"]*\"|'[^']*'|\\.|[^\s\"']|[\"'])+", found[1])]
        if not any(re.fullmatch(r"-\w*r\w*|--recursive", w, re.IGNORECASE) for w in words):
            continue
        for word in words:
            # ``build/*`` is what is in build, and ``*`` what is here.
            path = re.sub(r"\$\{(\w+)\}", r"$\1", word)
            path = re.sub(r"^\./(?=.)", "", re.sub(r"(?:/|/?\*)+$", "", path))
            if word and not word.startswith("-") and _BROAD.fullmatch(path):
                return True
    return False


_ASKED_IN_AUTO: tuple[tuple[str, str], ...] = (
    ("it runs as administrator", _START + r"(?:sudo|doas)\s"),
    ("it can erase a disk", _START + r"(?:mkfs|newfs|diskutil\s+(?:\w+\s+)?(?:erase|partition|delete|zero|secureErase))|\bof=/dev/r?disk"),
    ("it overwrites or deletes what is on the shared repository",
     _GIT + r"push\b[^|;&\n]*\s(?:-\w*[fd]\b|--force|--delete|--mirror|\+\S|:\S)|" + _START + r"gh\s+(?:repo|release)\s+delete\b"),
    ("it turns the computer off", _START + r"(?:shutdown|reboot|halt)(?=\s+[-+\d]|\s+now|\s*(?:$|[;&|)'\"]))"),
    ("it touches SoloCoder's own keys or pairing", r"\.openagent/(?:secrets|remote\.json)"),
)
_AUTO_RULES = tuple((why, re.compile(pattern, re.IGNORECASE | re.MULTILINE)) for why, pattern in _ASKED_IN_AUTO)


def asked_in_auto(tool: str, arguments: dict[str, Any]) -> str | None:
    """Why this call is asked about even with Auto-approve on, or None."""
    if tool not in COVERED | {"awk", "sed"}:
        return "it is not an edit or a command"
    if tool not in ("bash", "bash_background"):
        return None
    command = str(arguments.get("command") or "").replace("\\\n", "")
    if _deletes_broadly(command):
        return "it can delete a whole folder of work"
    return next((why for why, rule in _AUTO_RULES if rule.search(command)), None)


def asked_anyway(tool: str, arguments: dict[str, Any]) -> str | None:
    """Why this call is asked about even in a job approved as a whole, or None."""
    if tool not in COVERED:
        return "it is not an edit or a command"
    if tool not in ("bash", "bash_background"):
        return None
    command = arguments.get("command")
    if not isinstance(command, str) or not command.strip():
        return "what it runs is not plain to see"
    # A line carried on, and r''m or r\m, are what the shell makes of them.
    joined = command.replace("\\\n", "")
    for text in {joined, re.sub(r"[\"'\\]", "", joined)}:
        for why, rule in _RULES:
            if rule.search(text):
                return why
    return None
