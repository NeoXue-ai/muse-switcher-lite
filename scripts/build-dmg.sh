#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
NO_REBUILD=0
if [ "${1:-}" = "--no-rebuild" ]; then
  NO_REBUILD=1
  shift
fi
APP_PATH="${1:-$ROOT_DIR/dist/Muse Switcher Lite.app}"
VER="${2:-$(node -p "require('$ROOT_DIR/package.json').version")}"
ARCH="$(uname -m)"
OUT_DMG="${3:-$ROOT_DIR/dist/release-${VER}/Muse-Switcher-Lite-${VER}-macOS-${ARCH}.dmg}"
VOL_NAME="Muse Switcher Lite"

if [ "$NO_REBUILD" -eq 0 ] && [ "$APP_PATH" = "$ROOT_DIR/dist/Muse Switcher Lite.app" ]; then
  bash "$ROOT_DIR/scripts/build-app.sh"
fi

if [ ! -d "$APP_PATH" ]; then
  echo "App bundle not found: $APP_PATH" >&2
  exit 1
fi

mkdir -p "$(dirname "$OUT_DMG")"

WORK_DIR="$(mktemp -d)"
STAGE_DIR="$WORK_DIR/stage"
trap 'rm -rf "$WORK_DIR"' EXIT

mkdir -p "$STAGE_DIR"
cp -R "$APP_PATH" "$STAGE_DIR/Muse Switcher Lite.app"
ln -s /Applications "$STAGE_DIR/Applications"

rm -f "$OUT_DMG"
hdiutil create -volname "$VOL_NAME" -srcfolder "$STAGE_DIR" -ov -format UDZO -imagekey zlib-level=9 "$OUT_DMG" >/dev/null
echo "Built DMG: $OUT_DMG ($(du -sh "$OUT_DMG" | awk '{print $1}'))"
