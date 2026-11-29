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

### 3. Build & launch the native macOS Menu Bar app (`Sotto.app`)

No full Xcode installation is required — `build_app.sh` compiles with Xcode Command Line Tools (`swift build -c release`) and assembles a signed `Sotto.app` bundle:

```bash
# Build macos/dist/Sotto.app (pass --install to also copy to /Applications/Sotto.app)
bash macos/scripts/build_app.sh --install

# Launch the menu bar app
open /Applications/Sotto.app
```

**macOS Permissions (first launch)**:
- Open the Sotto menu bar icon (`waveform`) and grant **Microphone** + **Accessibility** (needed for global hold-to-talk hotkey, reading selected text in Command Mode, and pasteboard-safe `Cmd+V` auto-paste).
- **Tip for persistent TCC permissions across rebuilds**: If you rebuild frequently, create a local self-signed Code Signing certificate named `Sotto Dev` in Keychain Access (`Keychain Access → Certificate Assistant → Create a Certificate... → Code Signing`). `build_app.sh` automatically detects and signs with `Sotto Dev` so macOS never invalidates your Microphone/Accessibility grants on rebuild.

**Default Hotkeys in `Sotto.app`**:
- **Hold Right Option (`⌥`)** (configurable to `Fn/Globe` or `Right Command`): dictate with live floating preview → release to clean & auto-paste into the focused app.
- **Hold Right Option + Shift (`⌥ + ⇧`)**: Voice Command Mode — reads your currently selected text (via Accessibility) and replaces it according to your spoken instruction.
- **Press `Esc` while holding**: cancel immediately without pasting.
- **Auto Style by Frontmost App**: Slack/Lark/Messages/WeChat → `chat`; Mail/Outlook → `email`; Cursor/VS Code/Terminal/Ghostty/iTerm2 → `code`.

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
