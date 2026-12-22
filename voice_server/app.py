"""The speech server's HTTP and WebSocket routes. Protocol: voice_server/README.md."""
from __future__ import annotations

import asyncio
import contextlib
import hmac
import json
import threading
import time
from typing import Any

from starlette.applications import Starlette
from starlette.requests import HTTPConnection, Request
from starlette.responses import JSONResponse
from starlette.routing import Route, WebSocketRoute
from starlette.websockets import WebSocket, WebSocketDisconnect

from .engines import SttEngine, TtsEngine
from .protocol import (MAX_SPEAK_CHARS, STT_SAMPLE_RATE, detect_language, float_to_pcm16, pcm16_to_float,
                       split_language_tags, stt_language, tts_language)

#: WebSocket close code for a missing or wrong API key (policy violation).
CLOSE_UNAUTHORIZED = 1008


def create_app(stt: SttEngine, tts: TtsEngine, api_key: str | None) -> Starlette:
    def authorized(conn: HTTPConnection) -> bool:
        if not api_key:
            return True
        header = conn.headers.get("authorization", "")
        return hmac.compare_digest(header.encode(), f"Bearer {api_key}".encode())

    async def healthz(_: Request) -> JSONResponse:
        return JSONResponse({"ok": True})

    async def status(request: Request) -> JSONResponse:
        if not authorized(request):
            return JSONResponse({"error": "unauthorized"}, status_code=401)
        return JSONResponse({
            "stt": {"model": stt.model, "device": stt.device, "latency_ms": stt.latency_ms,
                    "sample_rate": STT_SAMPLE_RATE, "languages": ["auto", "en", "zh"]},
            "tts": {"model": tts.model, "device": tts.device, "sample_rate": tts.sample_rate,
                    "voices": tts.voices, "languages": ["auto", "en", "zh"]},
        })

    async def stt_socket(ws: WebSocket) -> None:
        if not authorized(ws):
            await ws.close(code=CLOSE_UNAUTHORIZED)
            return
        await ws.accept()
        await SttSession(ws, stt).run()

    async def tts_socket(ws: WebSocket) -> None:
        if not authorized(ws):
            await ws.close(code=CLOSE_UNAUTHORIZED)
            return
        await ws.accept()
        await TtsSession(ws, tts).run()

    return Starlette(routes=[
        Route("/healthz", healthz),
        Route("/v1/status", status),
        WebSocketRoute("/v1/stt", stt_socket),
        WebSocketRoute("/v1/tts", tts_socket),
    ])


class _Outbox:
    """Every message a socket sends goes through one task, so worker threads' partials,
    replies and audio leave in the order they were queued."""

    def __init__(self, ws: WebSocket):
        self.ws = ws
        self.queue: asyncio.Queue[Any] = asyncio.Queue()
        self.task = asyncio.create_task(self._send())

    def put(self, item: dict | bytes) -> None:
        self.queue.put_nowait(item)

    async def _send(self) -> None:
        with contextlib.suppress(WebSocketDisconnect, RuntimeError):
            while True:
                item = await self.queue.get()
                if isinstance(item, bytes):
                    await self.ws.send_bytes(item)
                else:
                    await self.ws.send_text(json.dumps(item, ensure_ascii=False))

    async def close(self) -> None:
        while not self.queue.empty() and not self.task.done():
            await asyncio.sleep(0.005)
        self.task.cancel()
        with contextlib.suppress(asyncio.CancelledError):
            await self.task


async def _messages(ws: WebSocket):
    """Yield ("bytes", data) or ("json", dict) until the client goes; bad JSON yields ("bad", text)."""
    while True:
        msg = await ws.receive()
        if msg["type"] == "websocket.disconnect":
            return
        if msg.get("bytes") is not None:
            yield "bytes", msg["bytes"]
        elif msg.get("text") is not None:
            try:
                data = json.loads(msg["text"])
                yield ("json", data) if isinstance(data, dict) else ("bad", msg["text"])
            except json.JSONDecodeError:
                yield "bad", msg["text"]


class SttSession:
    def __init__(self, ws: WebSocket, engine: SttEngine):
        self.ws, self.engine = ws, engine
        self.out = _Outbox(ws)
        self.stream = None
        self.samples = 0
        self.pinned: str | None = None  # "en" or "zh" when the client chose the language

    async def run(self) -> None:
        loop = asyncio.get_running_loop()
        try:
            async for kind, data in _messages(self.ws):
                if kind == "bytes":
                    if self.stream is None:
                        self.out.put({"type": "error", "message": "audio before start"})
                        continue
                    samples = pcm16_to_float(data)
                    self.samples += len(samples)
                    self.stream.feed(samples)
                elif kind == "bad":
                    self.out.put({"type": "error", "message": "messages must be JSON objects"})
                elif data.get("type") == "start":
                    self._drop()
                    try:
                        language = stt_language(data.get("language"))
                    except ValueError as e:
                        self.out.put({"type": "error", "message": str(e)})
                        continue
                    last = [""]

                    def on_text(text: str, last=last) -> None:
                        clean = split_language_tags(text)[0]
                        if clean and clean != last[0]:
                            last[0] = clean
                            loop.call_soon_threadsafe(self.out.put, {"type": "partial", "text": clean})

                    self.samples = 0
                    self.pinned = None if language == "auto" else (data.get("language") or "").lower()
                    self.stream = self.engine.open(language, on_text)
                    self.out.put({"type": "ready", "language": data.get("language") or "auto"})
                elif data.get("type") == "end":
                    if self.stream is None:
                        self.out.put({"type": "error", "message": "end without start"})
                        continue
                    stream, audio_ms = self.stream, 1000 * self.samples // STT_SAMPLE_RATE
                    self.stream = None
                    t0 = time.perf_counter()
                    try:
                        raw = await asyncio.to_thread(stream.finish)
                    except Exception as e:  # noqa: BLE001 - a failed utterance must not end the socket
                        self.out.put({"type": "error", "message": f"transcription failed: {e}"})
                        continue
                    text, tagged = split_language_tags(raw)
                    self.out.put({"type": "final", "text": text, "language": self.pinned or tagged or detect_language(text),
                                  "audio_ms": audio_ms, "finalize_ms": round(1000 * (time.perf_counter() - t0))})
                elif data.get("type") == "cancel":
                    self._drop()
                    self.out.put({"type": "cancelled"})
                else:
                    self.out.put({"type": "error", "message": f"unknown message type {data.get('type')!r}"})
        finally:
            self._drop()
            await self.out.close()

    def _drop(self) -> None:
        if self.stream is not None:
            self.stream.cancel()
            self.stream = None


class TtsSession:
    def __init__(self, ws: WebSocket, engine: TtsEngine):
        self.ws, self.engine = ws, engine
        self.out = _Outbox(ws)
        self.jobs: asyncio.Queue[dict] = asyncio.Queue()
        self.current: tuple[str, threading.Event] | None = None

    async def run(self) -> None:
        worker = asyncio.create_task(self._work())
        try:
            async for kind, data in _messages(self.ws):
                if kind != "json":
                    self.out.put({"type": "error", "message": "send JSON messages; audio goes the other way"})
                elif data.get("type") == "speak":
                    job = self._validate(data)
                    if job:
                        self.jobs.put_nowait(job)
                elif data.get("type") == "cancel":
                    self._cancel()
                else:
                    self.out.put({"type": "error", "message": f"unknown message type {data.get('type')!r}"})
        finally:
            self._cancel(quiet=True)
            worker.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await worker
            await self.out.close()

    def _validate(self, data: dict) -> dict | None:
        job_id = str(data.get("id") or "")
        text = str(data.get("text") or "").strip()
        voice = str(data.get("voice") or self.engine.voices[0])
        problem = None
        if not job_id:
            problem = "speak needs an id"
        elif not text:
            problem = "nothing to say"
        elif len(text) > MAX_SPEAK_CHARS:
            problem = f"text over {MAX_SPEAK_CHARS} characters: send it a sentence at a time"
        elif voice not in self.engine.voices:
            problem = f"unknown voice {voice!r}; voices: {', '.join(self.engine.voices)}"
        try:
            language = tts_language(data.get("language"), text)
        except ValueError as e:
            problem = problem or str(e)
        if problem:
            self.out.put({"type": "error", "id": job_id or None, "message": problem})
            return None
        return {"id": job_id, "text": text, "voice": voice, "language": language}

    def _cancel(self, quiet: bool = False) -> None:
        """Stop what is being said and drop everything queued."""
        ids = []
        if self.current:
            self.current[1].set()
        while not self.jobs.empty():
            ids.append(self.jobs.get_nowait()["id"])
        if not quiet:
            for job_id in ids:
                self.out.put({"type": "cancelled", "id": job_id})

    async def _work(self) -> None:
        loop = asyncio.get_running_loop()
        while True:
            job = await self.jobs.get()
            cancelled = threading.Event()
            self.current = (job["id"], cancelled)
            chunks: asyncio.Queue[Any] = asyncio.Queue()

            def produce(job=job, cancelled=cancelled, chunks=chunks) -> None:
                try:
                    for chunk in self.engine.synthesize(job["text"], job["language"], job["voice"], cancelled):
                        loop.call_soon_threadsafe(chunks.put_nowait, chunk)
                except Exception as e:  # noqa: BLE001 - reported to the client
                    loop.call_soon_threadsafe(chunks.put_nowait, e)
                finally:
                    loop.call_soon_threadsafe(chunks.put_nowait, None)

            t0 = time.perf_counter()
            self.out.put({"type": "start", "id": job["id"], "sample_rate": self.engine.sample_rate,
                          "language": "zh" if job["language"] == "Chinese" else "en"})
            producer = asyncio.create_task(asyncio.to_thread(produce))
            first_ms, samples, error = None, 0, None
            try:
                while (item := await chunks.get()) is not None:
                    if isinstance(item, Exception):
                        error = item
                    elif not cancelled.is_set():
                        first_ms = first_ms if first_ms is not None else round(1000 * (time.perf_counter() - t0))
                        samples += len(item)
                        self.out.put(float_to_pcm16(item))
            except asyncio.CancelledError:
                cancelled.set()
                raise
            finally:
                await asyncio.shield(producer)
                self.current = None
            audio_ms = 1000 * samples // self.engine.sample_rate
            if error:
                self.out.put({"type": "error", "id": job["id"], "message": f"synthesis failed: {error}"})
            elif cancelled.is_set():
                self.out.put({"type": "cancelled", "id": job["id"], "audio_ms": audio_ms})
            else:
                self.out.put({"type": "end", "id": job["id"], "audio_ms": audio_ms, "first_audio_ms": first_ms})
