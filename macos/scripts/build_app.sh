#!/usr/bin/env bash
# Builds and codesigns Sotto.app using Xcode Command Line Tools (no full Xcode required).
#
# Usage:
#   bash macos/scripts/build_app.sh              # builds macos/dist/Sotto.app
#   bash macos/scripts/build_app.sh --install    # also copies to /Applications/Sotto.app
#
# Optional persistent TCC signing across rebuilds:
#   SOTTO_SIGN_IDENTITY="Sotto Dev" bash macos/scripts/build_app.sh --install
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MACOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DIST_DIR="$MACOS_DIR/dist"
APP_BUNDLE="$DIST_DIR/Sotto.app"
INSTALL_TO_APPS=false

for arg in "$@"; do
  case "$arg" in
    --install) INSTALL_TO_APPS=true ;;
    *) echo "Unknown flag: $arg" >&2; exit 2 ;;
  esac
done

echo "==> Building Sotto (Release, arm64)..."
cd "$MACOS_DIR"
swift build -c release --arch arm64

BIN_PATH="$MACOS_DIR/.build/arm64-apple-macosx/release/Sotto"
if [[ ! -x "$BIN_PATH" ]]; then
  BIN_PATH="$(swift build -c release --arch arm64 --show-bin-path)/Sotto"
fi
test -x "$BIN_PATH" || { echo "Built binary not found at $BIN_PATH" >&2; exit 1; }

echo "==> Assembling $APP_BUNDLE ..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp -f "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/Sotto"
cp -f "$MACOS_DIR/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
if [[ -f "$MACOS_DIR/Resources/AppIcon.icns" ]]; then
  cp -f "$MACOS_DIR/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi
printf 'APPL????' > "$APP_BUNDLE/Contents/PkgInfo"

SIGN_ID="${SOTTO_SIGN_IDENTITY:-}"
if [[ -z "$SIGN_ID" ]]; then
  # Auto-pick a local "Sotto Dev" or "Apple Development" identity if present
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null \
    | sed -En 's/.*"(Sotto Dev|Apple Development:[^"]*)".*/\1/p' | head -n 1 || true)"
fi

ENTITLEMENTS="$MACOS_DIR/Sotto.entitlements"
if [[ -n "$SIGN_ID" ]]; then
  echo "==> Signing $APP_BUNDLE with identity: $SIGN_ID"
  SIGN_ARGS=(--force --deep --sign "$SIGN_ID")
  if [[ "$SIGN_ID" == "Developer ID Application:"* || "$SIGN_ID" == "Apple Development:"* ]]; then
    SIGN_ARGS+=(--options runtime)
  fi
  if [[ -f "$ENTITLEMENTS" ]]; then
    SIGN_ARGS+=(--entitlements "$ENTITLEMENTS")
  fi
  codesign "${SIGN_ARGS[@]}" "$APP_BUNDLE"
else
  echo "==> Signing $APP_BUNDLE with ad-hoc signature (bundle ID: com.sunstick.sotto)"
  codesign --force --deep --sign - --identifier com.sunstick.sotto "$APP_BUNDLE"
fi

codesign --verify --deep --strict "$APP_BUNDLE"
echo "==> Built & verified: $APP_BUNDLE"

if [[ "$INSTALL_TO_APPS" == true ]]; then
  INSTALL_DIR="${SOTTO_INSTALL_DIR:-}"
  if [[ -z "$INSTALL_DIR" ]]; then
    if [[ -w /Applications ]]; then
      INSTALL_DIR="/Applications"
    else
      INSTALL_DIR="$HOME/Applications"
      mkdir -p "$INSTALL_DIR"
      echo "==> /Applications is not writable without admin privileges; installing to $INSTALL_DIR ..."
    fi
  else
    mkdir -p "$INSTALL_DIR"
  fi
  echo "==> Installing to $INSTALL_DIR/Sotto.app ..."
  rm -rf "$INSTALL_DIR/Sotto.app"
  cp -R "$APP_BUNDLE" "$INSTALL_DIR/Sotto.app"
  echo "==> Installed: $INSTALL_DIR/Sotto.app"
fi
