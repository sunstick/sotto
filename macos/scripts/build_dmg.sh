#!/usr/bin/env bash
# Builds a 100% native, Python-free, self-contained Sotto-v<version>-arm64.dmg
# containing:
#   - Native SwiftUI/AppKit Sotto.app (in-process SQLite3, HF downloader, AudioQueue)
#   - Prebuilt sglang_omni_mlx native C++ `qwen3_asr_server` + MLX Metal runtime libs
#   - Prebuilt llama.cpp native C++ `llama-server` + Metal dylibs (Stage-2 local LLM)
#
# End users need ZERO Python, ZERO Homebrew, ZERO Xcode, and ZERO compilation.
#
# Usage:
#   bash macos/scripts/build_dmg.sh [version]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MACOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PROJECT_ROOT="$(cd "$MACOS_DIR/.." && pwd)"
DEFAULT_VERSION="$(defaults read "$MACOS_DIR/Info.plist" CFBundleShortVersionString 2>/dev/null || echo 0.4.0)"
VERSION="${1:-$DEFAULT_VERSION}"
DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
MLX_VERSION="${SOTTO_MLX_VERSION:-0.32.5}"

DIST_DIR="$MACOS_DIR/dist"
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT

APP_BUNDLE="$STAGE_DIR/Sotto.app"
DMG_PATH="$DIST_DIR/Sotto-v${VERSION}-arm64.dmg"
RUNTIME_SRC="$PROJECT_ROOT/.runtime/bin"
ASR_SRC="$RUNTIME_SRC/qwen3_asr_server"
LLAMA_SRC="$RUNTIME_SRC/llama-server"

test "$(uname -m)" = "arm64" || { echo "Apple Silicon (arm64) required" >&2; exit 1; }

# Helper: extract Mach-O minimum macOS version (`minos`) via vtool.
macho_minos() {
  vtool -show-build "$1" 2>/dev/null | awk '/minos[[:space:]]+/ { print $2; exit }'
}

# Helper: returns 0 if version $1 <= version $2 (semantic dot-separated).
version_le() {
  [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" == "$2" ]]
}

if [[ ! -x "$ASR_SRC" ]]; then
  echo "==> [0/5] Building native qwen3_asr_server (MACOSX_DEPLOYMENT_TARGET=$DEPLOYMENT_TARGET)..."
  MACOSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" bash "$PROJECT_ROOT/scripts/build_sglang_mlx_asr.sh"
fi
test -x "$ASR_SRC" || { echo "Missing $ASR_SRC. Run bash scripts/build_sglang_mlx_asr.sh first." >&2; exit 1; }

if [[ ! -x "$LLAMA_SRC" ]]; then
  echo "==> [0/5] Fetching prebuilt Apple Silicon llama-server..."
  bash "$PROJECT_ROOT/scripts/fetch_llama_server.sh"
fi
test -x "$LLAMA_SRC" || { echo "Missing $LLAMA_SRC. Run bash scripts/fetch_llama_server.sh first." >&2; exit 1; }

echo "==> [1/5] Building Sotto Swift executable (Release, arm64)..."
cd "$MACOS_DIR"
MACOSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" swift build -c release --arch arm64
BIN_PATH="$MACOS_DIR/.build/arm64-apple-macosx/release/Sotto"
if [[ ! -x "$BIN_PATH" ]]; then
  BIN_PATH="$(swift build -c release --arch arm64 --show-bin-path)/Sotto"
fi
test -x "$BIN_PATH" || { echo "Built binary not found at $BIN_PATH" >&2; exit 1; }

echo "==> [2/5] Assembling Python-free native Sotto.app..."
APP_RUNTIME="$APP_BUNDLE/Contents/Resources/runtime/bin"
mkdir -p "$DIST_DIR" "$APP_BUNDLE/Contents/MacOS" "$APP_RUNTIME"
cp -f "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/Sotto"
cp -f "$MACOS_DIR/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
cp -f "$MACOS_DIR/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$APP_BUNDLE/Contents/PkgInfo"

echo "==> [3/5] Embedding native qwen3_asr_server (MLX) & llama-server (Metal)..."
cp -f "$ASR_SRC" "$APP_RUNTIME/qwen3_asr_server"
chmod +x "$APP_RUNTIME/qwen3_asr_server"

# Ensure MLX runtime libraries match DEPLOYMENT_TARGET (macOS 14.0+).
# Building on macOS 26/27 installs a host-specific MLX wheel (minos 26/27); when bundling a DMG,
# automatically fetch the macosx_14_0_arm64 wheel and extract ONLY its native C++/Metal libs.
LOCAL_MLX_MINOS="$(macho_minos "$RUNTIME_SRC/libmlx.dylib" || true)"
if [[ -n "$LOCAL_MLX_MINOS" ]] && version_le "$LOCAL_MLX_MINOS" "$DEPLOYMENT_TARGET"; then
  for lib in libmlx.dylib mlx.metallib libjaccl.dylib; do
    if [[ -e "$RUNTIME_SRC/$lib" ]]; then
      cp -fL "$RUNTIME_SRC/$lib" "$APP_RUNTIME/$lib"
    fi
  done
else
  echo "    Local libmlx.dylib has minos=${LOCAL_MLX_MINOS:-unknown} (> ${DEPLOYMENT_TARGET}); fetching mlx-metal==${MLX_VERSION} macosx_14_0_arm64 native libs..."
  MLX_WHL_DIR="$STAGE_DIR/mlx_whl"
  mkdir -p "$MLX_WHL_DIR"
  read -r MLX_URL MLX_SHA256 < <(
    curl -fsSL "https://pypi.org/pypi/mlx-metal/${MLX_VERSION}/json" | /usr/bin/python3 -c 'import sys, json
data = json.load(sys.stdin)
for u in data.get("urls", []):
    fn = u.get("filename", "")
    if fn.endswith("macosx_14_0_arm64.whl"):
        print(u["url"], u["digests"]["sha256"])
        sys.exit(0)
sys.exit(1)
'
  )
  curl -fsSL "$MLX_URL" -o "$MLX_WHL_DIR/mlx_metal.whl"
  ACTUAL_MLX_SHA="$(shasum -a 256 "$MLX_WHL_DIR/mlx_metal.whl" | awk '{print $1}')"
  if [[ "$ACTUAL_MLX_SHA" != "$MLX_SHA256" ]]; then
    echo "Error: mlx-metal wheel SHA256 mismatch!" >&2
    exit 1
  fi
  unzip -q -o "$MLX_WHL_DIR/mlx_metal.whl" "mlx/lib/libmlx.dylib" "mlx/lib/mlx.metallib" "mlx/lib/libjaccl.dylib" -d "$MLX_WHL_DIR"
  for lib in libmlx.dylib mlx.metallib libjaccl.dylib; do
    if [[ -e "$MLX_WHL_DIR/mlx/lib/$lib" ]]; then
      cp -fL "$MLX_WHL_DIR/mlx/lib/$lib" "$APP_RUNTIME/$lib"
    fi
  done
fi

cp -f "$LLAMA_SRC" "$APP_RUNTIME/llama-server"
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

echo "==> [3.5/5] Verifying Mach-O minimum macOS versions (target <= ${DEPLOYMENT_TARGET})..."
MINOS_FAIL=0
while IFS= read -r -d '' bin; do
  if file "$bin" | grep -q "Mach-O"; then
    m="$(macho_minos "$bin")"
    if [[ -z "$m" ]]; then
      echo "    Warning: could not read minos for $(basename "$bin")" >&2
    elif ! version_le "$m" "$DEPLOYMENT_TARGET"; then
      echo "    ERROR: $(basename "$bin") requires macOS $m (> target $DEPLOYMENT_TARGET)" >&2
      MINOS_FAIL=1
    else
      echo "    ok: $(basename "$bin") (minos $m)"
    fi
  fi
done < <(find "$APP_BUNDLE/Contents/MacOS" "$APP_RUNTIME" -type f -print0)

if [[ "$MINOS_FAIL" -ne 0 ]]; then
  echo "Error: One or more bundled Mach-O binaries exceed macOS $DEPLOYMENT_TARGET." >&2
  echo "Hint: To rebuild qwen3_asr_server for macOS $DEPLOYMENT_TARGET:" >&2
  echo "  rm -rf .build/cmake && MACOSX_DEPLOYMENT_TARGET=$DEPLOYMENT_TARGET bash scripts/build_sglang_mlx_asr.sh" >&2
  exit 1
fi

echo "==> [4/5] Signing standalone native Sotto.app..."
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

# Sign and verify every nested Mach-O binary & dylib first, then the outer bundle
while IFS= read -r -d '' bin; do
  if file "$bin" | grep -q "Mach-O"; then
    codesign "${SIGN_ARGS[@]}" "$bin"
    codesign --verify --strict "$bin"
  fi
done < <(find "$APP_BUNDLE/Contents/Resources" -type f \( -name "*.dylib" -o -perm -111 \) -print0)

ENTITLEMENTS="$MACOS_DIR/Sotto.entitlements"
if [[ -n "$SIGN_ID" ]]; then
  APP_SIGN_ARGS=(--force --sign "$SIGN_ID")
  if [[ "$USE_HARDENED_RUNTIME" == true ]]; then
    APP_SIGN_ARGS+=(--options runtime)
  fi
  if [[ -f "$ENTITLEMENTS" ]]; then
    APP_SIGN_ARGS+=(--entitlements "$ENTITLEMENTS")
  fi
  codesign "${APP_SIGN_ARGS[@]}" "$APP_BUNDLE"
else
  codesign --force --sign - --identifier com.sunstick.sotto "$APP_BUNDLE"
fi
codesign --verify --strict "$APP_BUNDLE"

echo "==> [4.5/5] Smoke-testing signed native binaries..."
"$APP_RUNTIME/llama-server" --version >/dev/null
set +e
ASR_OUT="$("$APP_RUNTIME/qwen3_asr_server" --help 2>&1)"
ASR_RC=$?
set -e
if [[ "$ASR_RC" -ge 128 ]] || echo "$ASR_OUT" | grep -q "dyld\["; then
  echo "Error: signed qwen3_asr_server failed (exit=$ASR_RC):" >&2
  echo "$ASR_OUT" >&2
  exit 1
fi
echo "    qwen3_asr_server (exit=$ASR_RC) + llama-server ok"

echo "==> [5/5] Packaging $DMG_PATH ..."
ln -s /Applications "$STAGE_DIR/Applications"
rm -f "$DMG_PATH"
hdiutil create \
  -volname "Sotto v${VERSION}" \
  -srcfolder "$STAGE_DIR" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$DMG_PATH"

shasum -a 256 "$DMG_PATH" | sed "s|$DIST_DIR/||" > "$DIST_DIR/SHA256SUMS.txt"

echo ""
echo "==> Done!"
ls -lh "$DMG_PATH" "$DIST_DIR/SHA256SUMS.txt"
cat "$DIST_DIR/SHA256SUMS.txt"
