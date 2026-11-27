#!/usr/bin/env python3
"""Benchmark sglang-omni native C++ MLX ASR servers on Apple Silicon."""
import json
import os
import signal
import subprocess
import time
import urllib.request
from pathlib import Path
from huggingface_hub import snapshot_download

ROOT = Path(__file__).resolve().parents[1]
BIN_DIR = ROOT / ".runtime" / "bin"
MANIFEST_PATH = ROOT / "bench" / "audio" / "manifest.json"
RESULTS_DIR = ROOT / "bench" / "results"
RESULTS_DIR.mkdir(parents=True, exist_ok=True)

PORT = 18081
BASE_URL = f"http://127.0.0.1:{PORT}"

HOTWORD_PROMPT = (
    "常用技术词与专有名词: sglang-omni, Qwen3-ASR, MLX, local daemon, "
    "Unix socket, OpenAI-compatible, inference stack, Slack, PR, unload, "
    "Apple Silicon, 4-bit quantized, README, C++"
)


def get_rss_mb(pid: int) -> float:
    try:
        out = subprocess.check_output(["ps", "-o", "rss=", "-p", str(pid)], text=True).strip()
        return round(int(out) / 1024.0, 1) if out else 0.0
    except Exception:
        return 0.0


def wait_health(timeout_s: float = 120.0) -> float:
    t0 = time.perf_counter()
    while time.perf_counter() - t0 < timeout_s:
        try:
            with urllib.request.urlopen(f"{BASE_URL}/health", timeout=1.0) as resp:
                if resp.status == 200:
                    return time.perf_counter() - t0
        except Exception:
            time.sleep(0.1)
    raise TimeoutError(f"Server did not become healthy within {timeout_s}s")


def post_multipart_wav(wav_path: Path, extra_fields: dict[str, str]) -> tuple[dict, float]:
    boundary = "----SottoBenchBoundary987654321"
    parts: list[bytes] = []
    for k, v in extra_fields.items():
        parts.append(
            f"--{boundary}\r\n"
            f'Content-Disposition: form-data; name="{k}"\r\n\r\n'
            f"{v}\r\n".encode("utf-8")
        )
    wav_bytes = wav_path.read_bytes()
    parts.append(
        f"--{boundary}\r\n"
        f'Content-Disposition: form-data; name="file"; filename="{wav_path.name}"\r\n'
        f"Content-Type: audio/wav\r\n\r\n".encode("utf-8")
        + wav_bytes
        + b"\r\n"
    )
    parts.append(f"--{boundary}--\r\n".encode("utf-8"))
    body = b"".join(parts)

    req = urllib.request.Request(
        f"{BASE_URL}/v1/audio/transcriptions",
        data=body,
        headers={"Content-Type": f"multipart/form-data; boundary={boundary}"},
        method="POST",
    )
    t0 = time.perf_counter()
    with urllib.request.urlopen(req, timeout=120.0) as resp:
        raw = resp.read().decode("utf-8")
    elapsed_ms = (time.perf_counter() - t0) * 1000.0
    return json.loads(raw), elapsed_ms


def run_benchmark(name: str, cmd: list[str], clips: list[dict], variants: list[tuple[str, dict[str, str]]]):
    print(f"\n==================== {name} ====================", flush=True)
    print("CMD:", " ".join(cmd), flush=True)
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        startup_s = wait_health(120.0)
        idle_rss = get_rss_mb(proc.pid)
        print(f"Ready in {startup_s:.2f}s | Idle RSS: {idle_rss:.1f} MB", flush=True)

        # Warmup on clip 0
        _, warm_ms = post_multipart_wav(Path(clips[0]["wav"]), variants[0][1])
        warm_rss = get_rss_mb(proc.pid)
        print(f"Warmup: {warm_ms:.0f} ms | Post-warmup RSS: {warm_rss:.1f} MB", flush=True)

        variant_results = {}
        peak_rss = max(idle_rss, warm_rss)
        for v_name, fields in variants:
            print(f"\n  --- Variant: {v_name} ---", flush=True)
            rows = []
            for clip in clips:
                res, ms = post_multipart_wav(Path(clip["wav"]), fields)
                rss = get_rss_mb(proc.pid)
                peak_rss = max(peak_rss, rss)
                text = res.get("text", "").strip()
                rtf = (ms / 1000.0) / clip["duration_s"]
                print(
                    f"  [{clip['id']}] {clip['duration_s']:5.2f}s -> {ms:6.0f} ms "
                    f"(RTF {rtf:.3f}, RSS {rss:.0f} MB)\n    OUT: {text}",
                    flush=True,
                )
                rows.append({
                    "id": clip["id"],
                    "duration_s": clip["duration_s"],
                    "latency_ms": round(ms, 1),
                    "rtf": round(rtf, 4),
                    "rss_mb": rss,
                    "text": text,
                })
            avg_ms = round(sum(r["latency_ms"] for r in rows) / len(rows), 1)
            avg_rtf = round(sum(r["rtf"] for r in rows) / len(rows), 4)
            variant_results[v_name] = {
                "avg_latency_ms": avg_ms,
                "avg_rtf": avg_rtf,
                "clips": rows,
            }

        return {
            "name": name,
            "startup_s": round(startup_s, 2),
            "idle_rss_mb": idle_rss,
            "peak_rss_mb": peak_rss,
            "variants": variant_results,
        }
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()


def main():
    clips = json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))

    qwen06_dir = snapshot_download("mlx-community/Qwen3-ASR-0.6B-4bit", local_files_only=True)
    qwen17_dir = snapshot_download("mlx-community/Qwen3-ASR-1.7B-4bit", local_files_only=True)
    sensevoice_dir = snapshot_download("mlx-community/SenseVoiceSmall", local_files_only=True)
    whisper_dir = str(ROOT / "bench" / "models" / "whisper-large-v3-turbo")

    configs = [
        (
            "Qwen3-ASR-0.6B-4bit (sglang_omni_mlx)",
            [
                str(BIN_DIR / "qwen3_asr_server"),
                "--model-kind", "qwen3_asr",
                "--model-path", qwen06_dir,
                "--host", "127.0.0.1",
                "--port", str(PORT),
                "--cache-limit-mb", "256",
            ],
            [
                ("default", {}),
                ("with_hotwords", {"prompt": HOTWORD_PROMPT}),
            ],
        ),
        (
            "Qwen3-ASR-1.7B-4bit (sglang_omni_mlx)",
            [
                str(BIN_DIR / "qwen3_asr_server"),
                "--model-kind", "qwen3_asr",
                "--model-path", qwen17_dir,
                "--host", "127.0.0.1",
                "--port", str(PORT),
                "--cache-limit-mb", "256",
            ],
            [
                ("default", {}),
                ("with_hotwords", {"prompt": HOTWORD_PROMPT}),
            ],
        ),
        (
            "SenseVoiceSmall (sglang_omni_mlx)",
            [
                str(BIN_DIR / "sensevoice_server"),
                "--model-path", sensevoice_dir,
                "--host", "127.0.0.1",
                "--port", str(PORT),
            ],
            [
                ("default_itn", {"use_itn": "true"}),
            ],
        ),
        (
            "Whisper-large-v3-turbo (sglang_omni_mlx)",
            [
                str(BIN_DIR / "whisper_server"),
                "--model-path", whisper_dir,
                "--host", "127.0.0.1",
                "--port", str(PORT),
            ],
            [
                ("auto_lang", {}),
                ("zh_hint", {"language": "zh"}),
            ],
        ),
    ]

    all_results = []
    for name, cmd, variants in configs:
        try:
            all_results.append(run_benchmark(name, cmd, clips, variants))
        except Exception as e:
            print(f"ERROR benchmarking {name}: {e}", flush=True)
            all_results.append({"name": name, "error": str(e)})

    out_path = RESULTS_DIR / "asr_results.json"
    out_path.write_text(json.dumps(all_results, ensure_ascii=False, indent=2), encoding="utf-8")
    print(f"\nSaved ASR benchmark results to {out_path}")


if __name__ == "__main__":
    main()
