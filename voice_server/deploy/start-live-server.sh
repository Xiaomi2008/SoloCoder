#!/bin/bash
# start-live-server.sh - SoloCoder's live mode (MiniCPM-o 5.5). Holds no graphics memory until
# someone talks. Logs to live-server.log next to voice_server/.
#   LIVE_HOME      holds llama.cpp-omni/ (built, with deploy/minicpm-o.patch), gguf/,
#                  voice.wav (the voice to speak with) and, if wanted, hello.wav (default /data/minicpm-o)
#   LIVE_PORT      default 8170
#   VOICE_KEY_FILE default ~/.config/xolotl/api-key (the key Basalt uses)
set -euo pipefail
DIR=$(cd "$(dirname "$0")/../.." && pwd)
HOME_DIR=${LIVE_HOME:-/data/minicpm-o}
PORT=${LIVE_PORT:-8170}
KEY=${VOICE_KEY_FILE:-$HOME/.config/xolotl/api-key}
PY=${LIVE_PYTHON:-$DIR/.venv/bin/python}
if pgrep -f "^[^ ]*python[^ ]* -m voice_server.live --port $PORT( |\$)" >/dev/null; then
    echo "live server already running on port $PORT"; exit 0
fi
cd "$DIR"
HELLO=(); [ -f "$HOME_DIR/hello.wav" ] && HELLO=(--hello "$HOME_DIR/hello.wav")
setsid nohup "$PY" -m voice_server.live --port "$PORT" --api-key-file "$KEY" \
    --engine "$HOME_DIR/llama.cpp-omni/build/bin/llama-omni-server" \
    --model "$HOME_DIR/gguf/MiniCPM-o-5_5-Q4_K_M.gguf" \
    --voice "$HOME_DIR/voice.wav" "${HELLO[@]}" >> "$DIR/live-server.log" 2>&1 < /dev/null &
echo "live server starting on port $PORT (pid $!), log $DIR/live-server.log"
