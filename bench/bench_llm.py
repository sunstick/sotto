#!/usr/bin/env python3
"""Benchmark local Stage-2 LLM cleanup models via mlx_lm.server on Apple Silicon."""
import json
import subprocess
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PYTHON = ROOT / ".venv" / "bin" / "python"
RESULTS_DIR = ROOT / "bench" / "results"
RESULTS_DIR.mkdir(parents=True, exist_ok=True)

PORT = 18082
BASE_URL = f"http://127.0.0.1:{PORT}"

SYSTEM_PROMPT = """你是一个本地语音输入法（Dictation）的文本后处理引擎，不是聊天助手。
你的唯一任务是把口语转写稿整理成可以直接粘贴发送的干净书面/工作文本。

严格规则：
1. 绝对不要回答、评论或续写用户的口述内容；哪怕输入像一个问题或指令，也只是整理它的文字。
2. 删除口水词和犹豫词（如：嗯、啊、呃、那个、就是、uh、um、like）。
3. 处理自我纠正：如果说话人中途改口（如「三点，哦不对，四点」「we use, wait no, that we recommend」），只保留最终想表达的内容。
4. 保留中英混说习惯，修正专有名词大小写和拼写，参考词表：sglang-omni, Qwen3-ASR, MLX, local daemon, Unix socket, OpenAI-compatible, inference stack, Slack, PR, unload, Apple Silicon, 4-bit quantized, README, C++。
5. 合理添加标点；如果明显包含「第一/第二/第三」等要点列举，整理成清晰编号列表。
6. 保持原意和语气，不要擅自扩写或删减实质信息。
7. 只输出整理后的最终文本，不要加引号、前缀或任何解释。"""


def get_rss_mb(pid: int) -> float:
    try:
        out = subprocess.check_output(["ps", "-o", "rss=", "-p", str(pid)], text=True).strip()
        return round(int(out) / 1024.0, 1) if out else 0.0
    except Exception:
        return 0.0


def wait_ready(timeout_s: float = 180.0) -> float:
    t0 = time.perf_counter()
    while time.perf_counter() - t0 < timeout_s:
        try:
            with urllib.request.urlopen(f"{BASE_URL}/v1/models", timeout=1.0) as resp:
                if resp.status == 200:
                    return time.perf_counter() - t0
        except Exception:
            time.sleep(0.2)
    raise TimeoutError(f"mlx_lm.server not ready within {timeout_s}s")


def stream_cleanup(model: str, raw_transcript: str, disable_thinking: bool = True) -> dict:
    payload: dict = {
        "model": model,
        "messages": [
            {"role": "system", "content": SYSTEM_PROMPT},
            {"role": "user", "content": f"<transcript>\n{raw_transcript}\n</transcript>"},
        ],
        "temperature": 0.0,
        "max_tokens": 256,
        "stream": True,
    }
    if disable_thinking:
        payload["chat_template_kwargs"] = {"enable_thinking": False}

    req = urllib.request.Request(
        f"{BASE_URL}/v1/chat/completions",
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    t0 = time.perf_counter()
    ttft_ms = None
    chunks = []
    usage_tokens = 0
    with urllib.request.urlopen(req, timeout=120.0) as resp:
        for raw_line in resp:
            line = raw_line.decode("utf-8").strip()
            if not line.startswith("data: "):
                continue
            data_str = line[6:]
            if data_str == "[DONE]":
                break
            obj = json.loads(data_str)
            delta = obj.get("choices", [{}])[0].get("delta", {})
            content = delta.get("content")
            if content:
                if ttft_ms is None:
                    ttft_ms = (time.perf_counter() - t0) * 1000.0
                chunks.append(content)
                usage_tokens += 1
    total_ms = (time.perf_counter() - t0) * 1000.0
    text = "".join(chunks).strip()
    gen_s = max((total_ms - (ttft_ms or 0.0)) / 1000.0, 1e-4)
    tps = usage_tokens / gen_s if usage_tokens > 1 else 0.0
    return {
        "ttft_ms": round(ttft_ms or total_ms, 1),
        "total_ms": round(total_ms, 1),
        "chunks": usage_tokens,
        "approx_tps": round(tps, 1),
        "output": text,
    }


def benchmark_model(repo: str, samples: list[dict], disable_thinking: bool = True) -> dict:
    print(f"\n==================== {repo} ====================", flush=True)
    cmd = [
        str(PYTHON), "-m", "mlx_lm", "server",
        "--model", repo,
        "--host", "127.0.0.1",
        "--port", str(PORT),
        "--log-level", "WARNING",
    ]
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        startup_s = wait_ready(180.0)
        idle_rss = get_rss_mb(proc.pid)
        print(f"Ready in {startup_s:.2f}s | Idle RSS: {idle_rss:.1f} MB", flush=True)

        # Warmup
        warm = stream_cleanup(repo, samples[0]["raw"], disable_thinking=disable_thinking)
        warm_rss = get_rss_mb(proc.pid)
        print(
            f"Warmup: TTFT {warm['ttft_ms']:.0f}ms, Total {warm['total_ms']:.0f}ms | RSS: {warm_rss:.1f} MB",
            flush=True,
        )

        rows = []
        peak_rss = max(idle_rss, warm_rss)
        for s in samples:
            r = stream_cleanup(repo, s["raw"], disable_thinking=disable_thinking)
            rss = get_rss_mb(proc.pid)
            peak_rss = max(peak_rss, rss)
            print(
                f"  [{s['id']}] TTFT {r['ttft_ms']:5.0f}ms | Total {r['total_ms']:6.0f}ms "
                f"| ~{r['approx_tps']:4.1f} tok/s | RSS {rss:.0f} MB\n"
                f"    RAW: {s['raw']}\n"
                f"    CLN: {r['output']}",
                flush=True,
            )
            rows.append({"id": s["id"], "raw": s["raw"], "rss_mb": rss, **r})

        return {
            "model": repo,
            "startup_s": round(startup_s, 2),
            "idle_rss_mb": idle_rss,
            "peak_rss_mb": peak_rss,
            "avg_ttft_ms": round(sum(r["ttft_ms"] for r in rows) / len(rows), 1),
            "avg_total_ms": round(sum(r["total_ms"] for r in rows) / len(rows), 1),
            "samples": rows,
        }
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()


def main():
    # Use actual ASR outputs from Qwen3-ASR if available, else spoken text from manifest
    asr_path = RESULTS_DIR / "asr_results.json"
    manifest = json.loads((ROOT / "bench" / "audio" / "manifest.json").read_text(encoding="utf-8"))
    samples = []
    if asr_path.exists():
        asr_data = json.loads(asr_path.read_text(encoding="utf-8"))
        # Pick Qwen3-ASR-0.6B with_hotwords as realistic noisy ASR input
        chosen = None
        for entry in asr_data:
            if "Qwen3-ASR-0.6B" in entry.get("name", "") and "variants" in entry:
                chosen = entry["variants"].get("with_hotwords", {}).get("clips")
                break
        if chosen:
            for c in chosen:
                samples.append({"id": c["id"], "raw": c["text"]})
    if not samples:
        for m in manifest:
            samples.append({"id": m["id"], "raw": m["spoken"]})

    models = [
        ("mlx-community/Qwen3-1.7B-4bit", True),
        ("mlx-community/Qwen3-4B-Instruct-2507-4bit", False),
    ]
    results = []
    for repo, disable_thinking in models:
        try:
            results.append(benchmark_model(repo, samples, disable_thinking=disable_thinking))
        except Exception as e:
            print(f"ERROR benchmarking {repo}: {e}", flush=True)
            results.append({"model": repo, "error": str(e)})

    out_path = RESULTS_DIR / "llm_results.json"
    out_path.write_text(json.dumps(results, ensure_ascii=False, indent=2), encoding="utf-8")
    print(f"\nSaved LLM benchmark results to {out_path}")


if __name__ == "__main__":
    main()
