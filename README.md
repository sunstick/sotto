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
  <a href="#faq--uninstall">FAQ &amp; Uninstall</a> ·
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

**Requirements:** Apple Silicon Mac (`M1` / `M2` / `M3` / `M4`) · macOS 14+ · 16 GB RAM recommended (8 GB supported via Low-RAM Mode) · ~4 GB free disk space.

### Option 1 · Download `.dmg` Installer (Recommended)

Zero Homebrew, zero Python, zero Xcode, and zero compiling required.

1. Download the latest **`Sotto-v*-arm64.dmg`** from [**GitHub Releases**](https://github.com/sunstick/sotto/releases/latest).
2. Open the `.dmg` and drag **Sotto** into **`/Applications`** (or **`~/Applications`** on non-admin corporate Macs).
3. **First launch** — clear macOS Gatekeeper's unsigned-app quarantine flag once and open Sotto:
   ```bash
   xattr -cr /Applications/Sotto.app 2>/dev/null || xattr -cr ~/Applications/Sotto.app
   open -a Sotto
   ```
4. Click the **`waveform`** icon in the top macOS menu bar:
   - Click **Grant** to allow **Microphone** access.
   - Click **Grant Accessibility** for single-key hold-to-talk + auto-paste (personal Mac), **or** click **Use Clipboard Mode** on locked-down corporate / MDM Macs (uses zero-permission **`⌥ + Space`** + ready chime + `⌘V`).
   - Click **Start & Warm** — on first run, Sotto downloads ~3 GB of quantized local models once into `~/.cache/huggingface/hub`.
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

- **Slow HuggingFace connection / Mainland China**: prefix with `HF_ENDPOINT=https://hf-mirror.com bash scripts/install.sh`.
- **Add `sotto` CLI to `PATH`**:
  ```bash
  mkdir -p ~/.local/bin && ln -sf "$(pwd)/.venv/bin/sotto" ~/.local/bin/sotto
  ```
- **Package a self-contained `.dmg`**:
  ```bash
  bash macos/scripts/build_dmg.sh
  ```
- **Keep macOS permissions across local rebuilds**: ad-hoc signatures reset TCC permissions on recompile. Create a self-signed **Code Signing** certificate named `Sotto Dev` in **Keychain Access → Certificate Assistant → Create a Certificate…**, then run `bash macos/scripts/build_app.sh --install`.
- **Reclaim ~400 MB of C++/Swift build intermediates**: `rm -rf .build macos/.build`.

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
- **Dictionary & Snippets…** — Add custom names, acronyms, technical jargon (supports comma-separated bulk input), or voice expansion triggers (e.g. `"my email"` → `"you@example.com"`). Takes effect immediately with no restart.
- **Hotkey** — Choose single-modifier **Right `⌥` / `Fn` / Right `⌘`** (with Accessibility) or zero-permission **`⌥ + Space` / `⌃ + Space`**.
- **Mode** — **Clean (LLM)** for smart filler/disfluency cleanup, or **Raw (Fast)** for instant ~250 ms verbatim transcription.
- **Style** — **Auto (by App)** adapts tone automatically:
  - Slack, Lark, Messages, WeChat, Discord → `chat`
  - Mail, Outlook, Spark → `email`
  - Cursor, VS Code, Terminal, Ghostty, iTerm2 → `code`
  - Everything else → `default`
- **Memory & History** — Click **Unload LLM** (drops memory from ~3.3 GB to ~0.8 GB) or **Stop** anytime (models also auto-unload after 10–20 min idle). Click any recent item to copy it again.

---

## FAQ & Uninstall

- **macOS says *"Sotto is damaged"* or *"Apple could not verify Sotto"***  
  Sotto is an open-source indie build without a paid Apple notarization certificate. Run `xattr -cr /Applications/Sotto.app` (or `~/Applications/Sotto.app`) once in Terminal, then open it again.

- **Corporate / MDM Mac without admin access or Accessibility permission**  
  Drag `Sotto.app` into `~/Applications` instead of `/Applications`, then click **Use Clipboard Mode** in the menu bar. Sotto will use Carbon `RegisterEventHotKey` (`⌥ + Space`) with zero system permissions required.

- **Low-RAM Mode for 8 GB Macs (~2.3 GB instead of ~3.4 GB)**  
  Set `"llm_model_repo": "mlx-community/Qwen3-1.7B-4bit"` in `~/.sotto/config.json`, then click **Stop** → **Start & Warm** in the menu bar (switch back to `"mlx-community/Qwen3-4B-Instruct-2507-4bit"` anytime).

- **Uninstall completely**  
  ```bash
  curl -fsSL -X POST http://127.0.0.1:18765/v1/shutdown 2>/dev/null || true
  osascript -e 'tell application "Sotto" to quit' 2>/dev/null || true
  rm -rf /Applications/Sotto.app ~/Applications/Sotto.app ~/.sotto
  # Optional: also delete cached HuggingFace models (~3 GB)
  # rm -rf ~/.cache/huggingface/hub/models--mlx-community--Qwen3-*
  ```

---

## Under the Hood

Sotto pairs [`sglang-omni`](https://github.com/sgl-project/sglang-omni)'s native C++ MLX speech runtime (`qwen3_asr_server`) with a KV-prefix-cached MLX LLM worker (`sotto.llm_worker`), coordinated by a lightweight local daemon (`sottod`) serving both `Sotto.app` (`127.0.0.1:18765`) and the `sotto` CLI (`~/.sotto/sottod.sock`).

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
<summary>CLI Reference &amp; Reproducing Benchmarks</summary>

> Note: macOS binds CLI microphone permission to the host terminal app (`tmux` may attach to the wrong host); prefer **`Sotto.app`** for everyday dictation.

```bash
# Daemon lifecycle & model selection
sotto up --warm
sotto up --llm-model mlx-community/Qwen3-1.7B-4bit   # 8 GB Low-RAM profile
sotto status
sotto unload --target llm
sotto down

# Personal dictionary & voice snippets (shared with Sotto.app in ~/.sotto/sotto.db)
sotto dict add "sglang-omni"
sotto dict list
sotto snippet add "my email" "you@example.com"
sotto snippet list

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
