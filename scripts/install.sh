#!/usr/bin/env bash
# One-command installer for Sotto on Apple Silicon macOS.
#
# Usage:
#   bash scripts/install.sh                 # full install: venv + ASR binaries + models + /Applications/Sotto.app
#   bash scripts/install.sh --no-app        # CLI + sottod only (skip building Sotto.app)
#   bash scripts/install.sh --no-warm       # skip downloading/warming models during install
#   bash scripts/install.sh --no-install    # build macos/dist/Sotto.app without copying to /Applications
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_APP=true
INSTALL_APP=true
WARM_MODELS=true

for arg in "$@"; do
  case "$arg" in
    --no-app) BUILD_APP=false ;;
    --no-install) INSTALL_APP=false ;;
    --no-warm) WARM_MODELS=false ;;
    -h|--help)
      sed -n '2,8p' "$0"
      exit 0
      ;;
    *) echo "Unknown flag: $arg" >&2; exit 2 ;;
  esac
done

echo "==> Checking Apple Silicon & prerequisites..."
if [[ "$(uname -s)" != "Darwin" || "$(uname -m)" != "arm64" ]]; then
  echo "Error: Sotto requires macOS on Apple Silicon (arm64)." >&2
  exit 1
fi

if ! xcode-select -p >/dev/null 2>&1; then
  echo "Error: Xcode Command Line Tools not found. Run: xcode-select --install" >&2
  exit 1
fi

missing=()
for tool in uv cmake ninja ffmpeg; do
  command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
done
if [[ ${#missing[@]} -gt 0 ]]; then
  echo "Missing required tools: ${missing[*]}" >&2
  echo "Install them with Homebrew:" >&2
  echo "  brew install ${missing[*]}" >&2
  exit 1
fi

echo "==> [1/4] Creating Python 3.12 virtualenv and installing sotto..."
cd "$PROJECT_ROOT"
DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
if uv venv --help 2>&1 | grep -q -- '--system-certs'; then
  export UV_SYSTEM_CERTS="${UV_SYSTEM_CERTS:-true}"
else
  export UV_NATIVE_TLS="${UV_NATIVE_TLS:-true}"
fi
uv venv -p 3.12 --allow-existing "$PROJECT_ROOT/.venv"
MACOSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" uv pip install \
  --python "$PROJECT_ROOT/.venv/bin/python" \
  --python-platform aarch64-apple-darwin \
  -e "$PROJECT_ROOT"

if [[ -x "$PROJECT_ROOT/.venv/bin/sotto" ]]; then
  "$PROJECT_ROOT/.venv/bin/sotto" down >/dev/null 2>&1 || true
fi

echo "==> [2/4] Building sglang-omni native C++ MLX ASR servers & fetching llama-server..."
MACOSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" bash "$PROJECT_ROOT/scripts/build_sglang_mlx_asr.sh"
bash "$PROJECT_ROOT/scripts/fetch_llama_server.sh"

echo "==> [3/4] Initializing ~/.sotto/config.json..."
"$PROJECT_ROOT/.venv/bin/python" -c '
from sotto.config import SottoConfig, PROJECT_ROOT
cfg = SottoConfig.load()
cfg.asr_binary = str(PROJECT_ROOT / ".runtime" / "bin" / "qwen3_asr_server")
cfg.save()
print("Saved config with asr_binary =", cfg.asr_binary)
'

if [[ "$WARM_MODELS" == true ]]; then
  echo "==> Downloading & warming default models (~3.0 GB first run)..."
  "$PROJECT_ROOT/.venv/bin/sotto" up --warm
fi

if [[ "$BUILD_APP" == true ]]; then
  echo "==> [4/4] Building native macOS Menu Bar app (Sotto.app)..."
  if [[ "$INSTALL_APP" == true ]]; then
    bash "$PROJECT_ROOT/macos/scripts/build_app.sh" --install
  else
    bash "$PROJECT_ROOT/macos/scripts/build_app.sh"
  fi
fi

echo ""
echo "============================================================"
echo "Sotto installation complete!"
echo ""
if [[ "$BUILD_APP" == true && "$INSTALL_APP" == true ]]; then
  if [[ -d "$HOME/Applications/Sotto.app" && ! -w /Applications ]]; then
    echo "  Launch Menu Bar App:  open \"$HOME/Applications/Sotto.app\""
  else
    echo "  Launch Menu Bar App:  open /Applications/Sotto.app"
  fi
elif [[ "$BUILD_APP" == true ]]; then
  echo "  Launch Menu Bar App:  open \"$PROJECT_ROOT/macos/dist/Sotto.app\""
fi
echo "  Use CLI anywhere:     ln -sf \"$PROJECT_ROOT/.venv/bin/sotto\" ~/.local/bin/sotto"
echo "  Or activate venv:     source \"$PROJECT_ROOT/.venv/bin/activate\" && sotto --help"
echo "============================================================"
