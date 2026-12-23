"""Wire format helpers shared by the server and its clients: audio, languages, limits."""
from __future__ import annotations

import re

import numpy as np

#: Speech-to-text input: 16-bit little-endian mono PCM at this rate.
STT_SAMPLE_RATE = 16000
#: The longest text one `speak` message may carry.
MAX_SPEAK_CHARS = 2000

#: The most conversation an STT model is given as context: the end of it is kept.
MAX_CONTEXT_CHARS = 1000

#: What a client may ask for -> what the STT model is conditioned on.
STT_LANGUAGES = {"auto": "auto", "en": "en-US", "zh": "zh-CN"}
#: A reply's language -> the name Qwen3-TTS takes.
TTS_LANGUAGES = {"en": "English", "zh": "Chinese"}

_CJK = re.compile(r"[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]")
_LATIN_WORD = re.compile(r"[A-Za-z]+")
_LANG_TAG = re.compile(r"\s*<([a-z]{2})(?:-[A-Za-z]{2})?>\s*")


def detect_language(text: str) -> str:
    """`zh` when Chinese characters outnumber Latin words, else `en`.

    Chinese speech about code is full of English terms ("我改了 server.py"), so one
    English word must not flip a Chinese sentence.
    """
    cjk = len(_CJK.findall(text))
    return "zh" if cjk and cjk >= len(_LATIN_WORD.findall(text)) else "en"


def split_language_tags(text: str) -> tuple[str, str | None]:
    """Remove `<zh-CN>`-style tags the STT model may append; return the text and the last tag's language."""
    tags = _LANG_TAG.findall(text)
    return _LANG_TAG.sub(" ", text).strip(), (tags[-1] if tags else None)


def stt_language(requested: str | None) -> str:
    """The STT model's language for a client's `auto`, `en` or `zh`."""
    key = (requested or "auto").lower()
    if key not in STT_LANGUAGES:
        raise ValueError(f"language must be one of {sorted(STT_LANGUAGES)}, not {requested!r}")
    return STT_LANGUAGES[key]


def stt_context(text: object) -> str:
    """What a client sent as context, cut to size."""
    if text is None:
        return ""
    if not isinstance(text, str):
        raise ValueError("context must be text")
    return text.strip()[-MAX_CONTEXT_CHARS:]


def tts_language(requested: str | None, text: str) -> str:
    """Qwen3-TTS's language name for a `speak`: the one asked for, or the text's own when `auto`."""
    key = (requested or "auto").lower()
    if key == "auto":
        key = detect_language(text)
    if key not in TTS_LANGUAGES:
        raise ValueError(f"language must be auto, en or zh, not {requested!r}")
    return TTS_LANGUAGES[key]


def pcm16_to_float(data: bytes) -> np.ndarray:
    """16-bit little-endian PCM -> float32 in [-1, 1]. A trailing odd byte is dropped."""
    n = len(data) // 2
    return np.frombuffer(data[: 2 * n], dtype="<i2").astype(np.float32) / 32768.0


def float_to_pcm16(samples: np.ndarray) -> bytes:
    """float audio in [-1, 1] -> 16-bit little-endian PCM, clipped."""
    x = np.clip(np.asarray(samples, dtype=np.float32).ravel(), -1.0, 1.0)
    return (x * 32767.0).round().astype("<i2").tobytes()
