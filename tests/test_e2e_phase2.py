#!/usr/bin/env python3
"""Phase 2 live E2E verification & long-dictation Clause Pipelining benchmark."""
import asyncio
import json
import subprocess
import sys
import tempfile
import wave
from pathlib import Path

import aiohttp

from sotto.clause_pipeline import _align_clause_prefix, split_completed_sentences
from sotto.prompts import apply_snippets

ROOT = Path(__file__).resolve().parents[1]
SOTTO = str(ROOT / ".venv" / "bin" / "sotto")
SOCKET_PATH = Path.home() / ".sotto" / "sottod.sock"
AUDIO_DIR = ROOT / "bench" / "audio"


def run_unit_checks() -> None:
    print("=== 1. Unit checks (sentence splitter, alignment, snippets) ===", flush=True)
    # Must NOT split on decimals like 0.6B / 1.7B
    sents, tail = split_completed_sentences(
        "今天有三件事要做。第一，测一下 0.6B 和 1.7B 模型。第二，接上后处理"
    )
    assert sents == ["今天有三件事要做。", "第一，测一下 0.6B 和 1.7B 模型。"], sents
    assert tail == "第二，接上后处理", tail

    # Alignment tolerates minor ASR punctuation differences
    end = _align_clause_prefix(
        "今天晚上有三件事要做：第一，先把服务编出来。第二，测试一下。",
        0,
        "今天晚上有三件事要做。第一，先把服务编出来。",
    )
    assert end is not None and end > 15, f"Alignment failed: {end}"

    # Snippets exact & inline expansion
    snips = [{"trigger": "我的邮箱", "expansion": "chi@example.com"}]
    assert apply_snippets("我的邮箱。", snips) == "chi@example.com"
    assert apply_snippets("请发到我的邮箱谢谢", snips) == "请发到chi@example.com谢谢"
    print("  PASS: all deterministic unit checks passed.", flush=True)


def run_cli(*args: str) -> str:
    print(f"\n$ sotto {' '.join(args)}", flush=True)
    res = subprocess.run([SOTTO, *args], text=True, capture_output=True)
    if res.stdout:
        print(res.stdout, end="", flush=True)
    if res.stderr:
        print(res.stderr, end="", file=sys.stderr, flush=True)
    if res.returncode != 0:
        raise RuntimeError(f"CLI failed ({res.returncode}): sotto {' '.join(args)}")
    return res.stdout


async def stream_long_wav(wav_path: Path, *, pipeline: bool) -> dict:
    with wave.open(str(wav_path), "rb") as wf:
        pcm = wf.readframes(wf.getnframes())

    qs = f"?mode=clean&style=default&pipeline={'1' if pipeline else '0'}"
    connector = aiohttp.UnixConnector(path=str(SOCKET_PATH))
    previews = 0
    max_pipelined = 0
    async with aiohttp.ClientSession(connector=connector) as session:
        async with session.ws_connect(f"http://localhost/v1/dictate/stream{qs}") as ws:
            ready = await ws.receive_json()
            assert ready["type"] == "ready"
            print(
                f"\n[STREAM {wav_path.name} | pipeline={pipeline}] session={ready['session_id']}",
                flush=True,
            )

            result_box: dict = {}
            done = asyncio.Event()

            async def reader():
                nonlocal previews, max_pipelined
                async for msg in ws:
                    if msg.type != aiohttp.WSMsgType.TEXT:
                        continue
                    ev = json.loads(msg.data)
                    if ev["type"] == "preview":
                        previews += 1
                        pc = int(ev.get("pipelined_clauses", 0))
                        if pc > max_pipelined:
                            max_pipelined = pc
                            print(f"  [pipeline dispatched #{pc}] preview={ev['text'][:80]}...", flush=True)
                    elif ev["type"] == "result":
                        result_box["result"] = ev
                        done.set()
                        break
                    elif ev["type"] == "error":
                        result_box["error"] = ev
                        done.set()
                        break

            r_task = asyncio.create_task(reader())
            chunk_bytes = 3200  # 100ms chunks paced in real time
            for i in range(0, len(pcm), chunk_bytes):
                await ws.send_bytes(pcm[i : i + chunk_bytes])
                await asyncio.sleep(0.10)

            await ws.send_json({"type": "commit", "mode": "clean", "style": "default", "final_reuse": True})
            await asyncio.wait_for(done.wait(), timeout=90.0)
            r_task.cancel()

            if "error" in result_box:
                raise RuntimeError(result_box["error"])
            res = result_box["result"]
            print(
                f"  [FINAL pipeline={pipeline}] previews={previews} | timings={res['timings_ms']}\n"
                f"    CLN: {res['clean_text']}",
                flush=True,
            )
            return res


def make_cmd_audio(tmp_dir: Path) -> Path:
    aiff = tmp_dir / "cmd.aiff"
    wav = tmp_dir / "cmd.wav"
    subprocess.run(
        ["say", "-v", "Tingting", "-r", "195", "-o", str(aiff), "嗯，帮我把这段改成更简洁专业的英文邮件。"],
        check=True,
    )
    subprocess.run(
        ["ffmpeg", "-y", "-loglevel", "error", "-i", str(aiff), "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", str(wav)],
        check=True,
    )
    return wav


def main() -> None:
    run_unit_checks()
    try:
        run_cli("up", "--warm")

        # 2. Long-dictation Clause Pipelining A/B benchmark (25.14s clip!)
        long_wav = AUDIO_DIR / "04_long_list_dictation.wav"
        res_off = asyncio.run(stream_long_wav(long_wav, pipeline=False))
        res_on = asyncio.run(stream_long_wav(long_wav, pipeline=True))

        off_ms = res_off["timings_ms"]["release_e2e_ms"]
        on_ms = res_on["timings_ms"]["release_e2e_ms"]
        print(
            f"\n=== CLAUSE PIPELINE SPEEDUP (25.14s clip) ===\n"
            f"  pipeline=False: release E2E = {off_ms:.1f} ms (LLM {res_off['timings_ms']['llm_ms']} ms)\n"
            f"  pipeline=True : release E2E = {on_ms:.1f} ms (LLM {res_on['timings_ms']['llm_ms']} ms, "
            f"reused {res_on['timings_ms'].get('reused_clauses', 0)}/{res_on['timings_ms'].get('pipelined_clauses', 0)} clauses)\n"
            f"  Speedup       : {off_ms / max(on_ms, 1.0):.2f}x",
            flush=True,
        )
        assert res_on["timings_ms"].get("reused_clauses", 0) >= 1, "Expected >=1 pipelined clause reused!"
        assert on_ms < off_ms, f"Expected pipelining ({on_ms}ms) to beat non-pipelined ({off_ms}ms)!"

        # 3. Voice Command Mode (spoken WAV instruction + 2nd text instruction to verify KV cache hit!)
        with tempfile.TemporaryDirectory() as td:
            cmd_wav = make_cmd_audio(Path(td))
            run_cli(
                "cmd",
                "--text",
                "明天下午四点咱们开个会，对齐一下本地推理栈的延迟测试结果，顺便定下下周的里程碑。",
                "--file",
                str(cmd_wav),
                "--no-copy",
            )
        run_cli(
            "cmd",
            "--text",
            "Sotto is a local voice dictation tool built on Apple Silicon using sglang-omni native MLX ASR and a KV-cached MLX LLM worker for low-latency bilingual cleanup.",
            "--instruction",
            "Summarize this into one punchy GitHub tagline under 15 words.",
            "--no-copy",
        )

        # 4. Style presets (chat vs email)
        short_wav = AUDIO_DIR / "01_short_bilingual.wav"
        run_cli("file", str(short_wav), "--style", "chat")
        run_cli("file", str(short_wav), "--style", "email")

        # 5. Snippets CRUD + live expansion check
        run_cli("snippet", "add", "Slack Omni", "sglang-omni")
        run_cli("snippet", "list")
        out_snip = run_cli("file", str(short_wav), "--style", "default")
        assert "sglang-omni" in out_snip, f"Expected snippet expansion to sglang-omni, got:\n{out_snip}"
        run_cli("snippet", "rm", "Slack Omni")

        run_cli("status")
        run_cli("history", "-n", "8")
    finally:
        run_cli("down")


if __name__ == "__main__":
    main()
