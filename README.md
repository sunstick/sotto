<p align="center">
  <img src="assets/logo.png" width="128" height="128" alt="Sotto logo" />
</p>

<h1 align="center">Sotto</h1>

<p align="center">
  <strong>100% local Wispr Flow for Apple Silicon</strong> — powered by <a href="https://github.com/sgl-project/sglang-omni"><code>sglang-omni</code></a> native C++ MLX ASR and a persistent KV-prefix-cached MLX Stage-2 LLM worker.
</p>

> *Sotto voce* — private, zero-cloud voice dictation with live streaming preview, filler-word removal, self-correction resolution, bilingual (ZH/EN) code-switching, and a personal dictionary.

---

## Highlights

- **100% Local & Private**: Every component — microphone capture, ASR, LLM post-processing, personal dictionary, and history — runs locally on Apple Silicon unified memory.
- **Native C++ MLX ASR via `sglang-omni`**: Supervises `qwen3_asr_server --supervised` with `--cache-limit-mb 256` and `/v1/realtime` WebSocket live preview + Final Reuse (~180–370 ms release-to-transcript latency).
- **Clause-Level Streaming LLM Pipelining**: On long dictations (20–30s+), stable completed sentences are asynchronously cleaned in the background while you keep speaking — cutting 25s dictation Stage-2 LLM release wait from **3,740 ms → 200 ms** (**18.7× faster LLM release**, **2.66× faster E2E**).
- **Voice Command Mode, Style Presets & Snippets**: Rewrite selected or clipboard text by speaking an instruction (`sotto cmd --from-clipboard`), switch tones (`--style default | chat | email | code`), and expand custom voice snippets (`sotto snippet`).
- **Multi-Task LRU KV Prefix Caching**: Stage-2 MLX LLM worker (`sotto.llm_worker`) caches up to 3 static KV prefixes (`clean`, `command`, style presets) via dual-sentinel LCP and resets KV cache in O(1) via `trim_prompt_cache`, cutting TTFT by **~10×** (2,860 ms → 287 ms).
- **16 GB Unified Memory Friendly**: Runs comfortably alongside Chrome and IDEs (~3.35 GB active with `Qwen3-ASR-0.6B-4bit` + `Qwen3-4B-Instruct-2507-4bit`, ~2.28 GB with `Qwen3-1.7B-4bit`, and auto-unloads idle workers down to ~40 MB).
- **Native macOS Menu Bar App (`Sotto.app`)**: Pure SwiftUI + AppKit (`LSUIElement`, zero third-party Swift dependencies, builds with Xcode Command Line Tools alone). Global hold-to-talk hotkey (`Right Option` / `Fn` / `Right Command`), `AVAudioEngine` 16 kHz capture, non-activating floating waveform + live preview HUD (`NSPanel`), auto-style by frontmost app, `+Shift` Voice Command Mode on selected text, and pasteboard-safe `Cmd+V` auto-paste.
- **Decoupled Daemon Architecture**: `sottod` exposes both a Unix Domain Socket (`~/.sotto/sottod.sock`) and a local-only loopback HTTP/WS bridge (`127.0.0.1:18765`) so the CLI (`sotto`) and `Sotto.app` share the exact same local inference stack.

---

## Architecture

```text
[Sotto.app (Native SwiftUI Menu Bar)  |  sotto CLI]
          │  127.0.0.1:18765 (App) / ~/.sotto/sottod.sock (CLI)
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

| Scenario (`Qwen3-ASR-0.6B-4bit` + `Qwen3-4B-Instruct-2507-4bit`) | Baseline (No KV / No Pipeline) | **Sotto (Realtime + KV Cache + Clause Pipeline)** |
| :--- | :---: | :---: |
| Live stream · 4.5s bilingual (`clean`) | 3,486 ms | **`934 ms`** (ASR 183 ms + LLM 751 ms) |
| Live stream · 11.8s filler & self-correction (`clean`) | 3,928 ms | **`2,029 ms`** (ASR 370 ms + LLM 1,655 ms) |
| Live stream · **25.1s long dictation** (`pipeline=True`, 4/4 clauses) | 4,412 ms (LLM 3,740 ms) | **`1,659 ms`** (**LLM 200 ms** — 2.66× E2E speedup) |
| Voice Command Mode (`sotto cmd`, warm KV prefix) | — | **`881 ms`** |
| Offline file · 4.5s bilingual (`raw` mode, no LLM) | 246 ms | **`250 ms`** |
| Active dual-server unified memory (`top MEM`, 3 LRU prefixes) | — | **`3,347–3,577 MB`** (`sottod` 42 + ASR 754 + LLM 2,781 MB) |
| After `sotto unload --target llm` | — | **`776 MB`** |

---

## Installation (Apple Silicon macOS)

### System Requirements
- **Hardware**: Apple Silicon Mac (`M1` / `M2` / `M3` / `M4`, `arm64`)
- **OS**: macOS 14 (Sonoma) or newer
- **RAM**: **16 GB+** recommended for the default 4B cleanup profile (~3.35 GB active unified memory); 8 GB Macs can use `--llm-model mlx-community/Qwen3-1.7B-4bit` (~2.28 GB) or `--mode raw` (~750 MB)
- **Disk**: ~5 GB free space (builds + default 4-bit models: `Qwen3-ASR-0.6B-4bit` ~0.71 GB + `Qwen3-4B-Instruct-2507-4bit` ~2.28 GB)
- **Toolchain**: [Homebrew](https://brew.sh/) + Xcode Command Line Tools — **no full Xcode app (~15 GB) required**

### Prerequisites

```bash
# Install Xcode Command Line Tools if not already installed
xcode-select --install

# Install build & runtime CLI dependencies
brew install uv cmake ninja ffmpeg
```

---

### Option A · One-Command Install (Recommended)

```bash
git clone https://github.com/sunstick/sotto.git
cd sotto
bash scripts/install.sh
```

What `scripts/install.sh` does automatically:
1. Creates a Python 3.12 virtualenv (`.venv`) and installs `sotto` + prebuilt `mlx==0.32.5` + `mlx-lm`.
2. Clones [`sgl-project/sglang-omni`](https://github.com/sgl-project/sglang-omni) next to `sotto` (or reuses `$SGLANG_OMNI_DIR`) and compiles native C++ MLX ASR servers into `.runtime/bin/`.
3. Initializes `~/.sotto/config.json` with your exact repo paths and downloads + pre-warms the default 4-bit models (~3.0 GB on first run, cached under `~/.cache/huggingface/hub`).
4. Compiles and signs `Sotto.app` and installs it to `/Applications/Sotto.app`.

> **Optional flags**: `--no-app` (CLI only), `--no-install` (build `macos/dist/Sotto.app` without copying to `/Applications`), `--no-warm` (skip initial model download).  
> **Slow HuggingFace downloads?** Prefix with `HF_ENDPOINT=https://hf-mirror.com bash scripts/install.sh` (or set `HF_TOKEN`).

Then launch the Menu Bar app (and optionally put `sotto` on your global `PATH`):

```bash
open /Applications/Sotto.app

# Optional: make `sotto` callable from any terminal without activating .venv
mkdir -p ~/.local/bin
ln -sf "$(pwd)/.venv/bin/sotto" ~/.local/bin/sotto
```

---

### Option B · Step-by-Step Manual Install

<details>
<summary>Expand manual 4-step instructions</summary>

#### 1. Create virtualenv and install `sotto`

```bash
git clone https://github.com/sunstick/sotto.git
cd sotto
uv venv -p 3.12 .venv
source .venv/bin/activate
uv pip install -e .
```

#### 2. Build `sglang-omni` native C++ MLX ASR servers

Links `sglang_omni_mlx/native` directly against the prebuilt `mlx==0.32.5` wheel in `.venv` (no full Xcode needed):

```bash
bash scripts/build_sglang_mlx_asr.sh
```

This produces self-contained binaries (`qwen3_asr_server`, `whisper_server`, `sensevoice_server`, `funasr_server`) alongside `libmlx.dylib` and `mlx.metallib` in `.runtime/bin/`.

#### 3. Initialize config, download models (~3.0 GB), and verify daemon

```bash
sotto up --warm
sotto status
```

#### 4. Build & install the native macOS Menu Bar app (`Sotto.app`)

```bash
bash macos/scripts/build_app.sh --install
open /Applications/Sotto.app
```

</details>

---

### First-Launch Setup & Permissions (`Sotto.app`)

1. Click the **`waveform`** icon in your macOS menu bar.
2. If the orange **Permissions Required** banner appears, click **Grant** for:
   - **Microphone** — required to capture your voice via `AVAudioEngine`.
   - **Accessibility** — required for global hold-to-talk hotkeys (`CGEventTap`), reading selected text in Command Mode, and pasteboard-safe `Cmd+V` auto-paste.
3. Click **Start & Warm** if `sottod` isn't already running (~5–6s warm startup; menu bar shows live unified memory usage like `3.35 GB`).

**Default Hotkeys in `Sotto.app`**:
- **Hold Right Option (`⌥`)** (switchable to `Fn/Globe` or `Right Command` in menu bar): speak with live bottom-center floating preview → **release** to clean & auto-paste without clobbering your clipboard.
- **Hold Right Option + Shift (`⌥ + ⇧`)**: **Voice Command Mode** — reads your selected text (via Accessibility) and replaces it according to your spoken instruction.
- **Press `Esc` while holding**: cancel immediately without pasting.
- **Auto Style by Frontmost App**: Slack/Lark/Messages/WeChat → `chat`; Mail/Outlook → `email`; Cursor/VS Code/Terminal/Ghostty/iTerm2 → `code`.

> **Tip for developers (keep TCC permissions across rebuilds)**: By default `build_app.sh` ad-hoc signs `Sotto.app`, so macOS may ask to re-toggle Accessibility after rebuilding. To keep permissions permanently across rebuilds, create a local self-signed **Code Signing** certificate named `Sotto Dev` in **Keychain Access → Certificate Assistant → Create a Certificate…** — `build_app.sh` automatically detects and signs with `Sotto Dev`.

---

### Troubleshooting & Cleanup

- **CLI `sotto rec` gets silence or no mic permission**: On macOS, CLI tools inherit Microphone permission from the *host app* (Terminal, Ghostty, iTerm2, Cursor, etc.). Running inside `tmux` can also bind permission to the wrong host process. Prefer `Sotto.app` (which owns its own bundle ID & `NSMicrophoneUsageDescription`), or grant Microphone access to your terminal app in **System Settings → Privacy & Security → Microphone**.
- **`Sotto.app` says it cannot locate `.venv/bin/python`**: Run `sotto up --warm` once from your cloned repo so `~/.sotto/config.json` records the repo path, or launch with `SOTTO_PYTHON=/path/to/sotto/.venv/bin/python open /Applications/Sotto.app`.
- **Reclaim build disk space (~400 MB)**: Once built, `.runtime/bin/` is self-contained, so you can safely delete CMake/Swift build intermediates: `rm -rf .build macos/.build`.
- **Clean uninstall**:
  ```bash
  sotto down
  rm -rf /Applications/Sotto.app ~/.sotto
  ```

---

## Quick Start (CLI)

```bash
source .venv/bin/activate

# Start sottod and pre-warm Stage-1 ASR + Stage-2 LLM KV cache (~5–6s)
sotto up --warm

# Live microphone dictation: live preview + clause pipelining, press Enter to finish & copy
sotto rec
sotto rec --style chat     # or: default | chat | email | code

# Fast raw dictation (~250ms, skips Stage-2 LLM)
sotto rec --mode raw

# Voice Command Mode: rewrite text currently in your macOS clipboard by speaking an instruction
sotto cmd --from-clipboard
sotto cmd --text "明天下午四点开会对齐一下进度" --instruction "Rewrite as a concise English email"

# Transcribe & clean an audio file (wav, mp3, m4a, ...)
sotto file path/to/recording.wav --mode clean --style email --copy

# Manage personal dictionary (injected into both ASR hotwords & LLM glossary)
sotto dict list
sotto dict add "sglang-omni" --note "local omni inference stack"
sotto dict rm "sglang-omni"

# Manage voice snippets (trigger -> expansion)
sotto snippet add "my email" "you@example.com"
sotto snippet list
sotto snippet rm "my email"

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

# Run full Phase-1 & Phase-2 live integration suites
python tests/test_e2e_phase1.py
python tests/test_e2e_phase2.py
```

---

## Roadmap

- [x] **Phase 0**: M2 16 GB empirical benchmarks across `sglang_omni_mlx` ASR servers and local MLX LLMs
- [x] **Phase 1**: `sottod` daemon, `--supervised` ASR & KV-cached LLM workers, `/v1/realtime` streaming + Final Reuse, SQLite personal dictionary & history, `sotto` CLI
- [x] **Phase 2**: Clause-level streaming LLM pipelining (2.66× faster 25s dictation), voice Command Mode (`sotto cmd`), tone style presets (`default`/`chat`/`email`/`code`), voice snippets (`sotto snippet`), and multi-task LRU KV prefix cache
- [x] **Phase 3**: Native macOS Menu Bar app (`Sotto.app`, Swift + SwiftUI) — global hold-to-talk hotkey (`CGEventTap`), `AVAudioEngine` 16 kHz PCM streaming, non-activating floating waveform + live preview HUD (`NSPanel`), auto-style by frontmost app, `+Shift` Command Mode, and pasteboard-safe `Cmd+V` text injection

---

## License

Apache-2.0 — see [LICENSE](LICENSE).
