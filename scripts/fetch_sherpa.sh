#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VENDOR_DIR="${ROOT_DIR}/vendor/sherpa-onnx"
OUT_BIN_DIR="${ROOT_DIR}/build/helpers/sherpa"
OUT_MODEL_DIR="${ROOT_DIR}/models/sense-voice"

SHERPA_TAR_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/nightly/sherpa-onnx-nightly-macos-arm64-shared.tar.bz2"
MODEL_TAR_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2025-09-09.tar.bz2"

mkdir -p "${VENDOR_DIR}" "${OUT_BIN_DIR}" "${OUT_MODEL_DIR}"

SHERPA_TAR="${VENDOR_DIR}/sherpa-onnx-macos-arm64-shared.tar.bz2"
if [ ! -f "${OUT_BIN_DIR}/sherpa-onnx-offline" ]; then
  if [ ! -f "${SHERPA_TAR}" ]; then
    echo "Downloading sherpa-onnx macOS arm64 binaries..."
    curl -fL --retry 3 -o "${SHERPA_TAR}" "${SHERPA_TAR_URL}"
  fi
  EXTRACT_TMP="${VENDOR_DIR}/extract-bin"
  rm -rf "${EXTRACT_TMP}"
  mkdir -p "${EXTRACT_TMP}"
  tar -xjf "${SHERPA_TAR}" -C "${EXTRACT_TMP}"
  TOP_DIR="$(find "${EXTRACT_TMP}" -mindepth 1 -maxdepth 1 -type d | head -n 1)"

  rm -rf "${OUT_BIN_DIR:?}"/*
  cp "${TOP_DIR}/bin/sherpa-onnx-offline" "${OUT_BIN_DIR}/sherpa-onnx-offline"
  chmod +x "${OUT_BIN_DIR}/sherpa-onnx-offline"
  if [ -d "${TOP_DIR}/lib" ]; then
    cp -a "${TOP_DIR}/lib/"*.dylib "${OUT_BIN_DIR}/"
  fi
  rm -rf "${EXTRACT_TMP}"

  # Rewrite rpaths so sherpa-onnx-offline finds dylibs next to itself standalone
  echo "Fixing rpaths for standalone execution..."
  for f in "${OUT_BIN_DIR}/sherpa-onnx-offline" "${OUT_BIN_DIR}"/*.dylib; do
    [ -e "${f}" ] || continue
    [ -L "${f}" ] && continue
    # Remove any non-@loader_path rpaths if present
    existing_rpaths="$(otool -l "${f}" | awk '/cmd LC_RPATH/{flag=1; next} flag && /path /{print $2; flag=0}' || true)"
    for rp in ${existing_rpaths}; do
      if [ "${rp}" != "@loader_path" ] && [ "${rp}" != "@executable_path" ]; then
        install_name_tool -delete_rpath "${rp}" "${f}" 2>/dev/null || true
      fi
    done
    if ! echo "${existing_rpaths}" | grep -qx "@loader_path"; then
      install_name_tool -add_rpath "@loader_path" "${f}" 2>/dev/null || true
    fi
    # Rewrite @rpath/lib... -> @loader_path/lib... or ensure LC_LOAD_DYLIB uses @rpath
    otool -L "${f}" | tail -n +2 | awk '{print $1}' | while read -r dep; do
      case "${dep}" in
        */libonnxruntime*.dylib|*/libsherpa-onnx*.dylib)
          base="$(basename "${dep}")"
          install_name_tool -change "${dep}" "@loader_path/${base}" "${f}" 2>/dev/null || true
          ;;
      esac
    done
  done
  # Ad-hoc re-sign modified Mach-O binaries
  for f in "${OUT_BIN_DIR}"/*.dylib "${OUT_BIN_DIR}/sherpa-onnx-offline"; do
    [ -e "${f}" ] || continue
    [ -L "${f}" ] && continue
    codesign --force --sign - "${f}" >/dev/null 2>&1 || true
  done
else
  echo "sherpa-onnx-offline already present at ${OUT_BIN_DIR}/sherpa-onnx-offline"
fi

MODEL_TAR="${VENDOR_DIR}/sense-voice-int8.tar.bz2"
if [ ! -f "${OUT_MODEL_DIR}/model.int8.onnx" ] || [ ! -f "${OUT_MODEL_DIR}/tokens.txt" ]; then
  if [ ! -f "${MODEL_TAR}" ]; then
    echo "Downloading SenseVoiceSmall int8 model..."
    curl -fL --retry 3 -o "${MODEL_TAR}" "${MODEL_TAR_URL}"
  fi
  EXTRACT_MODEL_TMP="${VENDOR_DIR}/extract-model"
  rm -rf "${EXTRACT_MODEL_TMP}"
  mkdir -p "${EXTRACT_MODEL_TMP}"
  tar -xjf "${MODEL_TAR}" -C "${EXTRACT_MODEL_TMP}"
  MODEL_TOP="$(find "${EXTRACT_MODEL_TMP}" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
  cp "${MODEL_TOP}/model.int8.onnx" "${OUT_MODEL_DIR}/model.int8.onnx"
  cp "${MODEL_TOP}/tokens.txt" "${OUT_MODEL_DIR}/tokens.txt"
  if [ -f "${MODEL_TOP}/LICENSE" ]; then
    cp "${MODEL_TOP}/LICENSE" "${OUT_MODEL_DIR}/LICENSE"
  fi
  rm -rf "${EXTRACT_MODEL_TMP}"
else
  echo "SenseVoiceSmall model already present at ${OUT_MODEL_DIR}"
fi

echo "=== Verification ==="
ls -lh "${OUT_BIN_DIR}"
ls -lh "${OUT_MODEL_DIR}"
otool -L "${OUT_BIN_DIR}/sherpa-onnx-offline"
"${OUT_BIN_DIR}/sherpa-onnx-offline" --help 2>&1 | head -n 45 || true
