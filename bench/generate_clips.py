#!/usr/bin/env python3
"""Generate 16kHz mono PCM WAV benchmark clips for bilingual dictation testing."""
import json
import subprocess
from pathlib import Path

OUT_DIR = Path(__file__).resolve().parent / "audio"
OUT_DIR.mkdir(parents=True, exist_ok=True)

CLIPS = [
    {
        "id": "01_short_bilingual",
        "voice": "Tingting",
        "rate": 195,
        "spoken": "帮我把本地语音输入的 inference stack 迁到 sglang omni 上。",
        "expected_clean": "帮我把本地语音输入的 inference stack 迁到 sglang-omni 上。",
        "category": "short_code_switch",
    },
    {
        "id": "02_filler_self_correct",
        "voice": "Tingting",
        "rate": 195,
        "spoken": "嗯，那个，明天下午三点，哦不对，四点吧，我们在 Slack 上 sync 一下 Qwen3 ASR 和 MLX 的延迟测试结果。",
        "expected_clean": "明天下午四点，我们在 Slack 上 sync 一下 Qwen3-ASR 和 MLX 的延迟测试结果。",
        "category": "filler_and_self_correction",
    },
    {
        "id": "03_tech_code_switch",
        "voice": "Tingting",
        "rate": 200,
        "spoken": "这个 PR 的核心改动是加了一个 local daemon，通过 Unix socket 暴露 OpenAI compatible 的接口，支持模型空闲自动 unload，避免占用太多内存。",
        "expected_clean": "这个 PR 的核心改动是加了一个 local daemon，通过 Unix socket 暴露 OpenAI-compatible 接口，支持模型空闲自动 unload，避免占用太多内存。",
        "category": "medium_tech_code_switch",
    },
    {
        "id": "04_long_list_dictation",
        "voice": "Tingting",
        "rate": 200,
        "spoken": "今天晚上有三件事要做。第一，先把 sglang omni 的原生 C++ MLX 服务编出来，跑通本地转写。第二，嗯，测一下 0.6B 和 1.7B 模型在中英混说场景下的准确率和内存占用。第三，就是把后处理的小模型也接进来，看看端到端延迟能不能压到一秒以内。",
        "expected_clean": "今天晚上有三件事要做：\n1. 先把 sglang-omni 的原生 C++ MLX 服务编出来，跑通本地转写。\n2. 测一下 0.6B 和 1.7B 模型在中英混说场景下的准确率和内存占用。\n3. 把后处理的小模型也接进来，看看端到端延迟能不能压到一秒以内。",
        "category": "long_structured_list",
    },
    {
        "id": "05_english_self_correct",
        "voice": "Samantha",
        "rate": 185,
        "spoken": "Uh, can you please update the README to mention that we use, wait no, that we recommend 4-bit quantized models on Apple Silicon with 16 gigabytes of unified memory?",
        "expected_clean": "Can you please update the README to mention that we recommend 4-bit quantized models on Apple Silicon with 16GB of unified memory?",
        "category": "english_filler_self_correction",
    },
]

manifest = []
for clip in CLIPS:
    aiff = OUT_DIR / f"{clip['id']}.aiff"
    wav = OUT_DIR / f"{clip['id']}.wav"
    subprocess.run(
        ["say", "-v", clip["voice"], "-r", str(clip["rate"]), "-o", str(aiff), clip["spoken"]],
        check=True,
    )
    subprocess.run(
        [
            "ffmpeg", "-y", "-loglevel", "error",
            "-i", str(aiff),
            "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le",
            str(wav),
        ],
        check=True,
    )
    aiff.unlink()
    dur = float(
        subprocess.check_output(
            [
                "ffprobe", "-v", "error", "-show_entries", "format=duration",
                "-of", "default=noprint_wrappers=1:nokey=1", str(wav),
            ],
            text=True,
        ).strip()
    )
    entry = {**clip, "wav": str(wav), "duration_s": round(dur, 2)}
    manifest.append(entry)
    print(f"Generated {wav.name}: {dur:.2f}s")

(OUT_DIR / "manifest.json").write_text(
    json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8"
)
print(f"Wrote manifest with {len(manifest)} clips.")
