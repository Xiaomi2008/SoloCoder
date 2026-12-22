#!/bin/bash
# install.sh - make the speech server's .venv in DIR (default: the folder holding voice_server/).
# Needs uv: on PATH, or UV=/path/to/uv.
set -euo pipefail
DIR=${1:-$(cd "$(dirname "$0")/../.." && pwd)}
UV=${UV:-$(command -v uv || true)}
[ -x "$UV" ] || { echo "install.sh: no uv; put it on PATH or set UV=" >&2; exit 1; }
cd "$DIR"
[ -d .venv ] || "$UV" venv --python 3.12 .venv
"$UV" pip install --python .venv/bin/python torch torchaudio --index-url https://download.pytorch.org/whl/cu128
"$UV" pip install --python .venv/bin/python -r voice_server/requirements.txt
.venv/bin/python -c "import torch, transformers, faster_qwen3_tts, uvicorn; print('ok: torch', torch.__version__, 'transformers', transformers.__version__)"
