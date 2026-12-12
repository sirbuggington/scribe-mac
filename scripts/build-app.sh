#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/Scribe.app"
STAGING_BUNDLE="$DIST_DIR/Scribe.app.staging"
BACKUP_BUNDLE="$DIST_DIR/Scribe.app.previous"
MODULE_CACHE="${CLANG_MODULE_CACHE_PATH:-/tmp/swift-module-cache}"
ENTITLEMENTS="$ROOT_DIR/Packaging/Cadence.entitlements"

# Require a real signing identity so macOS TCC permissions persist across rebuilds.
if [[ -n "${SIGNING_IDENTITY:-}" ]]; then
  SIGNING_ID="$SIGNING_IDENTITY"
else
  DETECTED_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development|Developer ID Application/ {print $2; exit}' || true)"
  if [[ -n "$DETECTED_ID" ]]; then
    SIGNING_ID="$DETECTED_ID"
  elif [[ "${ALLOW_ADHOC_SIGN:-0}" == "1" ]]; then
    SIGNING_ID="-"
  else
    echo "Error: No Apple Development or Developer ID Application signing identity found." >&2
    echo "Set SIGNING_IDENTITY or pass ALLOW_ADHOC_SIGN=1 (ad-hoc breaks TCC persistence)." >&2
    exit 1
  fi
fi

mkdir -p "$MODULE_CACHE" "$DIST_DIR"

echo "Building Scribe & cadencectl (release, arm64)..."
TMPDIR=/tmp CLANG_MODULE_CACHE_PATH="$MODULE_CACHE" \
  swift build --disable-sandbox -c release \
    --scratch-path "$ROOT_DIR/.build" \
    -Xswiftc -module-cache-path -Xswiftc "$MODULE_CACHE" \
    -Xcc "-fmodules-cache-path=$MODULE_CACHE"

BIN_DIR="$(TMPDIR=/tmp CLANG_MODULE_CACHE_PATH="$MODULE_CACHE" swift build --disable-sandbox -c release --scratch-path "$ROOT_DIR/.build" --show-bin-path)"
APP_BIN="$BIN_DIR/Cadence"
CLI_BIN="$BIN_DIR/cadencectl"

if [[ ! -f "$APP_BIN" || ! -f "$CLI_BIN" ]]; then
  echo "Error: Built executables missing in $BIN_DIR" >&2
  exit 1
fi

echo "Generating native AppIcon.icns..."
ICON_ICNS="/tmp/Scribe_$$.icns"
trap 'rm -rf "$ICON_ICNS" "$STAGING_BUNDLE"' EXIT
TMPDIR=/tmp CLANG_MODULE_CACHE_PATH="$MODULE_CACHE" \
  swift -module-cache-path "$MODULE_CACHE" "$ROOT_DIR/scripts/generate-icon.swift" "$ICON_ICNS" "$ROOT_DIR/Packaging/AppIcon.png"

echo "Assembling staged bundle at $STAGING_BUNDLE..."
rm -rf "$STAGING_BUNDLE"
mkdir -p "$STAGING_BUNDLE/Contents/MacOS" "$STAGING_BUNDLE/Contents/Resources"
cp "$APP_BIN" "$STAGING_BUNDLE/Contents/MacOS/Scribe"
cp "$CLI_BIN" "$STAGING_BUNDLE/Contents/MacOS/cadencectl"
cp "$ROOT_DIR/Packaging/Info.plist" "$STAGING_BUNDLE/Contents/Info.plist"
cp "$ICON_ICNS" "$STAGING_BUNDLE/Contents/Resources/AppIcon.icns"
cp "$ROOT_DIR/scripts/cadence_stt_server.py" "$STAGING_BUNDLE/Contents/Resources/cadence_stt_server.py"
cp "$ROOT_DIR/scripts/cadence_llama_supervisor.py" "$STAGING_BUNDLE/Contents/Resources/cadence_llama_supervisor.py"
cp "$ROOT_DIR/scripts/requirements-stt.txt" "$STAGING_BUNDLE/Contents/Resources/requirements-stt.txt"
chmod +x "$STAGING_BUNDLE/Contents/MacOS/Scribe" "$STAGING_BUNDLE/Contents/MacOS/cadencectl" \
  "$STAGING_BUNDLE/Contents/Resources/cadence_stt_server.py" \
  "$STAGING_BUNDLE/Contents/Resources/cadence_llama_supervisor.py"

echo "Signing inside-out with identity '$SIGNING_ID'..."
if [[ "$SIGNING_ID" == "-" ]]; then
  codesign --force --entitlements "$ENTITLEMENTS" --sign "-" "$STAGING_BUNDLE/Contents/MacOS/cadencectl"
  codesign --force --entitlements "$ENTITLEMENTS" --sign "-" "$STAGING_BUNDLE"
else
  codesign --force --options runtime --entitlements "$ENTITLEMENTS" --sign "$SIGNING_ID" "$STAGING_BUNDLE/Contents/MacOS/cadencectl"
  codesign --force --options runtime --entitlements "$ENTITLEMENTS" --sign "$SIGNING_ID" "$STAGING_BUNDLE"
fi

codesign --verify --deep --strict "$STAGING_BUNDLE"

rm -rf "$BACKUP_BUNDLE"
if [[ -d "$APP_BUNDLE" ]]; then
  mv "$APP_BUNDLE" "$BACKUP_BUNDLE"
fi
if mv "$STAGING_BUNDLE" "$APP_BUNDLE"; then
  rm -rf "$BACKUP_BUNDLE"
else
  if [[ -d "$BACKUP_BUNDLE" ]]; then mv "$BACKUP_BUNDLE" "$APP_BUNDLE"; fi
  exit 1
fi

codesign --verify --deep --strict "$APP_BUNDLE"
echo "Built and verified: $APP_BUNDLE"
