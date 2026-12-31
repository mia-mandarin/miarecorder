#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODELS_DIR="$ROOT_DIR/models"
mkdir -p "$MODELS_DIR"

TURBO_FILE="$MODELS_DIR/ggml-large-v3-turbo-q5_0.bin"
TURBO_URL="https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin"

VAD_FILE="$MODELS_DIR/ggml-silero-v6.2.0.bin"
VAD_URL="https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v6.2.0.bin"

if [ ! -s "$TURBO_FILE" ] || [ "$(stat -f%z "$TURBO_FILE")" -lt 500000000 ]; then
  echo "==> Downloading ggml-large-v3-turbo-q5_0.bin (~574 MB)..."
  curl -L --fail --retry 3 -C - -o "$TURBO_FILE.part" "$TURBO_URL"
  mv -f "$TURBO_FILE.part" "$TURBO_FILE"
else
  echo "==> ggml-large-v3-turbo-q5_0.bin already present."
fi

if [ ! -s "$VAD_FILE" ] || [ "$(stat -f%z "$VAD_FILE")" -lt 500000 ]; then
  echo "==> Downloading ggml-silero-v6.2.0.bin (~885 KB)..."
  curl -L --fail --retry 3 -C - -o "$VAD_FILE.part" "$VAD_URL"
  mv -f "$VAD_FILE.part" "$VAD_FILE"
else
  echo "==> ggml-silero-v6.2.0.bin already present."
fi

TURBO_SIZE="$(stat -f%z "$TURBO_FILE")"
VAD_SIZE="$(stat -f%z "$VAD_FILE")"
echo "Turbo model size: $TURBO_SIZE bytes"
echo "Silero VAD size:  $VAD_SIZE bytes"

if [ "$TURBO_SIZE" -lt 500000000 ]; then
  echo "ERROR: Turbo model too small ($TURBO_SIZE bytes)" >&2
  exit 1
fi
if [ "$VAD_SIZE" -lt 500000 ]; then
  echo "ERROR: Silero VAD model too small ($VAD_SIZE bytes)" >&2
  exit 1
fi

echo "==> All models verified in $MODELS_DIR"
