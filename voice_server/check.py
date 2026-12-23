"""Try a running speech server from any machine: transcribe a WAV, speak a sentence.

    uv run --with websockets python -m voice_server.check --url ws://gpu-box.local:8160 \\
        --api-key-file ~/voice-key --wav hello.wav --say "你好，我是 SoloCoder。" --out reply.wav

The WAV is sent in 20 ms frames at real-time pace, as a microphone would.
"""
from __future__ import annotations

import argparse
import asyncio
import json
import os
import pathlib
import time
import wave

import numpy as np

from .protocol import STT_SAMPLE_RATE, float_to_pcm16, pcm16_to_float


def read_wav(path: str) -> np.ndarray:
    with wave.open(path) as w:
        if w.getsampwidth() != 2:
            raise SystemExit(f"{path}: needs 16-bit PCM")
        x = pcm16_to_float(w.readframes(w.getnframes()))
        x = x.reshape(-1, w.getnchannels()).mean(axis=1)
        sr = w.getframerate()
    if sr != STT_SAMPLE_RATE:  # linear resampling is plenty for a check
        t = np.arange(int(len(x) * STT_SAMPLE_RATE / sr)) * sr / STT_SAMPLE_RATE
        x = np.interp(t, np.arange(len(x)), x).astype(np.float32)
    return x


async def transcribe(url: str, headers: dict, path: str, language: str) -> None:
    import websockets
    audio = read_wav(path)
    frame = STT_SAMPLE_RATE // 50
    async with websockets.connect(f"{url}/v1/stt", additional_headers=headers) as ws:
        await ws.send(json.dumps({"type": "start", "language": language}))
        print("stt:", json.loads(await ws.recv()))

        async def show():
            async for msg in ws:
                m = json.loads(msg)
                if m["type"] == "partial":
                    print(f"\r  … {m['text'][-90:]}", end="", flush=True)
                else:
                    return m

        reader = asyncio.create_task(show())
        t0 = time.perf_counter()
        for i in range(0, len(audio), frame):
            await ws.send(float_to_pcm16(audio[i:i + frame]))
            await asyncio.sleep(max(0.0, t0 + (i + frame) / STT_SAMPLE_RATE - time.perf_counter()))
        t_end = time.perf_counter()
        await ws.send(json.dumps({"type": "end"}))
        final = await reader
        print(f"\nstt final ({1000 * (time.perf_counter() - t_end):.0f} ms after the audio ended):", final)


async def listen(url: str, headers: dict, path: str, language: str, settings: dict | None = None,
                 tail_s: float = 2.5) -> None:
    """Stream the WAV, then silence, as a live microphone; print each turn event with its time."""
    import websockets
    audio = np.concatenate([read_wav(path), np.zeros(int(tail_s * STT_SAMPLE_RATE), np.float32)])
    frame = STT_SAMPLE_RATE // 50
    async with websockets.connect(f"{url}/v1/listen", additional_headers=headers) as ws:
        await ws.send(json.dumps({"type": "start", "language": language, **(settings or {})}))
        print("listen:", json.loads(await ws.recv()))
        t0 = time.perf_counter()

        async def show():
            async for msg in ws:
                m = json.loads(msg)
                if m["type"] != "partial":
                    print(f"  {time.perf_counter() - t0:6.2f}s  {m}")
                if m["type"] == "stopped":
                    return

        reader = asyncio.create_task(show())
        for i in range(0, len(audio), frame):
            await ws.send(float_to_pcm16(audio[i:i + frame]))
            await asyncio.sleep(max(0.0, t0 + (i + frame) / STT_SAMPLE_RATE - time.perf_counter()))
        await ws.send(json.dumps({"type": "stop"}))
        await reader


async def speak(url: str, headers: dict, text: str, language: str, voice: str, out: str) -> None:
    import websockets
    async with websockets.connect(f"{url}/v1/tts", additional_headers=headers) as ws:
        t0 = time.perf_counter()
        await ws.send(json.dumps({"type": "speak", "id": "check", "text": text, "language": language, "voice": voice}))
        start = json.loads(await ws.recv())
        print("tts:", start)
        pcm, first = bytearray(), None
        async for msg in ws:
            if isinstance(msg, bytes):
                first = first or time.perf_counter()
                pcm += msg
                continue
            m = json.loads(msg)
            print(f"tts done: {m} (first audio here after {1000 * (first - t0):.0f} ms)" if first else f"tts: {m}")
            break
    with wave.open(out, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(start.get("sample_rate", 24000))
        w.writeframes(bytes(pcm))
    print(f"wrote {out}")


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", default=os.environ.get("VOICE_SERVER_URL", "ws://localhost:8160"))
    ap.add_argument("--api-key-file")
    ap.add_argument("--wav", help="16-bit WAV to transcribe")
    ap.add_argument("--listen", action="store_true", help="send --wav through /v1/listen (turn detection)")
    ap.add_argument("--settings", default="{}", help='listen settings as JSON, e.g. {"stop_ms": 300}')
    ap.add_argument("--language", default="auto", help="auto, en or zh")
    ap.add_argument("--say", help="text to speak")
    ap.add_argument("--voice", default="aiden")
    ap.add_argument("--out", default="voice_check.wav")
    a = ap.parse_args()
    headers = {}
    if a.api_key_file:
        headers["Authorization"] = "Bearer " + pathlib.Path(os.path.expanduser(a.api_key_file)).read_text().strip()
    if a.wav and a.listen:
        asyncio.run(listen(a.url, headers, a.wav, a.language, json.loads(a.settings)))
    elif a.wav:
        asyncio.run(transcribe(a.url, headers, a.wav, a.language))
    if a.say:
        asyncio.run(speak(a.url, headers, a.say, a.language, a.voice, a.out))


if __name__ == "__main__":
    main()
