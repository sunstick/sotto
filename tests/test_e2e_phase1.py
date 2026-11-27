#!/usr/bin/env python3
"""Live Phase-1 end-to-end verification of sottod, sglang_omni_mlx /v1/realtime,
and persistent KV-prefix-cached Stage-2 LLM cleanup."""
import asyncio
import json
import subprocess
import sys
import wave
from pathlib import Path

import aiohttp

ROOT = Path(__file__).resolve().parents[1]
SOTTO = str(ROOT / ".venv" / "bin" / "sotto")
SOCKET_PATH = Path.home() / ".sotto" / "sottod.sock"
AUDIO_DIR = ROOT / "bench" / "audio"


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


async def stream_wav_realtime(wav_path: Path, mode: str = "clean", pace_realtime: bool = True) -> dict:
    with wave.open(str(wav_path), "rb") as wf:
        assert wf.getnchannels() == 1 and wf.getframerate() == 16000 and wf.getsampwidth() == 2
        pcm = wf.readframes(wf.getnframes())

    connector = aiohttp.UnixConnector(path=str(SOCKET_PATH))
    previews: list[str] = []
    async with aiohttp.ClientSession(connector=connector) as session:
        async with session.ws_connect(f"http://localhost/v1/dictate/stream?mode={mode}") as ws:
            ready = await ws.receive_json()
            assert ready["type"] == "ready", f"Unexpected ready: {ready}"
            print(f"\n[STREAM {wav_path.name}] session_id={ready['session_id']}", flush=True)

            result_box: dict = {}
            done = asyncio.Event()

            async def reader():
                async for msg in ws:
                    if msg.type != aiohttp.WSMsgType.TEXT:
                        continue
                    ev = json.loads(msg.data)
                    if ev["type"] == "preview":
                        previews.append(ev["text"])
                        print(f"  [preview #{len(previews)}] {ev['text']}", flush=True)
                    elif ev["type"] == "result":
                        result_box["result"] = ev
                        done.set()
                        break
                    elif ev["type"] == "error":
                        result_box["error"] = ev
                        done.set()
                        break

            r_task = asyncio.create_task(reader())
            chunk_bytes = 3200  # 100ms of 16kHz int16 mono
            for i in range(0, len(pcm), chunk_bytes):
                await ws.send_bytes(pcm[i : i + chunk_bytes])
                if pace_realtime:
                    await asyncio.sleep(0.10)

            await ws.send_json({"type": "commit", "mode": mode, "final_reuse": True})
            await asyncio.wait_for(done.wait(), timeout=60.0)
            r_task.cancel()

            if "error" in result_box:
                raise RuntimeError(f"Stream error: {result_box['error']}")
            res = result_box["result"]
            print(
                f"  [FINAL] previews={len(previews)} | timings={res['timings_ms']}\n"
                f"    RAW: {res['raw_text']}\n"
                f"    CLN: {res['clean_text']}",
                flush=True,
            )
            assert len(previews) >= 1, "Expected at least 1 live preview event!"
            assert res["clean_text"], "Expected non-empty cleaned output!"
            return res


def main() -> None:
    try:
        # 1. Start daemon & warm models (including KV prefix cache!)
        run_cli("up", "--warm")

        # 2. Seed dictionary terms used by benchmark clips
        for term in ("local daemon", "Unix socket", "Slack", "README", "PR", "C++"):
            run_cli("dict", "add", term)
        run_cli("dict", "list")

        # 3. File mode tests (verifies KV prefix cache hit + new minimal-edit prompt!)
        run_cli("file", str(AUDIO_DIR / "01_short_bilingual.wav"), "--mode", "clean")
        run_cli("file", str(AUDIO_DIR / "02_filler_self_correct.wav"), "--mode", "clean")
        run_cli("file", str(AUDIO_DIR / "05_english_self_correct.wav"), "--mode", "clean")
        run_cli("file", str(AUDIO_DIR / "01_short_bilingual.wav"), "--mode", "raw")

        # 4. Realtime streaming WS tests (real-time 100ms chunks -> live preview -> Final Reuse!)
        asyncio.run(stream_wav_realtime(AUDIO_DIR / "01_short_bilingual.wav", mode="clean"))
        asyncio.run(stream_wav_realtime(AUDIO_DIR / "02_filler_self_correct.wav", mode="clean"))

        # 5. History + Status + Manual LLM Unload memory verification
        run_cli("history", "-n", "10")
        run_cli("status")
        run_cli("unload", "--target", "llm")
        run_cli("status")
    finally:
        # Always leave daemon cleanly stopped at end of test
        run_cli("down")


if __name__ == "__main__":
    main()
