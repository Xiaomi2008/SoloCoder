#!/bin/bash
# stop-voice-server.sh - stop the speech server on VOICE_PORT (default 8160) and wait for it to exit.
PORT=${VOICE_PORT:-8160}
PAT="^[^ ]*python[^ ]* -m voice_server --port $PORT( |\$)"
pkill -TERM -f "$PAT" || { echo "voice server not running on port $PORT"; exit 0; }
for _ in $(seq 1 20); do pgrep -f "$PAT" >/dev/null || { echo "stopped"; exit 0; }; sleep 0.5; done
pkill -KILL -f "$PAT"; echo "killed"
