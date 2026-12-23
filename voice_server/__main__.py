"""python -m voice_server [--fake] [--port 8160] [--api-key-file FILE] ..."""
from __future__ import annotations

import argparse
import os
import pathlib
import time

import numpy as np


def main() -> None:
    ap = argparse.ArgumentParser(prog="python -m voice_server", description=__doc__)
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=8160)
    ap.add_argument("--api-key-file", help="clients must send 'Authorization: Bearer <key>'; no file, no auth")
    ap.add_argument("--fake", action="store_true", help="tone and echo engines, no models (for trying clients)")
    ap.add_argument("--stt-model", default="Qwen/Qwen3-ASR-0.6B-hf",
                    help="a Qwen3-ASR (-hf) or an NVIDIA Nemotron streaming model")
    ap.add_argument("--stt-device", default="cuda", help="cuda finalizes a turn in ~30 ms, cpu in 130-550 ms")
    ap.add_argument("--stt-threads", type=int, default=8, help="Nemotron: CPU threads, with --stt-device cpu")
    ap.add_argument("--stt-lookahead", type=int, default=3, help="Nemotron: right-context frames: 0, 3, 6 or 13 (80 ms each)")
    ap.add_argument("--tts-model", default="Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice")
    ap.add_argument("--tts-device", default="cuda")
    ap.add_argument("--tts-chunk-size", type=int, default=4, help="codec steps per audio chunk (83 ms each)")
    ap.add_argument("--tts-temperature", type=float, default=0.6,
                    help="lower is steadier from one piece of a reply to the next (the library's own is 0.9)")
    ap.add_argument("--tts-style", default=None,
                    help="how to speak, an instruction to the model; '' for none (default: calm and conversational)")
    a = ap.parse_args()

    api_key = None
    if a.api_key_file:
        api_key = pathlib.Path(os.path.expanduser(a.api_key_file)).read_text().strip() or None

    if a.fake:
        from .fakes import FakeStt, FakeTts, FakeTurn, FakeVad
        stt, tts, vad_factory, turn = FakeStt(), FakeTts(chunk_delay=0.05), FakeVad, FakeTurn()
    else:
        from .tts import DEFAULT_STYLE, QwenTts
        t = time.perf_counter()
        tts = QwenTts(a.tts_model, a.tts_device, a.tts_chunk_size, a.tts_temperature,
                      DEFAULT_STYLE if a.tts_style is None else a.tts_style)
        print(f"[voice] tts {a.tts_model} on {a.tts_device}: {len(tts.voices)} voices, "
              f"{tts.sample_rate} Hz, ready in {time.perf_counter() - t:.1f}s", flush=True)
        t = time.perf_counter()
        if "nemotron" in a.stt_model.lower():
            from .stt import NemotronStt
            stt = NemotronStt(a.stt_model, a.stt_device, a.stt_threads, a.stt_lookahead)
        else:
            from .qwen_stt import QwenStt
            stt = QwenStt(a.stt_model, a.stt_device)
        stt.warmup()
        print(f"[voice] stt {a.stt_model} on {a.stt_device}: {stt.latency_ms} ms chunks, "
              f"ready in {time.perf_counter() - t:.1f}s", flush=True)
        from .listen import SileroVad, SmartTurn
        vad_factory, turn = SileroVad, SmartTurn()
        vad_factory()(np.zeros(512, np.float32))
        turn.complete(np.zeros(16000, np.float32))
        print("[voice] listen: Silero VAD + Smart Turn v3.2 ready", flush=True)

    import uvicorn

    from .app import create_app
    print(f"[voice] listening on {a.host}:{a.port}, auth {'on' if api_key else 'OFF'}", flush=True)
    uvicorn.run(create_app(stt, tts, api_key, vad_factory, turn), host=a.host, port=a.port, log_level="warning", ws_max_size=1 << 20)


if __name__ == "__main__":
    main()
