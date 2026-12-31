#!/usr/bin/env bash
# Builds build/helpers/sherpa/sense-voice-worker against the header shipped with the sherpa-onnx libraries in use.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${ROOT_DIR}/build/helpers/sherpa"
SHERPA_TAR="${ROOT_DIR}/vendor/sherpa-onnx/sherpa-onnx-macos-arm64-shared.tar.bz2"
SRC="${ROOT_DIR}/scripts/sense_voice_worker.c"
OUT="${OUT_DIR}/sense-voice-worker"

if [ -x "${OUT}" ] && [ "${OUT}" -nt "${SRC}" ] && [ "${OUT}" -nt "${OUT_DIR}/libsherpa-onnx-c-api.dylib" ]; then
  exit 0
fi

INCLUDE_TMP="$(mktemp -d)"
trap 'rm -rf "${INCLUDE_TMP}"' EXIT
tar -xjf "${SHERPA_TAR}" -C "${INCLUDE_TMP}" --strip-components 1 '*/include/*'
clang -O2 -Wall -mmacosx-version-min=14.0 -I"${INCLUDE_TMP}/include" "${SRC}" -o "${OUT}" \
  -L"${OUT_DIR}" -lsherpa-onnx-c-api -Wl,-rpath,@loader_path
install_name_tool -change "@rpath/libsherpa-onnx-c-api.dylib" "@loader_path/libsherpa-onnx-c-api.dylib" "${OUT}"
codesign --force --sign - "${OUT}"
echo "Built ${OUT}"
