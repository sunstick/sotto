<p align="center">
  <img src="assets/logo.png" width="128" height="128" alt="Sotto logo" />
</p>

<h1 align="center">Sotto</h1>

<p align="center">
  <strong>Private, 100% local voice dictation for Mac</strong> — hold a key, speak naturally (English, Chinese, or mixed), release, and clean text appears right where your cursor is.
</p>

<p align="center">
  <a href="https://github.com/sunstick/sotto/releases/latest"><strong>⬇️ Download Sotto.dmg (Apple Silicon)</strong></a> ·
  <a href="#install">Install</a> ·
  <a href="#how-to-use">How to Use</a> ·
  <a href="#customize-dictionary--snippets">Dictionary &amp; Snippets</a> ·
  <a href="#troubleshooting">Troubleshooting</a> ·
  <a href="#under-the-hood">Under the Hood</a>
</p>

---

### Why Sotto?

- **Hold to talk anywhere** — Hold Right Option (`⌥`), speak, and release. Clean text pastes straight into Slack, Cursor, Mail, Chrome, or Notes without overwriting your clipboard.
- **Cleans up natural speech** — Strips filler words (*"um"*, *"uh"*, *"嗯"*, *"那个"*), resolves mid-sentence self-corrections (*"3pm, wait no, 4pm"* → *"4pm"*), and handles Chinese + English code-switching smoothly.
- **Edit selected text with your voice** — Highlight any text, hold `⌥ + ⇧`, and say *"rewrite as a concise email"* or *"translate to English"* to replace it in place.
- **100% local, private & free** — No cloud APIs, no accounts, no subscriptions. Everything runs on your Mac's Apple Silicon and automatically unloads from memory when idle.

---

## Install

**Requirements:** Apple Silicon Mac (`M1` / `M2` / `M3` / `M4`) · macOS 14+ · 16 GB RAM recommended (8 GB supported via lightweight mode) · ~4 GB free disk space.

### Option 1 · Download Native `.dmg` Installer (Recommended — No Build Required)

Zero Homebrew, zero Python, zero Xcode, and zero compiling required.

1. Download **`Sotto-v0.3.1-arm64.dmg`** from [**GitHub Releases**](https://github.com/sunstick/sotto/releases/latest).
2. Open the `.dmg` and drag **Sotto** into **Applications**.
3. **First launch** (Sotto is an open-source indie app without a paid Apple notarization certificate, so macOS Gatekeeper blocks downloaded unsigned apps until cleared once):
   ```bash
   xattr -cr /Applications/Sotto.app
   open /Applications/Sotto.app
   ```
4. Click the **`waveform`** icon in the top macOS menu bar:
   - Click **Grant** to allow **Microphone** access.
   - Click **Grant Accessibility** for single-key hold-to-talk + automatic paste (on a personal Mac), **or** click **Use Clipboard Mode** (on a corporate / MDM Mac where Accessibility is locked — automatically switches to zero-permission **`⌥ + Space`** hold-to-talk + ready chime + `⌘V`).
   - Click **Start & Warm** — on first run, Sotto automatically downloads ~3 GB of local 4-bit models once into `~/.cache/huggingface/hub`.
   - Once the status dot turns green, hold your hotkey anywhere to dictate!

<details>
<summary>Option 2 · Build from Source (For Developers &amp; CLI Users)</summary>

Requires [Homebrew](https://brew.sh) and Xcode Command Line Tools (no full Xcode app needed):

```bash
xcode-select --install
brew install uv cmake ninja ffmpeg

git clone https://github.com/sunstick/sotto.git
cd sotto
bash scripts/install.sh
```

> **In mainland China or on a slow HuggingFace connection?**  
> Prefix with a mirror: `HF_ENDPOINT=https://hf-mirror.com bash scripts/install.sh`

To put the `sotto` CLI on your global `PATH` without activating `.venv`:

```bash
mkdir -p ~/.local/bin
ln -sf "$(pwd)/.venv/bin/sotto" ~/.local/bin/sotto
```

To build a self-contained `.dmg` yourself:

```bash
bash macos/scripts/build_dmg.sh 0.3.0
```

</details>

---

## How to Use

| Action | Personal Mac (With Accessibility) | Corporate Mac (Clipboard Mode, No AX) | What happens |
| :--- | :--- | :--- | :--- |
| **Dictate** | Hold **Right Option (`⌥`)** | Hold **`⌥ + Space`** (or **`⌃ + Space`**) | Live preview appears at bottom of screen; release → auto-paste or auto-copy (`⌘V`) |
| **Voice Command** | Select text, hold **`⌥ + ⇧`** | Copy text (`⌘C`), hold **`⌥ + ⇧ + Space`** | Speak an edit/translation instruction → replaces selection or updates clipboard |
| **Cancel** | Press **`Esc`** while holding | Press **`Esc`** while holding | Aborts recording immediately |

### Menu Bar Controls
Click the **`waveform`** icon in the menu bar to:
- **Change hotkey**: single-modifier **Right Option (`⌥`) / `Fn` / Right Command (`⌘`)** (with Accessibility), or zero-permission **`Option + Space` / `Control + Space`** (works on locked-down corporate Macs)
- **Manage Dictionary & Snippets**: click **`Dictionary & Snippets…`** to add familiar names, technical jargon, or replacement snippets directly from the native app window (takes effect immediately)
- **Switch mode**: **Clean (LLM)** for smart cleanup, or **Raw (Fast)** for instant ~250 ms transcription
- **Pick tone style**: **Auto (by App)** automatically adapts to what you're using:
  - Slack, Lark, Messages, WeChat, Discord → `chat`
  - Mail, Outlook, Spark → `email`
  - Cursor, VS Code, Terminal, Ghostty, iTerm2 → `code`
  - Everything else → `default`
- **Free memory anytime**: Click **Unload LLM** (drops memory from ~3.3 GB down to ~0.8 GB) or **Stop**. Sotto also auto-unloads idle models automatically (LLM after 10 min, ASR after 20 min).
- **Re-copy recent dictations**: Click any recent item in the menu bar list.

---

## Customize Dictionary & Snippets

Click **`Dictionary & Snippets…`** in the Sotto menu bar to add names, acronyms, technical jargon (supports comma-separated bulk input), or voice replacement snippets (e.g. `"my email" → "you@example.com"`). Changes take effect immediately with no restart.

If you prefer the CLI (stored in the same local `~/.sotto/sotto.db`):

```bash
source .venv/bin/activate   # or just `sotto` if linked to ~/.local/bin

# Personal dictionary (improves spelling for names, acronyms, and jargon)
sotto dict add "sglang-omni"
sotto dict add "Antigravity"
sotto dict list

# Voice snippets (say the trigger phrase to expand it automatically)
sotto snippet add "my email" "you@example.com"
sotto snippet add "我的地址" "123 Main St, San Francisco, CA"
sotto snippet list
```

### Low-RAM Mode (for 8 GB Macs)

If you want a lighter footprint (~2.28 GB instead of ~3.35 GB), switch the cleanup model to 1.7B:

```bash
sotto up --llm-model mlx-community/Qwen3-1.7B-4bit
```

Switch back to the default 4B quality profile anytime:

```bash
sotto up --llm-model mlx-community/Qwen3-4B-Instruct-2507-4bit
```

---

## Troubleshooting

- **Sotto says Accessibility or Microphone is missing after rebuilding from source**:  
  By default, local builds use an ad-hoc signature, so macOS resets permissions if you recompile `Sotto.app`. To keep permissions permanently across rebuilds, open **Keychain Access → Certificate Assistant → Create a Certificate…**, create a self-signed **Code Signing** certificate named `Sotto Dev`, and re-run `bash macos/scripts/build_app.sh --install` (it auto-detects `Sotto Dev`).
- **Menu bar app says it can't find `.venv/bin/python`**:  
  Run `sotto up --warm` once inside your cloned `sotto` folder so `~/.sotto/config.json` saves the path, then click **Refresh** in the menu bar.
- **Using CLI `sotto rec` inside `tmux` or an IDE terminal gets silence**:  
  macOS binds CLI microphone permission to the host terminal app (and `tmux` can attach to the wrong host). Use **`Sotto.app`** for everyday dictation — it owns its own app permissions cleanly.
- **Reclaim ~400 MB of build files after installation**:
  ```bash
  rm -rf .build macos/.build
  ```
- **Uninstall completely**:
  ```bash
  sotto down
  rm -rf /Applications/Sotto.app ~/.sotto
  ```

---

## Under the Hood

Sotto pairs [`sglang-omni`](https://github.com/sgl-project/sglang-omni)'s native C++ MLX speech runtime (`qwen3_asr_server`) with a local KV-prefix-cached MLX LLM worker (`sotto.llm_worker`), coordinated by a lightweight local daemon (`sottod`) serving both `Sotto.app` (`127.0.0.1:18765`) and the CLI (`~/.sotto/sottod.sock`).

```text
[Sotto.app (Native SwiftUI Menu Bar)  |  sotto CLI]
          │  HTTP + WS /v1/dictate/stream (16kHz mono PCM16)
          ▼
[sottod — Local Orchestrator Daemon (~40 MB)]
   • Supervises workers via JSON stdin/stdout handshake (--supervised)
   • Idle auto-unload watchdog (LLM 10m → ASR 20m) & SQLite store
   ├── Stage 1 · ASR: sglang_omni_mlx `qwen3_asr_server` (C++ / Metal MLX)
   │                  Qwen3-ASR-0.6B-4bit (~736 MB) · /v1/realtime + Final Reuse
   └── Stage 2 · LLM: `sotto.llm_worker` (MLX · 3-slot LRU KV prefix cache)
                      Qwen3-4B-Instruct-2507-4bit (~2.57 GB) · Clause pipelining
```

### Real-Hardware Benchmarks (Apple M2 · 16 GB)

See [docs/architecture-and-benchmark.md](docs/architecture-and-benchmark.md) for the full architecture RFC, model comparisons (`Qwen3-ASR-0.6B`, `Qwen3-ASR-1.7B`, `SenseVoiceSmall`, `Whisper-large-v3-turbo`), and engineering notes.

| Scenario (`Qwen3-ASR-0.6B-4bit` + `Qwen3-4B-Instruct-2507-4bit`) | Baseline (No KV / No Pipeline) | **Sotto (Realtime + KV Cache + Clause Pipeline)** |
| :--- | :---: | :---: |
| Live stream · 4.5s bilingual (`clean`) | 3,486 ms | **`934 ms`** (ASR 183 ms + LLM 751 ms) |
| Live stream · 11.8s filler & self-correction (`clean`) | 3,928 ms | **`2,029 ms`** (ASR 370 ms + LLM 1,655 ms) |
| Live stream · **25.1s long dictation** (`pipeline=True`, 4/4 clauses) | 4,412 ms (LLM 3,740 ms) | **`1,659 ms`** (**LLM 200 ms** — 2.66× E2E speedup) |
| Voice Command Mode (`sotto cmd`, warm KV prefix) | — | **`881 ms`** |
| Offline file · 4.5s bilingual (`raw` mode, no LLM) | 246 ms | **`250 ms`** |
| Active unified memory (`top MEM`, 3 LRU prefixes) | — | **`3.35–3.58 GB`** (drops to **`0.78 GB`** after unloading LLM) |

<details>
<summary>CLI Power-User Commands &amp; Reproducing Benchmarks</summary>

```bash
# Daemon lifecycle
sotto up --warm
sotto status
sotto unload --target llm
sotto down

# Terminal dictation, file transcription, and Voice Command Mode
sotto rec --style chat
sotto rec --mode raw
sotto file path/to/recording.wav --mode clean --style email --copy
sotto cmd --from-clipboard
sotto history -n 10

# Benchmarks & live E2E integration tests
python bench/generate_clips.py
python bench/bench_asr.py
python bench/bench_llm.py
python bench/bench_e2e.py
python tests/test_e2e_phase1.py
python tests/test_e2e_phase2.py
```

</details>

---

## License

Apache-2.0 — see [LICENSE](LICENSE).
