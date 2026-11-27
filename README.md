# Sotto

**100% local Wispr Flow for Apple Silicon** — powered by [`sglang-omni`](https://github.com/sgl-project/sglang-omni)'s native C++ MLX ASR runtime (`sglang_omni_mlx/native`) and a persistent KV-prefix-cached MLX Stage-2 LLM cleanup worker.

> *Sotto voce* — private, zero-cloud voice dictation with live streaming preview, filler-word removal, self-correction resolution, bilingual (ZH/EN) code-switching, and a personal dictionary.

---

## Highlights

- **100% Local & Private**: Every component — microphone capture, ASR, LLM post-processing, personal dictionary, and history — runs locally on Apple Silicon unified memory.
- **Native C++ MLX ASR via `sglang-omni`**: Supervises `qwen3_asr_server --supervised` with `--cache-limit-mb 256` and `/v1/realtime` WebSocket live preview + Final Reuse (~180–370 ms release-to-transcript latency).
- **Persistent System-Prompt KV Prefix Caching**: Stage-2 MLX LLM worker (`sotto.llm_worker`) caches the static system prompt + few-shot examples + personal glossary (~532 tokens) once and resets KV cache in O(1) via `trim_prompt_cache`, cutting TTFT by **~10×** (2,860 ms → 287 ms).
- **16 GB Unified Memory Friendly**: Runs comfortably alongside Chrome and IDEs (~3.35 GB active with `Qwen3-ASR-0.6B-4bit` + `Qwen3-4B-Instruct-2507-4bit`, ~2.28 GB with `Qwen3-1.7B-4bit`, and auto-unloads idle workers down to ~40 MB).
- **Decoupled Daemon Architecture**: `sottod` exposes a clean Unix Domain Socket (`~/.sotto/sottod.sock`) HTTP + WebSocket API so today's CLI (`sotto`) and a future native Swift/SwiftUI Menu Bar app share the exact same local inference stack.

---

## Architecture

```text
[sotto CLI  (or future Swift Menu Bar App)]
          │  Unix Domain Socket (~/.sotto/sottod.sock)
          │  HTTP + WS /v1/dictate/stream (16kHz mono PCM16)
          ▼
[sottod — Local Orchestrator Daemon (~40 MB)]
   • Supervises child workers via JSON stdin/stdout handshake (--supervised)
   • Idle auto-unload watchdog (LLM 10m → ASR 20m)
   • SQLite store (~/.sotto/sotto.db): personal dictionary, snippets, history
   ├── Stage 1 · ASR: sglang_omni_mlx `qwen3_asr_server` (C++ / Metal MLX)
   │                  Qwen3-ASR-0.6B-4bit (~736 MB unified mem)
   │                  WS /v1/realtime + HTTP /v1/audio/transcriptions (Final Reuse)
   └── Stage 2 · LLM: `sotto.llm_worker` (MLX w/ persistent KV prefix cache)
                      Qwen3-4B-Instruct-2507-4bit (~2.57 GB unified mem)
                      Minimal-edit few-shot cleanup (fillers, self-corrections, glossary)
```

---

## Real-Hardware Benchmarks (Apple M2 · 16 GB)

Full methodology, model comparisons (`Qwen3-ASR-0.6B`, `Qwen3-ASR-1.7B`, `SenseVoiceSmall`, `Whisper-large-v3-turbo`), and engineering notes are documented in [docs/architecture-and-benchmark.md](docs/architecture-and-benchmark.md).

| Scenario (`Qwen3-ASR-0.6B-4bit` + `Qwen3-4B-Instruct-2507-4bit`) | Without KV Cache | **With `/v1/realtime` + KV Prefix Cache** |
| :--- | :---: | :---: |
| Live stream · 4.5s bilingual (`clean` mode) | 3,486 ms | **`934 ms`** (ASR 183 ms + LLM 751 ms) |
| Live stream · 11.8s filler & self-correction (`clean` mode) | 3,928 ms | **`2,029 ms`** (ASR 370 ms + LLM 1,655 ms) |
| Offline file · 4.5s bilingual (`raw` mode, no LLM) | 246 ms | **`250 ms`** |
| Active dual-server unified memory (`top MEM`) | — | **`3,347 MB`** (`sottod` 40 + ASR 736 + LLM 2,571 MB) |
| After `sotto unload --target llm` | — | **`776 MB`** |

---

## Installation (Apple Silicon macOS)

### Prerequisites
- macOS on Apple Silicon (`arm64`)
- [Homebrew](https://brew.sh/), [`uv`](https://docs.astral.sh/uv/), and Xcode Command Line Tools (`xcode-select --install`) — **no full Xcode app required**

```bash
brew install cmake ninja ffmpeg
```

### 1. Create virtualenv and install `sotto`

```bash
git clone https://github.com/sunstick/sotto.git
cd sotto
uv venv -p 3.12 .venv
source .venv/bin/activate
uv pip install -e .
```

### 2. Build `sglang-omni` native C++ MLX ASR servers

The build script clones `sgl-project/sglang-omni` (or reuses `$SGLANG_OMNI_DIR`) and links `sglang_omni_mlx/native` directly against the prebuilt `mlx==0.32.5` library inside `.venv`:

```bash
bash scripts/build_sglang_mlx_asr.sh
```

This produces self-contained binaries (`qwen3_asr_server`, `whisper_server`, `sensevoice_server`, `funasr_server`) alongside `libmlx.dylib` and `mlx.metallib` in `.runtime/bin/`.

---

## Quick Start

```bash
source .venv/bin/activate

# Start sottod and pre-warm Stage-1 ASR + Stage-2 LLM KV cache (~5–6s)
sotto up --warm

# Live microphone dictation: live preview in terminal, press Enter to finish & copy to clipboard
sotto rec

# Fast raw dictation (~250ms, skips Stage-2 LLM)
sotto rec --mode raw

# Transcribe & clean an audio file (wav, mp3, m4a, ...)
sotto file path/to/recording.wav --mode clean --copy

# Manage personal dictionary (injected into both ASR hotwords & LLM glossary)
sotto dict list
sotto dict add "sglang-omni" --note "local omni inference stack"
sotto dict rm "sglang-omni"

# Inspect unified memory footprint, recent history, or manually free RAM
sotto status
sotto history -n 10
sotto unload --target llm
sotto down
```

### Switching Stage-2 LLM Profile

```bash
# Default quality profile (~3.35 GB active unified memory)
sotto up --llm-model mlx-community/Qwen3-4B-Instruct-2507-4bit

# Low-RAM / higher-throughput profile (~2.28 GB active unified memory)
sotto up --llm-model mlx-community/Qwen3-1.7B-4bit
```

---

## Reproducing Benchmarks & E2E Tests

```bash
# Generate synthetic bilingual 16kHz mono PCM WAV test clips
python bench/generate_clips.py

# Run Stage-1 ASR, Stage-2 LLM, and dual-server E2E benchmarks
python bench/bench_asr.py
python bench/bench_llm.py
python bench/bench_e2e.py

# Run full Phase-1 live integration suite (daemon, streaming /v1/realtime, KV cache, unload)
python tests/test_e2e_phase1.py
```

---

## Roadmap

- [x] **Phase 0**: M2 16 GB empirical benchmarks across `sglang_omni_mlx` ASR servers and local MLX LLMs
- [x] **Phase 1**: `sottod` daemon, `--supervised` ASR & KV-cached LLM workers, `/v1/realtime` streaming + Final Reuse, SQLite personal dictionary & history, `sotto` CLI
- [ ] **Phase 2**: Clause-level streaming LLM pipelining (overlap Stage-2 cleanup with ongoing speech for long dictations) & voice-command editing mode
- [ ] **Phase 3**: Native macOS Menu Bar app (`Sotto.app`, Swift + SwiftUI) — global hold-to-talk hotkey (`CGEventTap`), `AVAudioEngine` PCM streaming, non-activating floating waveform HUD (`NSPanel`), and pasteboard-safe text injection

---

## License

Apache-2.0 — see [LICENSE](LICENSE).
