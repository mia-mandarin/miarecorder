#!/usr/bin/env bash
# Assembles the helper that reads sentences aloud: a private Python with the few packages VoxCPM2 needs.
# The model itself is downloaded by the app (see VoiceModel.swift).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VENDOR_DIR="${ROOT_DIR}/vendor/voice"
TARGET="${ROOT_DIR}/models/voice"

PYTHON_TAR="cpython-3.12.16+20261215-aarch64-apple-darwin-install_only_stripped.tar.gz"
PYTHON_URL="https://github.com/astral-sh/python-build-standalone/releases/download/20261215/${PYTHON_TAR}"
PYTHON_SHA="608715a9847420a9928bdf8d2fb8138b85fdd688880a5f957c25513160597255"
# The macosx_14_0 builds run on every macOS the app supports
REQUIREMENTS="mlx==0.32.5 --hash=sha256:d3564cd8286642ce93d74f7a303899c15a45705278766a09c34fa155da4489c4
mlx-metal==0.32.5 --hash=sha256:c662c3543b9c5da2cbe121269cdf099d14447a48dac2d4d3e96965df3629c787
numpy==2.5.5 --hash=sha256:a3856a97e48ed8371c680fb04120b99fbcc29f2076ebe6dc3deb34f77947c5ca
tokenizers==0.23.3 --hash=sha256:68649e97d5b43c44c031d8d848874a6eecae8f8fe40ea989aa777a5a83aca716
mlx-audio==0.6.13 --hash=sha256:2d559691548c70a1460f9308ba44cf8c4d2d3c7bf6fbfca81d32b774f6915a12"

STAMP="$(cat "${BASH_SOURCE[0]}" | shasum -a 256 | cut -d' ' -f1)"
if [ "$(cat "${TARGET}/stamp" 2>/dev/null || true)" != "${STAMP}" ]; then
  mkdir -p "${VENDOR_DIR}"
  if [ ! -s "${VENDOR_DIR}/${PYTHON_TAR}" ]; then
    curl -fL --retry 3 -o "${VENDOR_DIR}/${PYTHON_TAR}.tmp" "${PYTHON_URL}"
    mv "${VENDOR_DIR}/${PYTHON_TAR}.tmp" "${VENDOR_DIR}/${PYTHON_TAR}"
  fi
  echo "${PYTHON_SHA}  ${VENDOR_DIR}/${PYTHON_TAR}" | shasum -a 256 -c - >/dev/null

  WORK="$(mktemp -d)"
  trap 'rm -rf "${WORK}"' EXIT
  tar -xzf "${VENDOR_DIR}/${PYTHON_TAR}" -C "${WORK}"
  echo "${REQUIREMENTS}" > "${WORK}/requirements.txt"
  "${WORK}/python/bin/python3.12" -I -m pip install --quiet --disable-pip-version-check --no-compile --no-deps \
    --require-hashes --only-binary :all: --platform macosx_14_0_arm64 --python-version 3.12 \
    --target "${WORK}/packages" -r "${WORK}/requirements.txt"

  # Only the VoxCPM2 part of mlx-audio is used; the rest would pull in many more packages
  SITE="${WORK}/packages"
  mkdir -p "${WORK}/kept/tts/models"
  cp "${SITE}/mlx_audio/tts/models/base.py" "${WORK}/kept/tts/models/"
  cp -R "${SITE}/mlx_audio/tts/models/voxcpm2" "${WORK}/kept/tts/models/"
  touch "${WORK}/kept/__init__.py" "${WORK}/kept/tts/__init__.py" "${WORK}/kept/tts/models/__init__.py"
  rm -rf "${SITE}/mlx_audio" "${SITE}/bin" "${SITE}/mlx/include" "${SITE}/mlx/share"
  mv "${WORK}/kept" "${SITE}/mlx_audio"
  find "${SITE}/numpy" -type d -name tests -prune -exec rm -rf {} +

  LIB="${WORK}/python/lib"
  rm -rf "${WORK}/python/include" "${WORK}/python/share" "${LIB}"/{tcl,tk,itcl,thread,pkgconfig,libtcl,libtk}* \
    "${LIB}/python3.12"/{test,idlelib,tkinter,turtledemo,ensurepip,lib2to3,site-packages} "${LIB}/python3.12"/config-* \
    "${LIB}/python3.12/lib-dynload"/_tkinter*
  find "${WORK}/python/bin" -mindepth 1 ! -name python3.12 -delete

  # Compiled ahead because the app must not write into itself; unchecked, since copying changes file dates
  "${WORK}/python/bin/python3.12" -I -m compileall -q --invalidation-mode unchecked-hash "${LIB}/python3.12" "${SITE}" || true
  find "${WORK}/python" "${SITE}" -type f \( -name '*.so' -o -name '*.dylib' -o -name python3.12 \) \
    -exec codesign --force --sign - {} \; 2>/dev/null

  rm -rf "${TARGET}"
  mkdir -p "${TARGET}"
  mv "${WORK}/python" "${SITE}" "${TARGET}/"
  echo "${STAMP}" > "${TARGET}/stamp"
fi
rm -rf "${TARGET}/references"
cp -R "${ROOT_DIR}/voice/references" "${TARGET}/"
cp "${ROOT_DIR}/voice/worker.py" "${TARGET}/"
