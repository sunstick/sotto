#!/usr/bin/env bash
# Builds a 100% self-contained, drag-to-Applications Sotto-v<version>-arm64.dmg
# containing:
#   - Native SwiftUI Sotto.app
#   - Prebuilt sglang_omni_mlx native C++ `qwen3_asr_server`
#   - Relocatable standalone Python 3.12 (Astral python-build-standalone) + mlx + mlx-lm + sotto
#     (deduplicating libmlx.dylib & mlx.metallib via relative symlinks to save ~235 MB)
#
# End users need ZERO Homebrew, ZERO Python, ZERO Xcode, and ZERO compilation.
#
# Usage:
#   bash macos/scripts/build_dmg.sh [version]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MACOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PROJECT_ROOT="$(cd "$MACOS_DIR/.." && pwd)"
DEFAULT_VERSION="$(defaults read "$MACOS_DIR/Info.plist" CFBundleShortVersionString 2>/dev/null || echo 0.3.6)"
VERSION="${1:-$DEFAULT_VERSION}"
DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"

DIST_DIR="$MACOS_DIR/dist"
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT

APP_BUNDLE="$STAGE_DIR/Sotto.app"
DMG_PATH="$DIST_DIR/Sotto-v${VERSION}-arm64.dmg"
ASR_SRC="$PROJECT_ROOT/.runtime/bin/qwen3_asr_server"

test "$(uname -m)" = "arm64" || { echo "Apple Silicon (arm64) required" >&2; exit 1; }
command -v uv >/dev/null || { echo "uv is required to fetch relocatable Python 3.12" >&2; exit 1; }

# Trust macOS System Keychain CAs so builds work behind corporate/MDM TLS proxies.
if uv venv --help 2>&1 | grep -q -- '--system-certs'; then
  export UV_SYSTEM_CERTS="${UV_SYSTEM_CERTS:-true}"
else
  export UV_NATIVE_TLS="${UV_NATIVE_TLS:-true}"
fi

if [[ ! -x "$ASR_SRC" ]]; then
  echo "==> [0/6] Building native qwen3_asr_server (MACOSX_DEPLOYMENT_TARGET=$DEPLOYMENT_TARGET)..."
  uv venv -p 3.12 --allow-existing "$PROJECT_ROOT/.venv"
  MACOSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" uv pip install \
    --python "$PROJECT_ROOT/.venv/bin/python" \
    --python-platform aarch64-apple-darwin \
    -e "$PROJECT_ROOT"
  MACOSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" bash "$PROJECT_ROOT/scripts/build_sglang_mlx_asr.sh"
fi
test -x "$ASR_SRC" || { echo "Missing $ASR_SRC. Run bash scripts/build_sglang_mlx_asr.sh first." >&2; exit 1; }

echo "==> [1/6] Building Sotto Swift executable (Release, arm64)..."
cd "$MACOS_DIR"
MACOSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" swift build -c release --arch arm64
BIN_PATH="$MACOS_DIR/.build/arm64-apple-macosx/release/Sotto"
if [[ ! -x "$BIN_PATH" ]]; then
  BIN_PATH="$(swift build -c release --arch arm64 --show-bin-path)/Sotto"
fi

echo "==> [2/6] Assembling Sotto.app skeleton..."
mkdir -p "$DIST_DIR" "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources/runtime/bin"
cp -f "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/Sotto"
cp -f "$MACOS_DIR/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
cp -f "$MACOS_DIR/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$APP_BUNDLE/Contents/PkgInfo"

echo "==> [3/6] Embedding relocatable Python 3.12 + sotto + mlx + mlx-lm..."
uv python install --managed-python 3.12 >/dev/null
MANAGED_PY_BIN="$(uv python find --managed-python 3.12)"
# Resolve symlink to concrete versioned directory (e.g. cpython-3.12.13-macos-aarch64-none)
MANAGED_PY_REAL="$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$MANAGED_PY_BIN")"
MANAGED_PY_ROOT="$(cd "$(dirname "$MANAGED_PY_REAL")/.." && pwd)"
APP_PY_ROOT="$APP_BUNDLE/Contents/Resources/python"

# Copy standalone Python (preserving internal relative symlinks)
ditto "$MANAGED_PY_ROOT" "$APP_PY_ROOT"

# Trim heavy stdlib directories not needed at runtime
rm -rf \
  "$APP_PY_ROOT/lib/python3.12/test" \
  "$APP_PY_ROOT/lib/python3.12/idlelib" \
  "$APP_PY_ROOT/lib/python3.12/tkinter" \
  "$APP_PY_ROOT/lib/python3.12/turtledemo" \
  "$APP_PY_ROOT/lib/python3.12/ensurepip" \
  "$APP_PY_ROOT/share" \
  "$APP_PY_ROOT/include"

# Install sotto and runtime dependencies directly into embedded Python (non-editable, relocatable!)
# Pin MACOSX_DEPLOYMENT_TARGET + --python-platform aarch64-apple-darwin so packaging on newer macOS
# (e.g. macOS 27) still embeds macosx_14_0_arm64 MLX/Metal wheels compatible with macOS 14/15/26+.
rm -f "$APP_PY_ROOT/lib/python3.12/EXTERNALLY-MANAGED"
MACOSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" PYTHONHOME="$APP_PY_ROOT" uv pip install \
  --system \
  --break-system-packages \
  --python "$APP_PY_ROOT/bin/python3" \
  --python-platform aarch64-apple-darwin \
  --no-cache \
  "$PROJECT_ROOT"

if grep -Eq "Tag: .*macosx_(2[6-9]|[3-9][0-9])_" "$APP_PY_ROOT"/lib/python3.12/site-packages/mlx*.dist-info/WHEEL; then
  echo "Error: Embedded MLX wheel targets macOS 26+ only; expected macosx_${DEPLOYMENT_TARGET%%.*}_0_arm64." >&2
  cat "$APP_PY_ROOT"/lib/python3.12/site-packages/mlx*.dist-info/WHEEL >&2
  exit 1
fi

# Remove dev/build/cache clutter from site-packages to keep DMG compact
find "$APP_PY_ROOT" -type d -name "__pycache__" -prune -exec rm -rf {} +
find "$APP_PY_ROOT" -type f \( -name "*.pyc" -o -name "*.pyo" \) -delete
rm -rf \
  "$APP_PY_ROOT/lib/python3.12/site-packages/mlx/include" \
  "$APP_PY_ROOT/lib/python3.12/site-packages/mlx/share" \
  "$APP_PY_ROOT/lib/python3.12/site-packages/transformers/testing_utils.py"

echo "==> [4/6] Embedding qwen3_asr_server & deduplicating MLX runtime libs..."
cp -f "$ASR_SRC" "$APP_BUNDLE/Contents/Resources/runtime/bin/qwen3_asr_server"
chmod +x "$APP_BUNDLE/Contents/Resources/runtime/bin/qwen3_asr_server"

MLX_LIB_REL="../../python/lib/python3.12/site-packages/mlx/lib"
for lib in libmlx.dylib mlx.metallib libjaccl.dylib; do
  if [[ -e "$APP_PY_ROOT/lib/python3.12/site-packages/mlx/lib/$lib" ]]; then
    ln -sf "$MLX_LIB_REL/$lib" "$APP_BUNDLE/Contents/Resources/runtime/bin/$lib"
  fi
done

echo "==> [5/6] Signing standalone Sotto.app..."
SIGN_ID="${SOTTO_SIGN_IDENTITY:-}"
if [[ "$SIGN_ID" == "adhoc" || "$SIGN_ID" == "-" ]]; then
  SIGN_ID=""
elif [[ -z "$SIGN_ID" ]]; then
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null \
    | sed -En 's/.*"(Developer ID Application:[^"]*|Sotto Dev|Apple Development:[^"]*)".*/\1/p' | head -n 1 || true)"
fi

# Sign nested Mach-O binaries & dylibs first, then the outer bundle.
# Only enable Hardened Runtime (--options runtime) for Apple-issued identities
# with a real Team ID; self-signed certs (e.g. "Sotto Dev") have TeamIdentifier=not set,
# which causes dyld library validation to reject bundled libpython/libmlx at launch.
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

# Sign Mach-O shared libraries & executables inside Resources
while IFS= read -r -d '' bin; do
  if file "$bin" | grep -q "Mach-O"; then
    codesign "${SIGN_ARGS[@]}" "$bin" >/dev/null 2>&1 || true
  fi
done < <(find "$APP_BUNDLE/Contents/Resources" -type f \( -name "*.dylib" -o -name "*.so" -o -perm -111 \) -print0)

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

echo "==> [5.5/6] Smoke-testing signed embedded runtime..."
PYTHONHOME="$APP_PY_ROOT" PYTHONDONTWRITEBYTECODE=1 \
  "$APP_PY_ROOT/bin/python3" -c "import sotto, mlx.core as mx; print('sotto + mlx ok:', mx.__name__)"
if ! "$APP_BUNDLE/Contents/Resources/runtime/bin/qwen3_asr_server" --help >/dev/null 2>&1; then
  # Verify it didn't fail due to dyld library loading
  ASR_ERR="$("$APP_BUNDLE/Contents/Resources/runtime/bin/qwen3_asr_server" --help 2>&1 || true)"
  if echo "$ASR_ERR" | grep -q "dyld\["; then
    echo "Error: signed qwen3_asr_server failed dyld load:" >&2
    echo "$ASR_ERR" >&2
    exit 1
  fi
fi

echo "==> [6/6] Packaging $DMG_PATH ..."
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
