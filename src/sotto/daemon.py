"""sottod — Local orchestrator daemon for Sotto over Unix Domain Socket."""
from __future__ import annotations

import argparse
import asyncio
import io
import json
import logging
import os
import signal
import subprocess
import sys
import tempfile
import time
import wave
from pathlib import Path
from typing import Any

import aiohttp
from aiohttp import web

from sotto.asr_supervisor import ASRSupervisor, get_process_memory
from sotto.clause_pipeline import ClausePipeline
from sotto.config import PID_PATH, SOCKET_PATH, SOTTO_HOME, SottoConfig
from sotto.llm_worker import LLMSupervisor
from sotto.prompts import (
    apply_snippets,
    build_asr_hotword_prompt,
    deterministic_cleanup,
    format_glossary_entries,
    normalize_style,
)
from sotto.store import SottoStore

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [sottod] %(levelname)s %(message)s",
    handlers=[logging.StreamHandler(sys.stderr)],
)
log = logging.getLogger("sottod")


def pcm16_to_wav_bytes(pcm_bytes: bytes, sample_rate: int = 16000, channels: int = 1) -> bytes:
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wf:
        wf.setnchannels(channels)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(pcm_bytes)
    return buf.getvalue()


def ensure_wav16k_bytes(file_path: Path) -> tuple[bytes, float]:
    """Read any audio file and convert to 16kHz mono PCM16 WAV bytes + duration."""
    if file_path.suffix.lower() == ".wav":
        try:
            with wave.open(str(file_path), "rb") as wf:
                if wf.getnchannels() == 1 and wf.getframerate() == 16000 and wf.getsampwidth() == 2:
                    dur = wf.getnframes() / float(wf.getframerate())
                    return file_path.read_bytes(), round(dur, 2)
        except Exception:
            pass

    with tempfile.NamedTemporaryFile(suffix=".wav", delete=True) as tmp:
        subprocess.run(
            [
                "ffmpeg", "-y", "-loglevel", "error",
                "-i", str(file_path),
                "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le",
                tmp.name,
            ],
            check=True,
        )
        wav_bytes = Path(tmp.name).read_bytes()
        with wave.open(tmp.name, "rb") as wf:
            dur = wf.getnframes() / float(wf.getframerate())
        return wav_bytes, round(dur, 2)


class SottoDaemon:
    def __init__(self, cfg: SottoConfig) -> None:
        self.cfg = cfg
        self.started_at = time.time()
        self.store = SottoStore()
        self.store.seed_defaults(cfg.default_hotwords)

        self.asr = ASRSupervisor(
            binary_path=cfg.asr_binary,
            model_repo=cfg.asr_model_repo,
            cache_limit_mb=cfg.asr_cache_limit_mb,
            decode_interval_ms=cfg.asr_decode_interval_ms,
            first_decode_ms=cfg.asr_first_decode_ms,
            max_segment_seconds=cfg.asr_max_segment_seconds,
        )
        self.llm = LLMSupervisor(
            python_executable=sys.executable,
            model_repo=cfg.llm_model_repo,
            disable_thinking=cfg.llm_disable_thinking,
            max_tokens=cfg.llm_max_tokens,
            cache_limit_mb=cfg.llm_cache_limit_mb,
        )
        self.stop_event = asyncio.Event()

    def glossary_terms(self) -> list[str]:
        return [row["term"] for row in self.store.list_terms()]

    def glossary_llm_entries(self) -> list[str]:
        return format_glossary_entries(self.store.list_terms())

    def snippets(self) -> list[dict[str, Any]]:
        return self.store.list_snippets()

    async def idle_watchdog(self) -> None:
        while not self.stop_event.is_set():
            await asyncio.sleep(15.0)
            now = time.time()
            if (
                self.cfg.llm_idle_unload_s > 0
                and self.llm.is_running
                and self.llm.last_used_at > 0
                and (now - self.llm.last_used_at) > self.cfg.llm_idle_unload_s
            ):
                log.info("Unloading idle Stage-2 LLM worker after %ds", self.cfg.llm_idle_unload_s)
                await self.llm.stop()

            if (
                self.cfg.asr_idle_unload_s > 0
                and self.asr.is_running
                and self.asr.last_used_at > 0
                and (now - self.asr.last_used_at) > self.cfg.asr_idle_unload_s
            ):
                log.info("Unloading idle Stage-1 ASR server after %ds", self.cfg.asr_idle_unload_s)
                await self.asr.stop()

    async def _run_stage2(
        self,
        raw_text: str,
        mode: str,
        terms: list[str],
        *,
        style: str = "default",
        selected_text: str = "",
        context: str = "",
    ) -> tuple[str, dict[str, Any]]:
        stripped_raw = raw_text.strip()
        if not stripped_raw:
            return "", {"llm_ms": 0.0, "llm_ttft_ms": 0.0, "prefix_cache_hit": False}

        # Filter silent-audio hotword prompt echo or punctuation-only noise before Stage-2 LLM
        if stripped_raw.startswith(("常用词：", "常用词:")) or not any(ch.isalnum() for ch in stripped_raw):
            return "", {"llm_ms": 0.0, "llm_ttft_ms": 0.0, "prefix_cache_hit": False}

        if mode == "raw":
            out = apply_snippets(deterministic_cleanup(raw_text), self.snippets())
            return out, {"llm_ms": 0.0, "llm_ttft_ms": 0.0, "prefix_cache_hit": False}

        if mode == "command":
            res = await self.llm.command_rewrite(selected_text, raw_text, terms)
            return res["clean_text"], {
                "llm_ms": res["total_ms"],
                "llm_ttft_ms": res["ttft_ms"],
                "llm_tps": res["tps"],
                "cached_prefix_tokens": res["cached_prefix_tokens"],
                "prefix_cache_hit": res["prefix_cache_hit"],
            }

        res = await self.llm.cleanup(raw_text, terms, style=style, context=context)
        out = apply_snippets(res["clean_text"], self.snippets())
        return out, {
            "llm_ms": res["total_ms"],
            "llm_ttft_ms": res["ttft_ms"],
            "llm_tps": res["tps"],
            "cached_prefix_tokens": res["cached_prefix_tokens"],
            "prefix_cache_hit": res["prefix_cache_hit"],
        }

    # --- HTTP / WS Handlers ---

    async def handle_health(self, _req: web.Request) -> web.Response:
        return web.json_response({"ok": True, "pid": os.getpid()})

    async def handle_status(self, _req: web.Request) -> web.Response:
        asr_st, llm_st, daemon_mem = await asyncio.gather(
            asyncio.to_thread(self.asr.status),
            asyncio.to_thread(self.llm.status),
            asyncio.to_thread(get_process_memory, os.getpid()),
        )
        total_fp = sum(
            m["footprint_mb"] or 0.0
            for m in (daemon_mem, asr_st["memory"], llm_st["memory"])
        )
        return web.json_response(
            {
                "daemon": {
                    "pid": os.getpid(),
                    "uptime_s": round(time.time() - self.started_at, 1),
                    "socket": str(SOCKET_PATH),
                    "http_url": f"http://{self.cfg.http_host}:{self.cfg.http_port}" if self.cfg.http_port > 0 else None,
                    "memory": daemon_mem,
                },
                "asr": asr_st,
                "llm": llm_st,
                "combined_footprint_mb": round(total_fp, 1),
                "dictionary_terms": len(self.glossary_terms()),
                "snippets_count": len(self.snippets()),
                "config": {
                    "default_mode": self.cfg.default_mode,
                    "llm_idle_unload_s": self.cfg.llm_idle_unload_s,
                    "asr_idle_unload_s": self.cfg.asr_idle_unload_s,
                },
            }
        )

    async def handle_warmup(self, req: web.Request) -> web.Response:
        body = await req.json() if req.can_read_body else {}
        warm_asr = bool(body.get("asr", True))
        warm_llm = bool(body.get("llm", True))
        llm_terms = self.glossary_llm_entries()

        t0 = time.perf_counter()
        out: dict[str, Any] = {}
        tasks = []
        if warm_asr:
            tasks.append(("asr", self.asr.ensure_started()))
        if warm_llm:
            tasks.append(("llm", self.llm.ensure_started(warm_terms=llm_terms)))

        try:
            results = await asyncio.gather(*(t for _, t in tasks))
        except Exception as exc:
            log.exception("Warmup failed")
            return web.json_response({"error": str(exc)}, status=500)
        for (name, _), ep in zip(tasks, results):
            out[name] = {"port": ep.port, "pid": ep.pid, "startup_s": ep.startup_s}
        out["total_s"] = round(time.perf_counter() - t0, 2)
        return web.json_response(out)

    async def handle_unload(self, req: web.Request) -> web.Response:
        body = await req.json() if req.can_read_body else {}
        target = str(body.get("target", "all"))
        unloaded = []
        if target in ("llm", "all") and self.llm.is_running:
            await self.llm.stop()
            unloaded.append("llm")
        if target in ("asr", "all") and self.asr.is_running:
            await self.asr.stop()
            unloaded.append("asr")
        return web.json_response({"unloaded": unloaded})

    async def handle_shutdown(self, _req: web.Request) -> web.Response:
        self.stop_event.set()
        return web.json_response({"status": "shutting_down"})

    async def handle_history(self, req: web.Request) -> web.Response:
        try:
            limit = max(1, min(100, int(req.query.get("limit", "15"))))
        except ValueError:
            limit = 15
        return web.json_response({"items": self.store.recent_history(limit=limit)})

    def _schedule_prefix_rewarm(self) -> None:
        """If Stage-2 LLM is currently warm, refresh its cached KV prefix in the background."""
        if self.llm.is_running:
            terms = self.glossary_llm_entries()
            asyncio.create_task(self.llm.warm_prefix(terms))

    async def handle_dictionary_list(self, _req: web.Request) -> web.Response:
        return web.json_response({"terms": self.store.list_terms()})

    async def handle_dictionary_add(self, req: web.Request) -> web.Response:
        body = await req.json()
        added: list[str] = []
        note = str(body.get("note", "")).strip()
        raw_terms = body.get("terms")
        if isinstance(raw_terms, list):
            candidates = [str(t).strip() for t in raw_terms if str(t).strip()]
        else:
            single = str(body.get("term", "")).strip()
            candidates = [single] if single else []
        if not candidates:
            return web.json_response({"error": "term or terms is required"}, status=400)
        for t in candidates:
            self.store.add_term(t, note)
            added.append(t)
        self._schedule_prefix_rewarm()
        return web.json_response({"added": added, "terms": self.store.list_terms()})

    async def handle_dictionary_delete(self, req: web.Request) -> web.Response:
        body = await req.json()
        term = str(body.get("term", "")).strip()
        if not term:
            return web.json_response({"error": "term is required"}, status=400)
        removed = self.store.remove_term(term)
        if removed:
            self._schedule_prefix_rewarm()
        return web.json_response({"removed": removed, "terms": self.store.list_terms()})

    async def handle_snippets_list(self, _req: web.Request) -> web.Response:
        return web.json_response({"snippets": self.store.list_snippets()})

    async def handle_snippets_add(self, req: web.Request) -> web.Response:
        body = await req.json()
        trigger = str(body.get("trigger", "")).strip()
        expansion = str(body.get("expansion", ""))
        if not trigger or not expansion:
            return web.json_response({"error": "trigger and expansion are required"}, status=400)
        self.store.add_snippet(trigger, expansion)
        return web.json_response({"snippets": self.store.list_snippets()})

    async def handle_snippets_delete(self, req: web.Request) -> web.Response:
        body = await req.json()
        trigger = str(body.get("trigger", "")).strip()
        if not trigger:
            return web.json_response({"error": "trigger is required"}, status=400)
        removed = self.store.remove_snippet(trigger)
        return web.json_response({"removed": removed, "snippets": self.store.list_snippets()})

    async def handle_dictate_file(self, req: web.Request) -> web.Response:
        body = await req.json()
        file_path = Path(body["path"]).expanduser().resolve()
        mode = str(body.get("mode", self.cfg.default_mode))
        style = normalize_style(body.get("style"))
        selected_text = str(body.get("selected_text", ""))
        context = str(body.get("context", ""))
        language = body.get("language")
        if not file_path.exists():
            return web.json_response({"error": f"File not found: {file_path}"}, status=404)

        t_total = time.perf_counter()
        wav_bytes, duration_s = await asyncio.to_thread(ensure_wav16k_bytes, file_path)
        asr_terms = self.glossary_terms()
        llm_terms = self.glossary_llm_entries()
        hotword_prompt = build_asr_hotword_prompt(asr_terms, model_repo=self.cfg.asr_model_repo)

        raw_text, asr_ms = await self.asr.transcribe_wav_bytes(
            wav_bytes,
            prompt=hotword_prompt,
            language=language,
        )
        clean_text, llm_info = await self._run_stage2(
            raw_text, mode, llm_terms, style=style, selected_text=selected_text, context=context
        )
        e2e_ms = round((time.perf_counter() - t_total) * 1000.0, 1)
        timings = {"asr_ms": asr_ms, **llm_info, "e2e_ms": e2e_ms}

        hist_id = self.store.record_history(
            source=f"file:{file_path.name}",
            mode=f"{mode}:{style}" if mode == "clean" and style != "default" else mode,
            duration_s=duration_s,
            raw_text=raw_text,
            clean_text=clean_text,
            timings_ms=timings,
            asr_model=self.cfg.asr_model_repo,
            llm_model=self.cfg.llm_model_repo if mode != "raw" else None,
        )
        return web.json_response(
            {
                "id": hist_id,
                "mode": mode,
                "style": style,
                "duration_s": duration_s,
                "raw_text": raw_text,
                "clean_text": clean_text,
                "timings_ms": timings,
            }
        )

    async def handle_command_text(self, req: web.Request) -> web.Response:
        """Direct Command Mode rewrite with text instruction (useful for scripting & Phase-3 quick actions)."""
        body = await req.json()
        selected_text = str(body.get("selected_text", ""))
        instruction = str(body.get("instruction", ""))
        if not selected_text.strip() or not instruction.strip():
            return web.json_response(
                {"error": "Both selected_text and instruction are required"}, status=400
            )
        t0 = time.perf_counter()
        terms = self.glossary_llm_entries()
        clean_text, llm_info = await self._run_stage2(
            instruction, "command", terms, selected_text=selected_text
        )
        e2e_ms = round((time.perf_counter() - t0) * 1000.0, 1)
        timings = {"asr_ms": 0.0, **llm_info, "e2e_ms": e2e_ms}
        hist_id = self.store.record_history(
            source="cmd:text",
            mode="command",
            duration_s=0.0,
            raw_text=instruction,
            clean_text=clean_text,
            timings_ms=timings,
            asr_model="none",
            llm_model=self.cfg.llm_model_repo,
        )
        return web.json_response(
            {
                "id": hist_id,
                "mode": "command",
                "raw_text": instruction,
                "clean_text": clean_text,
                "timings_ms": timings,
            }
        )

    async def handle_dictate_stream(self, req: web.Request) -> web.WebSocketResponse:
        """Live streaming dictation & Command Mode over Unix Socket WS -> sglang_omni_mlx /v1/realtime."""
        client_ws = web.WebSocketResponse(max_msg_size=16 * 1024 * 1024)
        await client_ws.prepare(req)

        mode = req.query.get("mode", self.cfg.default_mode)
        style = normalize_style(req.query.get("style"))
        language = req.query.get("language") or None
        context = req.query.get("context", "")
        use_pipeline = req.query.get("pipeline", "1") not in ("0", "false", "False")
        selected_text = ""

        asr_terms = self.glossary_terms()
        llm_terms = self.glossary_llm_entries()
        hotword_prompt = build_asr_hotword_prompt(asr_terms, model_repo=self.cfg.asr_model_repo)

        if mode != "raw" and not self.llm.is_running:
            asyncio.create_task(self.llm.ensure_started(warm_terms=llm_terms))

        pipeline: ClausePipeline | None = None
        if mode == "clean" and use_pipeline:
            pipeline = ClausePipeline(
                cleanup_fn=lambda clause: self.llm.cleanup(
                    clause, llm_terms, style=style, context=context
                ),
            )

        pcm_buf = bytearray()
        latest_segments: dict[int, str] = {}
        committed_text: str | None = None
        completed_evt = asyncio.Event()

        async with aiohttp.ClientSession() as http_session:
            try:
                asr_ws, session_id = await self.asr.open_realtime(
                    http_session,
                    final_prompt=hotword_prompt,
                    language=language,
                )
            except Exception as exc:
                await client_ws.send_json({"type": "error", "message": str(exc)})
                await client_ws.close()
                return client_ws

            await client_ws.send_json({"type": "ready", "session_id": session_id})

            async def relay_asr_events() -> None:
                nonlocal committed_text
                try:
                    async for msg in asr_ws:
                        if msg.type != aiohttp.WSMsgType.TEXT:
                            continue
                        data = json.loads(msg.data)
                        mtype = data.get("type")
                        if mtype == "transcription.segment":
                            seg_id = int(data.get("segment_id", 0))
                            is_final = bool(data.get("is_final", False))
                            latest_segments[seg_id] = str(data.get("text", ""))
                            full_preview = "".join(
                                latest_segments[k] for k in sorted(latest_segments)
                            ).strip()
                            newly_pipelined = 0
                            if pipeline is not None and full_preview:
                                newly_pipelined = pipeline.on_preview(
                                    full_preview, segment_is_final=is_final
                                )
                            if not client_ws.closed:
                                await client_ws.send_json(
                                    {
                                        "type": "preview",
                                        "segment_id": seg_id,
                                        "text": full_preview,
                                        "is_final": is_final,
                                        "pipelined_clauses": pipeline.locked_count if pipeline else 0,
                                        "newly_pipelined": newly_pipelined,
                                    }
                                )
                        elif mtype == "transcription.completed":
                            committed_text = str(data.get("text", "")).strip()
                            completed_evt.set()
                            break
                        elif mtype == "error":
                            log.warning("ASR realtime error: %s", data)
                except Exception as exc:
                    log.debug("ASR relay closed: %s", exc)
                finally:
                    completed_evt.set()

            relay_task = asyncio.create_task(relay_asr_events())

            try:
                async for msg in client_ws:
                    if msg.type == aiohttp.WSMsgType.BINARY:
                        pcm_buf.extend(msg.data)
                        await self.asr.send_pcm16_chunk(asr_ws, msg.data)
                    elif msg.type == aiohttp.WSMsgType.TEXT:
                        ctrl = json.loads(msg.data)
                        ctype = ctrl.get("type")
                        if ctype == "start":
                            mode = str(ctrl.get("mode", mode))
                            style = normalize_style(ctrl.get("style", style))
                            selected_text = str(ctrl.get("selected_text", selected_text))
                            if "context" in ctrl:
                                context = str(ctrl.get("context", context))
                            if mode != "clean" and pipeline is not None:
                                await pipeline.cancel()
                                pipeline = None
                        elif ctype == "cancel":
                            if pipeline is not None:
                                await pipeline.cancel()
                            await client_ws.send_json({"type": "cancelled"})
                            break
                        elif ctype == "commit":
                            mode = str(ctrl.get("mode", mode))
                            style = normalize_style(ctrl.get("style", style))
                            selected_text = str(ctrl.get("selected_text", selected_text))
                            if "context" in ctrl:
                                context = str(ctrl.get("context", context))
                            t_release = time.perf_counter()
                            duration_s = round(len(pcm_buf) / (self.cfg.sample_rate * 2.0), 2)

                            if len(pcm_buf) < 1600:
                                if pipeline is not None:
                                    await pipeline.cancel()
                                await client_ws.send_json(
                                    {
                                        "type": "result",
                                        "duration_s": duration_s,
                                        "raw_text": "",
                                        "clean_text": "",
                                        "timings_ms": {
                                            "asr_release_ms": 0.0,
                                            "llm_ms": 0.0,
                                            "release_e2e_ms": 0.0,
                                        },
                                    }
                                )
                                break

                            raw_text = ""
                            asr_release_ms = 0.0
                            use_final_reuse = bool(ctrl.get("final_reuse", True))
                            short_full_decode = (
                                self.cfg.asr_short_utterance_full_decode_s > 0
                                and duration_s <= self.cfg.asr_short_utterance_full_decode_s
                            )
                            if use_final_reuse and session_id:
                                wav_bytes = pcm16_to_wav_bytes(
                                    bytes(pcm_buf),
                                    sample_rate=self.cfg.sample_rate,
                                    channels=self.cfg.channels,
                                )
                                raw_text, asr_release_ms = await self.asr.transcribe_wav_bytes(
                                    wav_bytes,
                                    prompt=hotword_prompt,
                                    language=language,
                                    realtime_session=None if short_full_decode else session_id,
                                    guess_auto_language=(language is None),
                                )
                            else:
                                t_ws = time.perf_counter()
                                await asr_ws.send_json({"type": "transcription.done"})
                                await asyncio.wait_for(completed_evt.wait(), timeout=30.0)
                                raw_text = committed_text or ""
                                asr_release_ms = round((time.perf_counter() - t_ws) * 1000.0, 1)

                            stripped_raw = raw_text.strip()
                            if (
                                not stripped_raw
                                or stripped_raw.startswith(("常用词：", "常用词:"))
                                or not any(ch.isalnum() for ch in stripped_raw)
                            ):
                                if pipeline is not None:
                                    await pipeline.cancel()
                                clean_text = ""
                                llm_info = {
                                    "llm_ms": 0.0,
                                    "llm_ttft_ms": 0.0,
                                    "prefix_cache_hit": False,
                                }
                            elif mode == "clean" and pipeline is not None:
                                clean_text, llm_info = await pipeline.finalize(raw_text)
                                clean_text = apply_snippets(clean_text, self.snippets())
                            else:
                                if pipeline is not None:
                                    await pipeline.cancel()
                                clean_text, llm_info = await self._run_stage2(
                                    raw_text,
                                    mode,
                                    llm_terms,
                                    style=style,
                                    selected_text=selected_text,
                                    context=context,
                                )

                            release_e2e_ms = round((time.perf_counter() - t_release) * 1000.0, 1)
                            timings = {
                                "asr_release_ms": asr_release_ms,
                                "asr_full_decode": short_full_decode,
                                **llm_info,
                                "release_e2e_ms": release_e2e_ms,
                            }
                            hist_id = self.store.record_history(
                                source="stream:cmd" if mode == "command" else "stream",
                                mode=f"{mode}:{style}" if mode == "clean" and style != "default" else mode,
                                duration_s=duration_s,
                                raw_text=raw_text,
                                clean_text=clean_text,
                                timings_ms=timings,
                                asr_model=self.cfg.asr_model_repo,
                                llm_model=self.cfg.llm_model_repo if mode != "raw" else None,
                            )
                            await client_ws.send_json(
                                {
                                    "type": "result",
                                    "id": hist_id,
                                    "mode": mode,
                                    "style": style,
                                    "duration_s": duration_s,
                                    "raw_text": raw_text,
                                    "clean_text": clean_text,
                                    "timings_ms": timings,
                                }
                            )
                            break
            finally:
                if pipeline is not None:
                    await pipeline.cancel()
                if not asr_ws.closed:
                    await asr_ws.close()
                relay_task.cancel()
                try:
                    await relay_task
                except asyncio.CancelledError:
                    pass

        return client_ws

    async def run(self, *, warmup: bool = False) -> None:
        SOTTO_HOME.mkdir(parents=True, exist_ok=True)
        if SOCKET_PATH.exists():
            SOCKET_PATH.unlink()

        app = web.Application()
        app.router.add_get("/v1/health", self.handle_health)
        app.router.add_get("/v1/status", self.handle_status)
        app.router.add_get("/v1/history", self.handle_history)
        app.router.add_get("/v1/dictionary", self.handle_dictionary_list)
        app.router.add_post("/v1/dictionary", self.handle_dictionary_add)
        app.router.add_delete("/v1/dictionary", self.handle_dictionary_delete)
        app.router.add_get("/v1/snippets", self.handle_snippets_list)
        app.router.add_post("/v1/snippets", self.handle_snippets_add)
        app.router.add_delete("/v1/snippets", self.handle_snippets_delete)
        app.router.add_post("/v1/warmup", self.handle_warmup)
        app.router.add_post("/v1/unload", self.handle_unload)
        app.router.add_post("/v1/shutdown", self.handle_shutdown)
        app.router.add_post("/v1/dictate/file", self.handle_dictate_file)
        app.router.add_post("/v1/command/text", self.handle_command_text)
        app.router.add_get("/v1/dictate/stream", self.handle_dictate_stream)

        runner = web.AppRunner(app, access_log=None)
        await runner.setup()
        unix_site = web.UnixSite(runner, str(SOCKET_PATH))
        await unix_site.start()
        if self.cfg.http_port > 0:
            tcp_site = web.TCPSite(runner, self.cfg.http_host, self.cfg.http_port)
            await tcp_site.start()
            log.info("sottod loopback HTTP/WS on http://%s:%d", self.cfg.http_host, self.cfg.http_port)
        PID_PATH.write_text(str(os.getpid()), encoding="utf-8")
        log.info("sottod listening on %s (pid=%d)", SOCKET_PATH, os.getpid())

        loop = asyncio.get_running_loop()
        for sig in (signal.SIGTERM, signal.SIGINT):
            try:
                loop.add_signal_handler(sig, self.stop_event.set)
            except NotImplementedError:
                pass

        watchdog_task = asyncio.create_task(self.idle_watchdog())
        if warmup:
            log.info("Pre-warming ASR and Stage-2 LLM...")
            terms = self.glossary_terms()
            await asyncio.gather(
                self.asr.ensure_started(),
                self.llm.ensure_started(warm_terms=terms),
            )
            log.info("Warmup complete.")

        try:
            await self.stop_event.wait()
        finally:
            log.info("Shutting down sottod and supervised workers...")
            watchdog_task.cancel()
            await asyncio.gather(self.asr.stop(), self.llm.stop(), return_exceptions=True)
            await runner.cleanup()
            for p in (SOCKET_PATH, PID_PATH):
                if p.exists():
                    p.unlink()
            log.info("sottod stopped.")


def main() -> None:
    parser = argparse.ArgumentParser(description="sottod — Sotto local inference orchestrator daemon")
    parser.add_argument("--warm", action="store_true", help="Pre-warm ASR and LLM on startup")
    parser.add_argument("--log-file", default=None, help="Redirect logs to file")
    args = parser.parse_args()

    if args.log_file:
        fh = logging.FileHandler(args.log_file, encoding="utf-8")
        fh.setFormatter(logging.Formatter("%(asctime)s [sottod] %(levelname)s %(message)s"))
        logging.getLogger().addHandler(fh)

    cfg = SottoConfig.load()
    daemon = SottoDaemon(cfg)
    asyncio.run(daemon.run(warmup=args.warm))


if __name__ == "__main__":
    main()
