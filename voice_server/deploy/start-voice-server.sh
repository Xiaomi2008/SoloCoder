#!/bin/bash
# start-voice-server.sh - SoloCoder's speech server beside Basalt: speech-to-text on the CPU,
# text-to-speech on one GPU. Logs to voice-server.log next to voice_server/.
#   VOICE_GPU      GPU index in nvidia-smi order (default 1, the RTX 4080 on TaoPC)
#   VOICE_PORT     default 8160
#   VOICE_KEY_FILE default ~/.config/xolotl/api-key (the key Basalt uses)
set -euo pipefail
DIR=$(cd "$(dirname "$0")/../.." && pwd)
PORT=${VOICE_PORT:-8160}
KEY=${VOICE_KEY_FILE:-$HOME/.config/xolotl/api-key}
# anchored on the interpreter path, so a shell whose command line mentions the server never matches
if pgrep -f "^[^ ]*python[^ ]* -m voice_server --port $PORT( |\$)" >/dev/null; then
    echo "voice server already running on port $PORT"; exit 0
fi
cd "$DIR"
export CUDA_DEVICE_ORDER=PCI_BUS_ID CUDA_VISIBLE_DEVICES=${VOICE_GPU:-1}
setsid nohup .venv/bin/python -m voice_server --port "$PORT" --api-key-file "$KEY" \
    >> "$DIR/voice-server.log" 2>&1 < /dev/null &
echo "voice server starting on port $PORT (pid $!), log $DIR/voice-server.log"
