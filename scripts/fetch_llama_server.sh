#!/usr/bin/env bash
# Fetches prebuilt Apple Silicon llama-server + its required @rpath dylibs from ggml-org/llama.cpp
# into .runtime/bin/ so Sotto.app can run Stage-2 LLM natively without Python.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
RUNTIME_BIN="$PROJECT_ROOT/.runtime/bin"

DEFAULT_LLAMA_TAG="b13171"
DEFAULT_LLAMA_SHA256="2aabc6be47f7287c30c734c6af2118a765b8e1db17bde84af3a34c134561d84b"

LLAMA_TAG="${SOTTO_LLAMA_TAG:-$DEFAULT_LLAMA_TAG}"
ASSET_NAME="llama-${LLAMA_TAG}-bin-macos-arm64.tar.gz"
URL="https://github.com/ggml-org/llama.cpp/releases/download/${LLAMA_TAG}/${ASSET_NAME}"
TAG_STAMP="$RUNTIME_BIN/.llama-server.tag"

mkdir -p "$RUNTIME_BIN"

CURRENT_TAG=""
if [[ -f "$TAG_STAMP" ]]; then
  CURRENT_TAG="$(tr -d '[:space:]' < "$TAG_STAMP")"
fi

if [[ -x "$RUNTIME_BIN/llama-server" && "$CURRENT_TAG" == "$LLAMA_TAG" && "${1:-}" != "--force" ]]; then
  echo "==> llama-server (${LLAMA_TAG}) already present at $RUNTIME_BIN/llama-server"
  exit 0
fi

EXPECTED_SHA256="${SOTTO_LLAMA_SHA256:-}"
if [[ -z "$EXPECTED_SHA256" && "$LLAMA_TAG" == "$DEFAULT_LLAMA_TAG" ]]; then
  EXPECTED_SHA256="$DEFAULT_LLAMA_SHA256"
elif [[ -z "$EXPECTED_SHA256" ]]; then
  EXPECTED_SHA256="$(curl -fsSL "https://api.github.com/repos/ggml-org/llama.cpp/releases/tags/${LLAMA_TAG}" 2>/dev/null \
    | /usr/bin/python3 -c 'import sys, json
name = sys.argv[1]
data = json.load(sys.stdin)
for a in data.get("assets", []):
    if a.get("name") == name:
        d = a.get("digest", "")
        if d.startswith("sha256:"):
            print(d.split(":", 1)[1])
            break
' "$ASSET_NAME" 2>/dev/null || true)"
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "==> Downloading llama.cpp ${LLAMA_TAG} (macos-arm64)..."
curl -fSL "$URL" -o "$TMP_DIR/llama.tar.gz"

ACTUAL_SHA256="$(shasum -a 256 "$TMP_DIR/llama.tar.gz" | awk '{print $1}')"
if [[ -n "$EXPECTED_SHA256" ]]; then
  if [[ "$ACTUAL_SHA256" != "$EXPECTED_SHA256" ]]; then
    echo "Error: SHA256 mismatch for ${ASSET_NAME}!" >&2
    echo "  expected: $EXPECTED_SHA256" >&2
    echo "  actual:   $ACTUAL_SHA256" >&2
    exit 1
  fi
  echo "==> Verified SHA256: $ACTUAL_SHA256"
else
  echo "Warning: No SHA256 digest available for ${LLAMA_TAG}; downloaded digest is $ACTUAL_SHA256" >&2
fi

tar -xzf "$TMP_DIR/llama.tar.gz" -C "$TMP_DIR"

SRC_DIR="$(dirname "$(find "$TMP_DIR" -name llama-server -type f | head -n 1)")"
test -x "$SRC_DIR/llama-server" || { echo "llama-server not found in archive" >&2; exit 1; }

echo "==> Copying llama-server and required dylibs into $RUNTIME_BIN ..."
# Prune any stale llama-server/ggml/unrelated impl libraries from prior releases
rm -f "$RUNTIME_BIN"/libllama-*-impl*.dylib
cp -f "$SRC_DIR/llama-server" "$RUNTIME_BIN/llama-server"
chmod +x "$RUNTIME_BIN/llama-server"

# Copy required @rpath dylibs (preserving versioned symlinks), excluding unrelated CLI/bench impl libs
for pattern in \
  "libllama-server-impl*.dylib" \
  "libllama-common*.dylib" \
  "libllama*.dylib" \
  "libmtmd*.dylib" \
  "libggml*.dylib"; do
  for f in "$SRC_DIR"/$pattern; do
    [[ -e "$f" || -L "$f" ]] || continue
    base="$(basename "$f")"
    case "$base" in
      libllama-server-impl*) ;;
      libllama-*-impl*) continue ;;
    esac
    cp -a "$f" "$RUNTIME_BIN/"
  done
done

printf '%s\n' "$LLAMA_TAG" > "$TAG_STAMP"

echo "==> Verifying llama-server --version:"
"$RUNTIME_BIN/llama-server" --version
