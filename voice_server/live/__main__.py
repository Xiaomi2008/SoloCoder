"""python -m voice_server.live --engine .../llama-omni-server --model .../MiniCPM-o-5_5-Q4_K_M.gguf"""
from __future__ import annotations

import argparse
import os
import pathlib
import shlex
import wave

import numpy as np

from ..protocol import pcm16_to_float
from .host import Basalt, Engine

#: Slides old parts of a talk out before they fill the context (needs deploy/minicpm-o.patch).
WINDOW = {"OMNI_O5_WINDOW_MODE": "kv_surgery", "OMNI_O5_CONTEXT_MAX_TOKENS": "5600", "OMNI_O5_CONTEXT_LOW_TOKENS": "3600"}
SPEED = {"OMNI_TTS_RETRY_FIRST": "1", "OMNI_O5_EAGER_PCM": "1", "OMNI_O5_AUDIO_GRACE_MS": "120", "OMNI_O5_REQUIRE_PROMPT_CACHE": "1"}


def main() -> None:
    ap = argparse.ArgumentParser(prog="python -m voice_server.live", description=__doc__)
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=8170)
    ap.add_argument("--api-key-file", help="clients must send 'Authorization: Bearer <key>'; no file, no auth")
    ap.add_argument("--engine", required=True, help="llama.cpp-omni's llama-omni-server")
    ap.add_argument("--model", required=True, help="the MiniCPM-o 5.5 GGUF, its other parts beside it")
    ap.add_argument("--engine-port", type=int, default=19095)
    ap.add_argument("--gpus", default="1,0", help="nvidia-smi numbers; the first also takes the ears, eyes and voice")
    ap.add_argument("--layout", default="-ts 12,28 -ncmoe 6", help="how the model is split over them")
    ap.add_argument("--basalt", default="http://127.0.0.1:8150", help="the model server on the same cards; '' for none")
    ap.add_argument("--grace", type=float, default=90, help="seconds the engine stays up after a talk")
    ap.add_argument("--voice", required=True, help="16 kHz mono WAV, 5-10 s: the voice it speaks with")
    ap.add_argument("--hello", help="16 kHz mono WAV of an order in several steps, played to it unheard as a session's first words")
    a = ap.parse_args()

    key = pathlib.Path(os.path.expanduser(a.api_key_file)).read_text().strip() or None if a.api_key_file else None
    command = [a.engine, "-m", a.model, "-ngl", "99", "-c", "8192", "-b", "2048", "-ub", "512", "-t", "8", "--seed", "123",
               "--host", "127.0.0.1", "--port", str(a.engine_port), *shlex.split(a.layout)]
    env = {**os.environ, **WINDOW, **SPEED, "CUDA_DEVICE_ORDER": "PCI_BUS_ID", "CUDA_VISIBLE_DEVICES": a.gpus}
    engine = Engine(command, f"http://127.0.0.1:{a.engine_port}", Basalt(a.basalt, key), env=env, grace=a.grace)
    greeting = np.zeros(0, np.float32)
    if a.hello:
        with wave.open(a.hello) as hello:
            greeting = pcm16_to_float(hello.readframes(hello.getnframes()))
        greeting = np.concatenate([greeting, np.zeros(4 * 16000, np.float32)])

    import uvicorn

    from .app import create_live_app
    print(f"[live] listening on {a.host}:{a.port}, auth {'on' if key else 'OFF'}", flush=True)
    uvicorn.run(create_live_app(engine, key, voice=pathlib.Path(a.voice).read_bytes(), hello=greeting),
                host=a.host, port=a.port, log_level="warning", ws_max_size=8 << 20)


if __name__ == "__main__":
    main()
