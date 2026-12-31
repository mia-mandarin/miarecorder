#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VENDOR_DIR="$ROOT_DIR/vendor/whisper.cpp"
OUT_DIR="$ROOT_DIR/build/helpers"

mkdir -p "$ROOT_DIR/vendor" "$OUT_DIR"

if [ ! -d "$VENDOR_DIR/.git" ]; then
  echo "==> Cloning whisper.cpp v1.9.6..."
  git clone --depth 1 --branch v1.9.6 https://github.com/ggml-org/whisper.cpp.git "$VENDOR_DIR"
else
  echo "==> whisper.cpp already cloned at $VENDOR_DIR"
fi

echo "==> Configuring whisper.cpp with static libs and embedded Metal..."
cmake -S "$VENDOR_DIR" -B "$VENDOR_DIR/build" \
  -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_SHARED_LIBS=OFF \
  -DGGML_METAL=ON \
  -DGGML_METAL_EMBED_LIBRARY=ON \
  -DWHISPER_BUILD_EXAMPLES=ON \
  -DWHISPER_BUILD_TESTS=OFF \
  -DWHISPER_BUILD_SERVER=OFF

echo "==> Building whisper-cli and whisper-vad-speech-segments..."
cmake --build "$VENDOR_DIR/build" --target whisper-cli whisper-vad-speech-segments -j "$(sysctl -n hw.ncpu)"

cp -f "$VENDOR_DIR/build/bin/whisper-cli" "$OUT_DIR/whisper-cli"
cp -f "$VENDOR_DIR/build/bin/whisper-vad-speech-segments" "$OUT_DIR/whisper-vad-speech-segments"
chmod +x "$OUT_DIR/whisper-cli" "$OUT_DIR/whisper-vad-speech-segments"

echo "==> Checking dynamic library dependencies..."
for bin in "$OUT_DIR/whisper-cli" "$OUT_DIR/whisper-vad-speech-segments"; do
  echo "--- otool -L $bin ---"
  DEPS="$(otool -L "$bin" | tail -n +2)"
  echo "$DEPS"
  if echo "$DEPS" | grep -qE '/opt/homebrew|/usr/local|@rpath'; then
    echo "ERROR: Unexpected non-system dependency in $bin" >&2
    exit 1
  fi
done

echo "==> Done! Helpers built in $OUT_DIR"
