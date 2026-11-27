"""Process supervisor and HTTP/WS client for sglang_omni_mlx native ASR servers."""
from __future__ import annotations

import asyncio
import base64
import json
import re
import subprocess
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import aiohttp
from huggingface_hub import snapshot_download


def get_process_memory(pid: int | None) -> dict[str, float | None]:
    """Return CPU RSS and macOS unified memory footprint (MB) for a PID."""
    if not pid:
        return {"rss_mb": None, "footprint_mb": None}
    rss_mb: float | None = None
    footprint_mb: float | None = None
    try:
        out = subprocess.check_output(["ps", "-o", "rss=", "-p", str(pid)], text=True).strip()
        if out:
            rss_mb = round(int(out) / 1024.0, 1)
    except Exception:
        pass
    try:
        out = subprocess.check_output(
            ["top", "-l", "1", "-pid", str(pid), "-stats", "pid,mem"],
            text=True,
        )
        for line in out.splitlines():
            m = re.match(rf"^\s*{pid}\s+([0-9.]+)([KMG])[+-]?", line)
            if m:
                val, unit = float(m.group(1)), m.group(2)
                if unit == "G":
                    footprint_mb = round(val * 1024.0, 1)
                elif unit == "M":
                    footprint_mb = round(val, 1)
                elif unit == "K":
                    footprint_mb = round(val / 1024.0, 1)
                break
    except Exception:
        pass
    return {"rss_mb": rss_mb, "footprint_mb": footprint_mb}


@dataclass
class SupervisedEndpoint:
    host: str
    port: int
    pid: int
    model_name: str
    startup_s: float

    @property
    def base_url(self) -> str:
        return f"http://{self.host}:{self.port}"

    @property
    def ws_realtime_url(self) -> str:
        return f"ws://{self.host}:{self.port}/v1/realtime"


class ASRSupervisor:
    """Manages `qwen3_asr_server --supervised` lifecycle with lazy startup and idle unload."""

    def __init__(
        self,
        *,
        binary_path: str,
        model_repo: str,
        cache_limit_mb: int = 256,
        decode_interval_ms: int = 500,
        first_decode_ms: int = 600,
        max_segment_seconds: float = 25.0,
    ) -> None:
        self.binary_path = binary_path
        self.model_repo = model_repo
        self.cache_limit_mb = cache_limit_mb
        self.decode_interval_ms = decode_interval_ms
        self.first_decode_ms = first_decode_ms
        self.max_segment_seconds = max_segment_seconds

        self._proc: asyncio.subprocess.Process | None = None
        self._endpoint: SupervisedEndpoint | None = None
        self._lock = asyncio.Lock()
        self.last_used_at: float = 0.0

    @property
    def is_running(self) -> bool:
        return self._proc is not None and self._proc.returncode is None and self._endpoint is not None

    def status(self) -> dict[str, Any]:
        if not self.is_running or self._endpoint is None:
            return {
                "state": "cold",
                "model": self.model_repo,
                "pid": None,
                "port": None,
                "memory": {"rss_mb": None, "footprint_mb": None},
            }
        return {
            "state": "warm",
            "model": self.model_repo,
            "pid": self._endpoint.pid,
            "port": self._endpoint.port,
            "startup_s": self._endpoint.startup_s,
            "idle_s": round(max(0.0, time.time() - self.last_used_at), 1),
            "memory": get_process_memory(self._endpoint.pid),
        }

    def _resolve_model_dir(self) -> str:
        p = Path(self.model_repo)
        if p.exists():
            return str(p)
        try:
            return snapshot_download(self.model_repo, local_files_only=True)
        except Exception:
            return snapshot_download(self.model_repo)

    async def ensure_started(self) -> SupervisedEndpoint:
        async with self._lock:
            if self.is_running and self._endpoint is not None:
                self.last_used_at = time.time()
                return self._endpoint

            model_dir = await asyncio.to_thread(self._resolve_model_dir)
            cmd = [
                self.binary_path,
                "--supervised",
                "--model-kind", "qwen3_asr",
                "--model-path", model_dir,
                "--host", "127.0.0.1",
                "--port", "0",
                "--cache-limit-mb", str(self.cache_limit_mb),
                "--decode-interval-ms", str(self.decode_interval_ms),
                "--first-decode-ms", str(self.first_decode_ms),
                "--max-segment-seconds", str(self.max_segment_seconds),
            ]
            self._proc = await asyncio.create_subprocess_exec(
                *cmd,
                stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
            )
            assert self._proc.stdout is not None
            try:
                raw_line = await asyncio.wait_for(self._proc.stdout.readline(), timeout=60.0)
            except asyncio.TimeoutError as exc:
                await self._force_kill()
                raise RuntimeError("Timed out waiting for qwen3_asr_server ready event") from exc

            if not raw_line:
                err = ""
                if self._proc.stderr is not None:
                    err = (await self._proc.stderr.read()).decode("utf-8", errors="replace")
                await self._force_kill()
                raise RuntimeError(f"qwen3_asr_server exited prematurely: {err}")

            event = json.loads(raw_line.decode("utf-8"))
            if event.get("event") != "ready":
                await self._force_kill()
                raise RuntimeError(f"qwen3_asr_server failed to start: {event}")

            self._endpoint = SupervisedEndpoint(
                host=event["host"],
                port=int(event["port"]),
                pid=int(event.get("server_pid", self._proc.pid)),
                model_name=str(event.get("model_name", self.model_repo)),
                startup_s=float(event.get("startup_s", 0.0)),
            )
            self.last_used_at = time.time()
            return self._endpoint

    async def stop(self) -> None:
        async with self._lock:
            if self._proc is None:
                return
            if self._proc.returncode is None and self._proc.stdin is not None:
                try:
                    self._proc.stdin.write(b'{"command":"shutdown"}\n')
                    await self._proc.stdin.drain()
                    await asyncio.wait_for(self._proc.wait(), timeout=3.0)
                except Exception:
                    await self._force_kill()
            self._proc = None
            self._endpoint = None

    async def _force_kill(self) -> None:
        if self._proc is not None and self._proc.returncode is None:
            self._proc.terminate()
            try:
                await asyncio.wait_for(self._proc.wait(), timeout=2.0)
            except asyncio.TimeoutError:
                self._proc.kill()
                await self._proc.wait()
        self._proc = None
        self._endpoint = None

    async def transcribe_wav_bytes(
        self,
        wav_bytes: bytes,
        *,
        prompt: str = "",
        language: str | None = None,
        realtime_session: str | None = None,
        guess_auto_language: bool = False,
    ) -> tuple[str, float]:
        ep = await self.ensure_started()
        form = aiohttp.FormData()
        if prompt:
            form.add_field("prompt", prompt)
        if language:
            form.add_field("language", language)
        if realtime_session:
            form.add_field("realtime_session", realtime_session)
        if guess_auto_language:
            form.add_field("guess_auto_language", "true")
        form.add_field("file", wav_bytes, filename="audio.wav", content_type="audio/wav")

        t0 = time.perf_counter()
        async with aiohttp.ClientSession() as session:
            async with session.post(
                f"{ep.base_url}/v1/audio/transcriptions",
                data=form,
                timeout=aiohttp.ClientTimeout(total=120),
            ) as resp:
                if resp.status != 200:
                    body = await resp.text()
                    raise RuntimeError(f"ASR HTTP {resp.status}: {body}")
                data = await resp.json()
        ms = (time.perf_counter() - t0) * 1000.0
        self.last_used_at = time.time()
        return str(data.get("text", "")).strip(), round(ms, 1)

    async def open_realtime(
        self,
        session: aiohttp.ClientSession,
        *,
        final_prompt: str = "",
        language: str | None = None,
    ) -> tuple[aiohttp.ClientWebSocketResponse, str]:
        """Connect to qwen3_asr_server `/v1/realtime` and complete `session.update`."""
        ep = await self.ensure_started()
        ws = await session.ws_connect(ep.ws_realtime_url, max_msg_size=16 * 1024 * 1024)
        sess_cfg: dict[str, Any] = {"turn_detection": None}
        if final_prompt:
            sess_cfg["final_prompt"] = final_prompt
        if language:
            sess_cfg["language"] = language
        await ws.send_json({"type": "session.update", "session": sess_cfg})

        session_id = ""
        while True:
            msg = await ws.receive_json(timeout=15.0)
            mtype = msg.get("type")
            if mtype == "transcription_session.updated":
                session_id = str(msg.get("session_id", ""))
                break
            if mtype == "error":
                await ws.close()
                raise RuntimeError(f"Realtime session.update error: {msg}")
        self.last_used_at = time.time()
        return ws, session_id

    @staticmethod
    async def send_pcm16_chunk(ws: aiohttp.ClientWebSocketResponse, pcm_bytes: bytes) -> None:
        if not pcm_bytes:
            return
        await ws.send_json(
            {
                "type": "input_audio_buffer.append",
                "audio": base64.b64encode(pcm_bytes).decode("ascii"),
            }
        )
