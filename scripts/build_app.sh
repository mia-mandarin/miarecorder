#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="MiaRecorder"
APP_DIR="$ROOT_DIR/build/$APP_NAME.app"
CONTENTS="$APP_DIR/Contents"
HELPERS_SRC="$ROOT_DIR/build/helpers"
MODELS_SRC="$ROOT_DIR/models"
ICONSET="$ROOT_DIR/build/AppIcon.iconset"
ICON_PNG="$ROOT_DIR/build/icon_1024.png"
ICNS="$ROOT_DIR/build/AppIcon.icns"

# Ensure helpers & models exist
if [ ! -x "$HELPERS_SRC/whisper-cli" ] || [ ! -x "$HELPERS_SRC/whisper-vad-speech-segments" ]; then
  echo "==> Helpers missing, running build_whisper.sh..."
  "$ROOT_DIR/scripts/build_whisper.sh"
fi

if [ ! -s "$MODELS_SRC/ggml-large-v3-turbo-q5_0.bin" ] || [ ! -s "$MODELS_SRC/ggml-silero-v6.2.0.bin" ]; then
  echo "==> Models missing, running fetch_models.sh..."
  "$ROOT_DIR/scripts/fetch_models.sh"
fi

if [ ! -x "$HELPERS_SRC/sherpa/sherpa-onnx-offline" ] || [ ! -s "$MODELS_SRC/sense-voice/model.int8.onnx" ]; then
  echo "==> SenseVoice/sherpa-onnx missing, running fetch_sherpa.sh..."
  "$ROOT_DIR/scripts/fetch_sherpa.sh"
fi
"$ROOT_DIR/scripts/build_sense_voice_worker.sh"
"$ROOT_DIR/scripts/fetch_voice.sh"

echo "==> Generating app icon..."
swift "$ROOT_DIR/scripts/generate_icon.swift" "$ICON_PNG"
rm -rf "$ICONSET" "$ICNS"
mkdir -p "$ICONSET"
for sz in 16 32 128 256 512; do
  sips -z "$sz" "$sz" "$ICON_PNG" --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null
  sz2=$((sz * 2))
  sips -z "$sz2" "$sz2" "$ICON_PNG" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$ICNS"

echo "==> Building MiaRecorderApp (Release)..."
cd "$ROOT_DIR"
swift build -c release --product MiaRecorderApp
BIN_PATH="$(swift build -c release --show-bin-path)/MiaRecorderApp"

echo "==> Assembling $APP_DIR..."
rm -rf "$APP_DIR"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Helpers" "$CONTENTS/Resources/Models"

cp -f "$BIN_PATH" "$CONTENTS/MacOS/$APP_NAME"
chmod +x "$CONTENTS/MacOS/$APP_NAME"

cp -f "$HELPERS_SRC/whisper-cli" "$CONTENTS/Helpers/whisper-cli"
cp -f "$HELPERS_SRC/whisper-vad-speech-segments" "$CONTENTS/Helpers/whisper-vad-speech-segments"
chmod +x "$CONTENTS/Helpers/whisper-cli" "$CONTENTS/Helpers/whisper-vad-speech-segments"

mkdir -p "$CONTENTS/Helpers/sherpa" "$CONTENTS/Resources/Models/sense-voice"
cp -a "$HELPERS_SRC/sherpa/"* "$CONTENTS/Helpers/sherpa/"
chmod +x "$CONTENTS/Helpers/sherpa/sherpa-onnx-offline"

cp -f "$ICNS" "$CONTENTS/Resources/AppIcon.icns"
cp -f "$MODELS_SRC/ggml-large-v3-turbo-q5_0.bin" "$CONTENTS/Resources/Models/"
cp -f "$MODELS_SRC/ggml-silero-v6.2.0.bin" "$CONTENTS/Resources/Models/"
cp -f "$MODELS_SRC/sense-voice/model.int8.onnx" "$CONTENTS/Resources/Models/sense-voice/"
cp -f "$MODELS_SRC/sense-voice/tokens.txt" "$CONTENTS/Resources/Models/sense-voice/"
if [ -f "$MODELS_SRC/sense-voice/LICENSE" ]; then
  cp -f "$MODELS_SRC/sense-voice/LICENSE" "$CONTENTS/Resources/Models/sense-voice/"
fi

cp -R "$MODELS_SRC/voice" "$CONTENTS/Resources/Models/"

cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>MiaRecorder</string>
    <key>CFBundleExecutable</key>
    <string>MiaRecorder</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.miarecorder.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>MiaRecorder</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${MIA_VERSION:-1.0.0}</string>
    <key>CFBundleVersion</key>
    <string>${MIA_BUILD:-1}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>MiaRecorder 需要访问麦克风以录制教学音频。</string>
</dict>
</plist>
PLIST

ENTITLEMENTS="$ROOT_DIR/build/entitlements.plist"
cat > "$ENTITLEMENTS" <<'ENT'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.device.audio-input</key>
    <true/>
</dict>
</plist>
ENT

echo "==> Ad-hoc code signing helpers and app bundle..."
codesign --force --sign - "$CONTENTS/Helpers/whisper-cli"
codesign --force --sign - "$CONTENTS/Helpers/whisper-vad-speech-segments"
for lib in "$CONTENTS/Helpers/sherpa/"*.dylib; do
  [ -e "$lib" ] || continue
  [ -L "$lib" ] && continue
  codesign --force --sign - "$lib"
done
codesign --force --sign - "$CONTENTS/Helpers/sherpa/sherpa-onnx-offline"
codesign --force --sign - "$CONTENTS/Helpers/sherpa/sense-voice-worker"
codesign --force --sign - --entitlements "$ENTITLEMENTS" "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"

echo "==> Verifying zero external dylib dependencies..."
for bin in "$CONTENTS/MacOS/$APP_NAME" "$CONTENTS/Helpers/whisper-cli" "$CONTENTS/Helpers/whisper-vad-speech-segments" "$CONTENTS/Helpers/sherpa/sherpa-onnx-offline" "$CONTENTS/Helpers/sherpa/sense-voice-worker" "$CONTENTS/Resources/Models/voice/python/bin/python3.12"; do
  DEPS="$(otool -L "$bin" | tail -n +2)"
  if echo "$DEPS" | grep -qE '/opt/homebrew|/usr/local|@rpath'; then
    echo "ERROR: Unexpected non-system dependency in $bin:" >&2
    echo "$DEPS" >&2
    exit 1
  fi
done

du -sh "$APP_DIR"
echo "==> Successfully built $APP_DIR"
