"""Continuous listening: the client streams its microphone, the server finds the turns.

Silero VAD marks speech frame by frame. Enough speech starts a turn: the server says
`speech_started` (the client's cue to stop talking) and opens an STT utterance, fed from a
short pre-roll so the first syllable is not lost. When the speech pauses, Smart Turn
judges from the audio whether the speaker has finished; if so, or once the silence runs
long, the turn ends and its `final` text goes back.
"""
from __future__ import annotations

import asyncio
import collections
import dataclasses
import re
import time
from collections.abc import Callable
from typing import Protocol

import numpy as np
from starlette.websockets import WebSocket

from .engines import SttEngine, SttStream
from .protocol import STT_SAMPLE_RATE, detect_language, pcm16_to_float, split_language_tags, stt_context, stt_language
from .sockets import Outbox, messages

#: Silero's frame: 512 samples, 32 ms at 16 kHz.
FRAME = 512
FRAME_MS = 1000 * FRAME // STT_SAMPLE_RATE


class Vad(Protocol):
    def __call__(self, frame: np.ndarray) -> float:
        """Probability that this 32 ms frame is speech. Stateful: one per listening socket."""


class TurnDetector(Protocol):
    def complete(self, audio: np.ndarray) -> float:
        """Probability that the speaker has finished, from the turn's audio so far. Thread-safe."""


class SileroVad:
    """Silero VAD v6 through ONNX Runtime with numpy alone.

    silero_vad's own wrapper does its bookkeeping in torch on the calling thread, and that
    slowed the STT's torch threads enough to triple the time to finalize a turn (130 -> 410 ms)."""

    _CONTEXT = 64  # samples of the previous frame the model sees

    def __init__(self) -> None:
        import importlib.resources

        import onnxruntime as ort
        so = ort.SessionOptions()
        so.intra_op_num_threads = so.inter_op_num_threads = 1
        path = importlib.resources.files("silero_vad") / "data" / "silero_vad.onnx"
        self._session = ort.InferenceSession(str(path), so, providers=["CPUExecutionProvider"])
        self._state = np.zeros((2, 1, 128), np.float32)
        self._context = np.zeros((1, self._CONTEXT), np.float32)
        self._sr = np.array(STT_SAMPLE_RATE, dtype=np.int64)

    def __call__(self, frame: np.ndarray) -> float:
        x = np.concatenate([self._context, frame.reshape(1, -1).astype(np.float32)], axis=1)
        out, self._state = self._session.run(None, {"input": x, "state": self._state, "sr": self._sr})
        self._context = x[:, -self._CONTEXT:]
        return float(out.ravel()[0])


class SmartTurn:
    """pipecat-ai's Smart Turn v3.2 (Whisper Tiny encoder + classifier, int8 ONNX, CPU)."""

    def __init__(self, threads: int = 2) -> None:
        import onnxruntime as ort
        from huggingface_hub import hf_hub_download
        from transformers import WhisperFeatureExtractor
        so = ort.SessionOptions()
        so.intra_op_num_threads, so.inter_op_num_threads = threads, 1
        path = hf_hub_download("pipecat-ai/smart-turn-v3", "smart-turn-v3.2-cpu.onnx")
        self._session = ort.InferenceSession(path, so, providers=["CPUExecutionProvider"])
        self._features = WhisperFeatureExtractor(chunk_length=8)

    def complete(self, audio: np.ndarray) -> float:
        n = 8 * STT_SAMPLE_RATE
        f = self._features(audio[-n:], sampling_rate=STT_SAMPLE_RATE, return_tensors="np", padding="max_length",
                           max_length=n, truncation=True, do_normalize=True).input_features.astype(np.float32)
        return float(np.ravel(self._session.run(None, {"input_features": f})[0])[0])


#: A transcript ending like this is mid-sentence, whatever the pause sounds like.
_TRAILING = re.compile(r"(?:[,，、;；:：-]|\b(?:and|but|or|so|because|if|then|that|the|a|an|to|of|with|for|"
                       r"um|uh|like|however|when|while|although|since|unless|which|who|where|whether)|然后|但是|因为|所以|而且|还有|就是|如果|那个|这个|嗯)\s*$", re.IGNORECASE)


def sounds_unfinished(text: str) -> bool:
    """True when the words so far stop on a comma or a word that needs more after it."""
    return bool(_TRAILING.search(text.strip()))


@dataclasses.dataclass
class ListenSettings:
    start_ms: int = 160         # speech this long starts a turn
    stop_ms: int = 300          # a pause this long asks Smart Turn whether the turn is over (200 split
                                # read speech at 15 turns for 10 sentences, 300 at 13, 400 at 12)
    hold_ms: int = 900          # how long a pause must be when the words so far sound unfinished
    max_silence_ms: int = 2000  # a pause this long ends the turn whatever Smart Turn says
    preroll_ms: int = 320       # audio from before the turn started that the STT still gets
    vad_threshold: float = 0.5
    turn_threshold: float = 0.5

    @classmethod
    def from_message(cls, data: dict) -> ListenSettings:
        s = cls()
        for f in dataclasses.fields(cls):
            if f.name in data:
                v = data[f.name]
                if not isinstance(v, (int, float)) or isinstance(v, bool):
                    raise ValueError(f"{f.name} must be a number")
                setattr(s, f.name, type(getattr(s, f.name))(v))
        if not (0 < s.start_ms <= 2000 and 0 < s.stop_ms <= s.hold_ms <= s.max_silence_ms <= 10000
                and 0 <= s.preroll_ms <= 2000):
            raise ValueError("need 0 < start_ms <= 2000, 0 < stop_ms <= hold_ms <= max_silence_ms <= 10000, "
                             "preroll_ms <= 2000")
        if not (0 < s.vad_threshold < 1 and 0 < s.turn_threshold < 1):
            raise ValueError("thresholds must be between 0 and 1")
        return s


@dataclasses.dataclass
class _Turn:
    n: int
    stream: SttStream
    audio: list[np.ndarray]
    silence_ms: int = 0
    speech_epoch: int = 0  # bumped by each new speech frame; a stale Smart Turn verdict is ignored
    judged_epoch: int = -1
    text: str = ""          # the transcript so far
    held: float | None = None  # Smart Turn said done but the words did not: its probability


class ListenSession:
    def __init__(self, ws: WebSocket, stt: SttEngine, vad_factory: Callable[[], Vad], turn: TurnDetector):
        self.ws, self.stt, self.vad_factory, self.detector = ws, stt, vad_factory, turn
        self.out = Outbox(ws)
        self.vad: Vad | None = None
        self.settings = ListenSettings()
        self.language = "auto"
        self.context = ""  # what the conversation is about, for the next turn's STT
        self.pending = np.zeros(0, np.float32)
        self.preroll: collections.deque[np.ndarray] = collections.deque()
        self.speech_run_ms = 0
        self.turn: _Turn | None = None
        self.turns = 0
        self.tasks: set[asyncio.Task] = set()

    async def run(self) -> None:
        try:
            async for kind, data in messages(self.ws):
                if kind == "bytes":
                    if self.vad is None:
                        self.out.put({"type": "error", "message": "audio before start"})
                    else:
                        self._audio(pcm16_to_float(data))
                elif kind == "bad":
                    self.out.put({"type": "error", "message": "messages must be JSON objects"})
                elif data.get("type") == "start":
                    self._start(data)
                elif data.get("type") == "context":
                    try:
                        self.context = stt_context(data.get("text"))
                    except ValueError as e:
                        self.out.put({"type": "error", "message": str(e)})
                elif data.get("type") == "flush":
                    if self.turn:
                        self._end_turn("client")
                elif data.get("type") == "stop":
                    self._drop_turn()
                    self.vad = None
                    self.out.put({"type": "stopped"})
                else:
                    self.out.put({"type": "error", "message": f"unknown message type {data.get('type')!r}"})
        finally:
            self._drop_turn()
            for t in list(self.tasks):
                t.cancel()
            await self.out.close()

    def _start(self, data: dict) -> None:
        try:
            language, settings = stt_language(data.get("language")), ListenSettings.from_message(data)
            context = stt_context(data.get("context"))
        except ValueError as e:
            self.out.put({"type": "error", "message": str(e)})
            return
        self._drop_turn()
        self.language, self.settings, self.context = language, settings, context
        self.vad = self.vad_factory()
        self.pending = np.zeros(0, np.float32)
        self.preroll = collections.deque(maxlen=max(1, settings.preroll_ms // FRAME_MS))
        self.speech_run_ms = 0
        self.out.put({"type": "ready", "language": data.get("language") or "auto",
                      "context": True,  # `context` messages are understood
                      "settings": dataclasses.asdict(settings)})

    # ---- audio, frame by frame
    def _audio(self, samples: np.ndarray) -> None:
        self.pending = np.concatenate([self.pending, samples])
        while len(self.pending) >= FRAME:
            frame, self.pending = self.pending[:FRAME], self.pending[FRAME:]
            self._frame(frame)
            if self.vad is None:
                return

    def _frame(self, frame: np.ndarray) -> None:
        s = self.settings
        speech = self.vad(frame) >= s.vad_threshold
        t = self.turn
        if t is None:
            self.preroll.append(frame)
            self.speech_run_ms = self.speech_run_ms + FRAME_MS if speech else 0
            if self.speech_run_ms >= s.start_ms:
                self._start_turn()
            return
        t.stream.feed(frame)
        t.audio.append(frame)
        if speech:
            t.silence_ms = 0
            t.speech_epoch += 1
            t.held = None
            return
        t.silence_ms += FRAME_MS
        if t.silence_ms >= s.max_silence_ms:
            self._end_turn("silence")
        elif t.held is not None and t.silence_ms >= s.hold_ms:
            self._end_turn("smart_turn_held", t.held)
        elif t.silence_ms >= s.stop_ms and t.judged_epoch != t.speech_epoch:
            t.judged_epoch = t.speech_epoch
            self._spawn(self._judge(t, t.speech_epoch, np.concatenate(t.audio)))

    # ---- turns
    def _start_turn(self) -> None:
        self.turns += 1
        n, loop, last = self.turns, asyncio.get_running_loop(), [""]

        def on_text(text: str) -> None:
            clean = split_language_tags(text)[0]
            if clean and clean != last[0]:
                last[0] = clean
                loop.call_soon_threadsafe(self._partial, n, clean)

        stream = self.stt.open(self.language, on_text, self.context)
        audio = list(self.preroll)
        for f in audio:
            stream.feed(f)
        self.preroll.clear()
        self.speech_run_ms = 0
        self.turn = _Turn(n, stream, audio)
        self.out.put({"type": "speech_started", "turn": n})

    def _partial(self, n: int, text: str) -> None:
        if self.turn is not None and self.turn.n == n:
            self.turn.text = text
        self.out.put({"type": "partial", "turn": n, "text": text})

    async def _judge(self, t: _Turn, epoch: int, audio: np.ndarray) -> None:
        p = await asyncio.to_thread(self.detector.complete, audio)
        if self.turn is not t or t.speech_epoch != epoch or p < self.settings.turn_threshold:
            return
        if sounds_unfinished(t.text):
            t.held = p  # _frame ends it at hold_ms unless speech comes back
        else:
            self._end_turn("smart_turn", p)

    def _end_turn(self, reason: str, p: float | None = None) -> None:
        t, self.turn = self.turn, None
        if t is not None:
            self._spawn(self._finalize(t, reason, p))

    async def _finalize(self, t: _Turn, reason: str, p: float | None) -> None:
        audio_ms = len(t.audio) * FRAME_MS
        t0 = time.perf_counter()
        try:
            raw = await asyncio.to_thread(t.stream.finish)
        except Exception as e:  # noqa: BLE001
            self.out.put({"type": "error", "turn": t.n, "message": f"transcription failed: {e}"})
            return
        text, tagged = split_language_tags(raw)
        if not text:
            self.out.put({"type": "discarded", "turn": t.n, "reason": "no words", "audio_ms": audio_ms})
            return
        pinned = None if self.language == "auto" else self.language[:2]
        msg = {"type": "final", "turn": t.n, "text": text, "language": pinned or tagged or detect_language(text),
               "audio_ms": audio_ms, "ended_by": reason, "finalize_ms": round(1000 * (time.perf_counter() - t0))}
        if p is not None:
            msg["turn_probability"] = round(p, 3)
        if getattr(t.stream, "backlog_ms", None) is not None:
            msg["stt_backlog_ms"] = t.stream.backlog_ms
        self.out.put(msg)

    def _drop_turn(self) -> None:
        t, self.turn = self.turn, None
        if t is not None:
            t.stream.cancel()
            self.out.put({"type": "discarded", "turn": t.n, "reason": "stopped"})

    def _spawn(self, coro) -> None:
        task = asyncio.create_task(coro)
        self.tasks.add(task)
        task.add_done_callback(self.tasks.discard)
