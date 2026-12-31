#!/usr/bin/env bash
# Download (resumable) + verify the configured GGUF into cache/models/.
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG=${CONFIG:-config.env}; source "$CONFIG"
mkdir -p cache/models; f=cache/models/$MODEL_FILE
if [[ -f $f ]] && echo "$MODEL_SHA256  $f" | sha256sum -c --quiet - 2>/dev/null; then echo "[model] $MODEL_FILE ok"; exit 0; fi
curl -fL --retry 5 -C - -o "$f" "$MODEL_URL"
echo "$MODEL_SHA256  $f" | sha256sum -c -
