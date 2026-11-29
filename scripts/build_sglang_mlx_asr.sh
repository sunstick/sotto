#!/usr/bin/env bash
# Builds sglang-omni's native C++ MLX ASR servers against the prebuilt `mlx==0.32.5`
# wheel in the local venv — no full Xcode Metal toolchain required.
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${SOTTO_RUNTIME_DIR:-$PROJECT_ROOT/.runtime}"
WORK="${SOTTO_BUILD_DIR:-$PROJECT_ROOT/.build}"
VENV_DIR="${SOTTO_VENV_DIR:-$PROJECT_ROOT/.venv}"
SGLANG_OMNI_DIR="${SGLANG_OMNI_DIR:-$(dirname "$PROJECT_ROOT")/sglang-omni}"
NATIVE_DIR="$SGLANG_OMNI_DIR/sglang_omni_mlx/native"
DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"

test "$(uname -m)" = "arm64" || { echo "Apple Silicon (arm64) is required." >&2; exit 1; }
command -v cmake >/dev/null || { echo "cmake is required (brew install cmake ninja)" >&2; exit 1; }
command -v ninja >/dev/null || { echo "ninja is required (brew install cmake ninja)" >&2; exit 1; }

if [[ ! -d "$NATIVE_DIR" ]]; then
  echo "==> Cloning sgl-project/sglang-omni into $SGLANG_OMNI_DIR ..."
  git clone --depth 1 https://github.com/sgl-project/sglang-omni.git "$SGLANG_OMNI_DIR"
fi

if [[ ! -x "$VENV_DIR/bin/python" ]]; then
  echo "Expected venv at $VENV_DIR. Run: uv venv -p 3.12 .venv && uv pip install -e ." >&2
  exit 1
fi

MLX_PKG="$("$VENV_DIR/bin/python" -c 'import mlx.core, pathlib; print(pathlib.Path(mlx.core.__file__).parent)')"
MLX_DIR="$MLX_PKG/share/cmake/MLX"
if [[ ! -f "$MLX_DIR/MLXConfig.cmake" ]]; then
  echo "MLXConfig.cmake not found under $MLX_DIR. Ensure mlx==0.32.5 is installed." >&2
  exit 1
fi

mkdir -p "$WORK" "$OUTPUT/bin"

echo "==> Configuring sglang_omni_mlx native against $MLX_DIR ..."
cmake -S "$NATIVE_DIR" -B "$WORK/cmake" -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DMLX_DIR="$MLX_DIR" \
  -DCMAKE_INSTALL_PREFIX="$OUTPUT" \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" \
  -DCMAKE_OSX_ARCHITECTURES=arm64

echo "==> Building ASR servers (qwen3_asr, whisper, sensevoice, funasr)..."
cmake --build "$WORK/cmake" --target \
  qwen3_asr_server qwen3_asr_transcribe \
  whisper_server whisper_transcribe \
  sensevoice_server sensevoice_transcribe \
  funasr_server funasr_transcribe

echo "==> Staging runtime binaries and MLX libraries into $OUTPUT/bin ..."
for bin in qwen3_asr_server qwen3_asr_transcribe whisper_server whisper_transcribe sensevoice_server sensevoice_transcribe funasr_server funasr_transcribe; do
  cp -f "$WORK/cmake/$bin" "$OUTPUT/bin/$bin"
  install_name_tool -add_rpath "@loader_path" "$OUTPUT/bin/$bin" 2>/dev/null || true
done

for f in "$MLX_PKG"/lib/*.dylib "$MLX_PKG"/lib/mlx.metallib; do
  if [[ -e "$f" ]]; then
    cp -fL "$f" "$OUTPUT/bin/$(basename "$f")"
  fi
done

echo "==> Done! Self-contained binaries in $OUTPUT/bin:"
ls -lh "$OUTPUT/bin"
