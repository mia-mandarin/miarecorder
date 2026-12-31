#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$ROOT_DIR/build/MiaRecorder.app"
DIST_DIR="$ROOT_DIR/dist"
STAGE_DIR="$ROOT_DIR/build/dmg_stage"
DMG_PATH="$DIST_DIR/MiaRecorder.dmg"

if [ ! -d "$APP_DIR" ]; then
  echo "==> App bundle missing, running build_app.sh..."
  "$ROOT_DIR/scripts/build_app.sh"
fi

rm -rf "$STAGE_DIR" "$DMG_PATH"
mkdir -p "$STAGE_DIR" "$DIST_DIR"

echo "==> Staging DMG contents..."
cp -R "$APP_DIR" "$STAGE_DIR/MiaRecorder.app"
ln -s /Applications "$STAGE_DIR/Applications"
cp "$ROOT_DIR/INSTALL.md" "$STAGE_DIR/How to open 安装说明.txt"

echo "==> Creating compressed offline DMG installer..."
hdiutil create \
  -volname "MiaRecorder" \
  -srcfolder "$STAGE_DIR" \
  -ov \
  -format UDZO \
  "$DMG_PATH"

echo "==> Verifying DMG integrity..."
hdiutil verify "$DMG_PATH"
rm -rf "$STAGE_DIR"

ls -lh "$DMG_PATH"
echo "==> Offline installer ready: $DMG_PATH"
