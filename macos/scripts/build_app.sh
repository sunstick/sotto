#!/usr/bin/env bash
# Builds and codesigns the 100% native, Python-free Sotto.app bundle.
#
# Usage:
#   bash macos/scripts/build_app.sh              # builds macos/dist/Sotto.app
#   bash macos/scripts/build_app.sh --install    # also copies to /Applications/Sotto.app
#
# Optional persistent TCC signing across rebuilds:
#   SOTTO_SIGN_IDENTITY="Sotto Dev" bash macos/scripts/build_app.sh --install
#   SOTTO_SIGN_IDENTITY="adhoc"     bash macos/scripts/build_app.sh --install
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MACOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PROJECT_ROOT="$(cd "$MACOS_DIR/.." && pwd)"
DIST_DIR="$MACOS_DIR/dist"
APP_BUNDLE="$DIST_DIR/Sotto.app"
RUNTIME_SRC="$PROJECT_ROOT/.runtime/bin"
INSTALL_TO_APPS=false

for arg in "$@"; do
  case "$arg" in
    --install) INSTALL_TO_APPS=true ;;
    *) echo "Unknown flag: $arg" >&2; exit 2 ;;
  esac
done

if [[ ! -x "$RUNTIME_SRC/qwen3_asr_server" ]]; then
  echo "Error: Missing $RUNTIME_SRC/qwen3_asr_server. Run: bash scripts/build_sglang_mlx_asr.sh" >&2
  exit 1
fi
if [[ ! -x "$RUNTIME_SRC/llama-server" ]]; then
  echo "Error: Missing $RUNTIME_SRC/llama-server. Run: bash scripts/fetch_llama_server.sh" >&2
  exit 1
fi

echo "==> Building Sotto (Release, arm64)..."
cd "$MACOS_DIR"
swift build -c release --arch arm64

BIN_PATH="$MACOS_DIR/.build/arm64-apple-macosx/release/Sotto"
if [[ ! -x "$BIN_PATH" ]]; then
  BIN_PATH="$(swift build -c release --arch arm64 --show-bin-path)/Sotto"
fi
test -x "$BIN_PATH" || { echo "Built binary not found at $BIN_PATH" >&2; exit 1; }

echo "==> Assembling Python-free $APP_BUNDLE ..."
APP_RUNTIME="$APP_BUNDLE/Contents/Resources/runtime/bin"
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_RUNTIME"
cp -f "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/Sotto"
cp -f "$MACOS_DIR/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
if [[ -f "$MACOS_DIR/Resources/AppIcon.icns" ]]; then
  cp -f "$MACOS_DIR/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi
printf 'APPL????' > "$APP_BUNDLE/Contents/PkgInfo"

cp -f "$RUNTIME_SRC/qwen3_asr_server" "$APP_RUNTIME/qwen3_asr_server"
chmod +x "$APP_RUNTIME/qwen3_asr_server"
for lib in libmlx.dylib mlx.metallib libjaccl.dylib; do
  if [[ -e "$RUNTIME_SRC/$lib" ]]; then
    cp -fL "$RUNTIME_SRC/$lib" "$APP_RUNTIME/$lib"
  fi
done

cp -f "$RUNTIME_SRC/llama-server" "$APP_RUNTIME/llama-server"
chmod +x "$APP_RUNTIME/llama-server"
for pattern in \
  "libllama-server-impl*.dylib" \
  "libllama-common*.dylib" \
  "libllama*.dylib" \
  "libmtmd*.dylib" \
  "libggml*.dylib"; do
  for f in "$RUNTIME_SRC"/$pattern; do
    [[ -e "$f" || -L "$f" ]] || continue
    base="$(basename "$f")"
    case "$base" in
      libllama-server-impl*) ;;
      libllama-*-impl*) continue ;;
    esac
    cp -a "$f" "$APP_RUNTIME/"
  done
done

SIGN_ID="${SOTTO_SIGN_IDENTITY:-}"
if [[ "$SIGN_ID" == "adhoc" || "$SIGN_ID" == "-" ]]; then
  SIGN_ID=""
elif [[ -z "$SIGN_ID" ]]; then
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null \
    | sed -En 's/.*"(Developer ID Application:[^"]*|Sotto Dev|Apple Development:[^"]*)".*/\1/p' | head -n 1 || true)"
fi

USE_HARDENED_RUNTIME=false
if [[ "$SIGN_ID" == "Developer ID Application:"* || "$SIGN_ID" == "Apple Development:"* ]]; then
  USE_HARDENED_RUNTIME=true
fi

SIGN_ARGS=(--force --sign -)
if [[ -n "$SIGN_ID" ]]; then
  SIGN_ARGS=(--force --sign "$SIGN_ID")
  if [[ "$USE_HARDENED_RUNTIME" == true ]]; then
    SIGN_ARGS+=(--options runtime)
  fi
fi

# Sign and verify every nested Mach-O binary/dylib (never silently ignore failures)
while IFS= read -r -d '' bin; do
  if file "$bin" | grep -q "Mach-O"; then
    codesign "${SIGN_ARGS[@]}" "$bin"
    codesign --verify --strict "$bin"
  fi
done < <(find "$APP_BUNDLE/Contents/Resources" -type f \( -name "*.dylib" -o -perm -111 \) -print0)

ENTITLEMENTS="$MACOS_DIR/Sotto.entitlements"
if [[ -n "$SIGN_ID" ]]; then
  echo "==> Signing $APP_BUNDLE with identity: $SIGN_ID"
  APP_SIGN_ARGS=(--force --sign "$SIGN_ID")
  if [[ "$USE_HARDENED_RUNTIME" == true ]]; then
    APP_SIGN_ARGS+=(--options runtime)
  fi
  if [[ -f "$ENTITLEMENTS" ]]; then
    APP_SIGN_ARGS+=(--entitlements "$ENTITLEMENTS")
  fi
  codesign "${APP_SIGN_ARGS[@]}" "$APP_BUNDLE"
else
  echo "==> Signing $APP_BUNDLE with ad-hoc signature (bundle ID: com.sunstick.sotto)"
  codesign --force --sign - --identifier com.sunstick.sotto "$APP_BUNDLE"
fi

codesign --verify --strict "$APP_BUNDLE"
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
