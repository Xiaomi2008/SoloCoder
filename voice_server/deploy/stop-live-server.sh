#!/bin/bash
# stop-live-server.sh - stop live mode's server on LIVE_PORT (default 8170); its engine goes with it.
PORT=${LIVE_PORT:-8170}
PAT="^[^ ]*python[^ ]* -m voice_server.live --port $PORT( |\$)"
pkill -TERM -f "$PAT" || { echo "live server not running on port $PORT"; exit 0; }
for _ in $(seq 1 20); do pgrep -f "$PAT" >/dev/null || { echo "stopped"; exit 0; }; sleep 0.5; done
pkill -KILL -f "$PAT"; echo "killed"
