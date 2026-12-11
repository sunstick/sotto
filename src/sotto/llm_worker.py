"""Standalone supervised Stage-2 MLX LLM worker with multi-task LRU KV prefix caching."""
from __future__ import annotations

import argparse
import asyncio
from collections import OrderedDict
import hashlib
import json
import os
import signal
import socket
import sys
import threading
import time
from dataclasses import dataclass
from typing import Any

import aiohttp
from aiohttp import web

from sotto.asr_supervisor import get_process_memory
from sotto.prompts import (
    build_cleanup_messages,
    build_command_messages,
    deterministic_cleanup,
    normalize_style,
)


# ============================================================================
# In-process MLX LRU KV-Prefix-Cached Engine (runs inside llm_worker proc)
# ============================================================================

@dataclass
class CachedPrefix:
    tokens: list[int]
    prompt_cache: list[Any]


class CachedMLXWorkerEngine:
    """Keeps up to `max_cached_prefixes` static KV prefixes warm across requests.

    Supports both dictation cleanup (per style + glossary) and voice Command Mode
    with O(1) `trim_prompt_cache` rollback after every generation.
    """

    def __init__(
        self,
        model_repo: str,
        *,
        disable_thinking: bool = False,
        cache_limit_mb: int = 512,
        max_cached_prefixes: int = 3,
    ) -> None:
        import mlx.core as mx
        import mlx_lm

        self.mx = mx
        self.mlx_lm = mlx_lm
        self.model_repo = model_repo
        self.disable_thinking = disable_thinking
        self.max_cached_prefixes = max_cached_prefixes

        mx.set_cache_limit(cache_limit_mb * 1024 * 1024)
        self.model, self.tokenizer = mlx_lm.load(model_repo)

        self._prefix_lru: OrderedDict[str, CachedPrefix] = OrderedDict()
        self._lock = threading.Lock()

    def _apply_template_tokens(self, messages: list[dict[str, str]], add_generation_prompt: bool) -> list[int]:
        kwargs: dict[str, Any] = {
            "tokenize": True,
            "add_generation_prompt": add_generation_prompt,
        }
        if self.disable_thinking:
            kwargs["enable_thinking"] = False
        try:
            tokens = self.tokenizer.apply_chat_template(messages, **kwargs)
        except TypeError:
            kwargs.pop("enable_thinking", None)
            tokens = self.tokenizer.apply_chat_template(messages, **kwargs)
        if hasattr(tokens, "input_ids"):
            tokens = tokens.input_ids
        if isinstance(tokens, list) and tokens and isinstance(tokens[0], list):
            tokens = tokens[0]
        return [int(t) for t in tokens]

    def _ensure_prefix_cache(
        self,
        prefix_messages: list[dict[str, str]],
        user_prefix_marker: str,
    ) -> tuple[str, CachedPrefix | None, bool]:
        from mlx_lm.models.cache import can_trim_prompt_cache, make_prompt_cache

        key = hashlib.sha256(
            json.dumps(
                {"prefix": prefix_messages, "marker": user_prefix_marker},
                ensure_ascii=False,
                sort_keys=True,
            ).encode("utf-8")
        ).hexdigest()

        if key in self._prefix_lru:
            self._prefix_lru.move_to_end(key)
            return key, self._prefix_lru[key], True

        # Derive exact template-invariant prefix via LCP of two sentinel user turns
        # starting with completely different bytes (ASCII vs UTF-8 CJK) so BPE never
        # merges across the boundary.
        sent_a = self._apply_template_tokens(
            prefix_messages + [{"role": "user", "content": f"{user_prefix_marker}AAA\n"}],
            add_generation_prompt=True,
        )
        sent_b = self._apply_template_tokens(
            prefix_messages + [{"role": "user", "content": f"{user_prefix_marker}中中中\n"}],
            add_generation_prompt=True,
        )
        lcp = 0
        for a, b in zip(sent_a, sent_b):
            if a != b:
                break
            lcp += 1
        prefix_tokens = sent_a[:lcp]

        prompt_cache = make_prompt_cache(self.model)
        if not can_trim_prompt_cache(prompt_cache) or len(prefix_tokens) == 0:
            return key, None, False

        mx = self.mx
        tokens_arr = mx.array(prefix_tokens)[None]
        step_size = 512
        for start in range(0, len(prefix_tokens), step_size):
            chunk = tokens_arr[:, start : start + step_size]
            logits = self.model(chunk, cache=prompt_cache)
            mx.eval([c.state for c in prompt_cache])
            del logits
        mx.clear_cache()

        entry = CachedPrefix(tokens=prefix_tokens, prompt_cache=prompt_cache)
        self._prefix_lru[key] = entry
        while len(self._prefix_lru) > self.max_cached_prefixes:
            self._prefix_lru.popitem(last=False)
            mx.clear_cache()
        return key, entry, False

    def _run_with_prefix(
        self,
        prefix_msgs: list[dict[str, str]],
        user_msgs: list[dict[str, str]],
        user_prefix_marker: str,
        max_tokens: int,
    ) -> dict[str, Any]:
        from mlx_lm.models.cache import trim_prompt_cache
        from mlx_lm.sample_utils import make_sampler

        with self._lock:
            t0 = time.perf_counter()
            full_tokens = self._apply_template_tokens(prefix_msgs + user_msgs, add_generation_prompt=True)
            key, entry, cache_hit = self._ensure_prefix_cache(prefix_msgs, user_prefix_marker)

            use_cache = (
                entry is not None
                and len(entry.tokens) > 0
                and len(full_tokens) > len(entry.tokens)
                and full_tokens[: len(entry.tokens)] == entry.tokens
            )

            if use_cache:
                assert entry is not None
                prompt_for_gen = full_tokens[len(entry.tokens) :]
                gen_cache = entry.prompt_cache
                cached_n = len(entry.tokens)
            else:
                prompt_for_gen = full_tokens
                gen_cache = None
                cached_n = 0

            sampler = make_sampler(temp=0.0)
            ttft_ms: float | None = None
            pieces: list[str] = []
            gen_tokens = 0
            try:
                for resp in self.mlx_lm.stream_generate(
                    self.model,
                    self.tokenizer,
                    prompt=prompt_for_gen,
                    max_tokens=max_tokens,
                    sampler=sampler,
                    prompt_cache=gen_cache,
                ):
                    if resp.text:
                        if ttft_ms is None:
                            ttft_ms = (time.perf_counter() - t0) * 1000.0
                        pieces.append(resp.text)
                    gen_tokens += 1
            finally:
                if use_cache and entry is not None:
                    cur_offset = getattr(entry.prompt_cache[0], "offset", len(entry.tokens))
                    excess = cur_offset - len(entry.tokens)
                    if excess > 0:
                        trim_prompt_cache(entry.prompt_cache, excess)
                    elif excess < 0:
                        self._prefix_lru.pop(key, None)

            total_ms = (time.perf_counter() - t0) * 1000.0
            gen_s = max((total_ms - (ttft_ms or 0.0)) / 1000.0, 1e-4)
            output_text = deterministic_cleanup("".join(pieces))
            return {
                "clean_text": output_text,
                "ttft_ms": round(ttft_ms or total_ms, 1),
                "total_ms": round(total_ms, 1),
                "prompt_tokens": len(full_tokens),
                "cached_prefix_tokens": cached_n,
                "prefix_cache_hit": bool(use_cache and cache_hit),
                "gen_tokens": gen_tokens,
                "tps": round(gen_tokens / gen_s, 1) if gen_tokens > 1 else 0.0,
            }

    def cleanup(
        self,
        raw_text: str,
        terms: list[str],
        *,
        style: str = "default",
        context: str = "",
        max_tokens: int = 384,
    ) -> dict[str, Any]:
        prefix_msgs, user_msgs, marker = build_cleanup_messages(
            raw_text, terms, style=style, context=context
        )
        res = self._run_with_prefix(prefix_msgs, user_msgs, marker, max_tokens)
        # Never swallow a non-empty spoken utterance if the small LLM outputs empty/placeholder text
        if not res["clean_text"]:
            fallback = deterministic_cleanup(raw_text)
            if fallback and any(ch.isalnum() for ch in fallback):
                res["clean_text"] = fallback
        return res

    def command_rewrite(
        self,
        selected_text: str,
        instruction: str,
        terms: list[str],
        *,
        max_tokens: int = 512,
    ) -> dict[str, Any]:
        prefix_msgs, user_msgs, marker = build_command_messages(selected_text, instruction, terms)
        return self._run_with_prefix(prefix_msgs, user_msgs, marker, max_tokens)

    def warm_prefix(self, terms: list[str], *, style: str = "default") -> dict[str, Any]:
        prefix_msgs, _, marker = build_cleanup_messages("", terms, style=style)
        t0 = time.perf_counter()
        with self._lock:
            _, entry, hit = self._ensure_prefix_cache(prefix_msgs, marker)
        return {
            "cached_prefix_tokens": len(entry.tokens) if entry else 0,
            "cache_hit": hit,
            "ms": round((time.perf_counter() - t0) * 1000.0, 1),
        }


# ============================================================================
# Supervised HTTP Worker Entrypoint (`python -m sotto.llm_worker`)
# ============================================================================

def _emit(obj: dict[str, Any]) -> None:
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()


async def _serve_worker(args: argparse.Namespace) -> None:
    t_start = time.perf_counter()
    try:
        engine = await asyncio.to_thread(
            CachedMLXWorkerEngine,
            args.model,
            disable_thinking=args.disable_thinking,
            cache_limit_mb=args.cache_limit_mb,
        )
    except Exception as exc:
        if args.supervised:
            _emit({"event": "failed", "reason": str(exc)})
        else:
            sys.stderr.write(f"llm_worker failed to load {args.model}: {exc}\n")
        sys.exit(1)

    app = web.Application()

    async def handle_health(_req: web.Request) -> web.Response:
        return web.json_response({"status": "healthy", "model": args.model})

    async def handle_cleanup(req: web.Request) -> web.Response:
        body = await req.json()
        raw_text = str(body.get("raw_text", ""))
        terms = [str(t) for t in body.get("terms", [])]
        style = normalize_style(body.get("style"))
        context = str(body.get("context", ""))
        max_tokens = int(body.get("max_tokens", args.max_tokens))
        result = await asyncio.to_thread(
            engine.cleanup,
            raw_text,
            terms,
            style=style,
            context=context,
            max_tokens=max_tokens,
        )
        return web.json_response(result)

    async def handle_command(req: web.Request) -> web.Response:
        body = await req.json()
        selected_text = str(body.get("selected_text", ""))
        instruction = str(body.get("instruction", ""))
        terms = [str(t) for t in body.get("terms", [])]
        max_tokens = int(body.get("max_tokens", max(args.max_tokens, 512)))
        result = await asyncio.to_thread(
            engine.command_rewrite, selected_text, instruction, terms, max_tokens=max_tokens
        )
        return web.json_response(result)

    async def handle_warm_prefix(req: web.Request) -> web.Response:
        body = await req.json()
        terms = [str(t) for t in body.get("terms", [])]
        style = normalize_style(body.get("style"))
        result = await asyncio.to_thread(engine.warm_prefix, terms, style=style)
        return web.json_response(result)

    app.router.add_get("/health", handle_health)
    app.router.add_post("/v1/cleanup", handle_cleanup)
    app.router.add_post("/v1/command", handle_command)
    app.router.add_post("/v1/warm_prefix", handle_warm_prefix)

    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind((args.host, args.port))
    bound_port = sock.getsockname()[1]

    runner = web.AppRunner(app, access_log=None)
    await runner.setup()
    site = web.SockSite(runner, sock)
    await site.start()

    startup_s = round(time.perf_counter() - t_start, 3)
    if args.supervised:
        _emit(
            {
                "event": "ready",
                "host": args.host,
                "port": bound_port,
                "model_name": args.model,
                "server_pid": os.getpid(),
                "startup_s": startup_s,
            }
        )
    else:
        sys.stderr.write(f"llm_worker serving {args.model} on {args.host}:{bound_port} after {startup_s}s\n")

    stop_event = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGTERM, signal.SIGINT):
        try:
            loop.add_signal_handler(sig, stop_event.set)
        except NotImplementedError:
            pass

    if args.supervised:
        def _watch_stdin() -> None:
            for line in sys.stdin:
                try:
                    if json.loads(line).get("command") == "shutdown":
                        loop.call_soon_threadsafe(stop_event.set)
                        return
                except Exception:
                    pass
            loop.call_soon_threadsafe(stop_event.set)

        threading.Thread(target=_watch_stdin, daemon=True).start()

    await stop_event.wait()
    await runner.cleanup()
    if args.supervised:
        _emit({"event": "stopped"})


# ============================================================================
# Supervisor Class (used by sottod)
# ============================================================================

@dataclass
class LLMEndpoint:
    host: str
    port: int
    pid: int
    model_name: str
    startup_s: float

    @property
    def base_url(self) -> str:
        return f"http://{self.host}:{self.port}"


class LLMSupervisor:
    """Manages `python -m sotto.llm_worker --supervised` with idle auto-unload."""

    def __init__(
        self,
        *,
        python_executable: str,
        model_repo: str,
        disable_thinking: bool = False,
        max_tokens: int = 384,
        cache_limit_mb: int = 512,
    ) -> None:
        self.python_executable = python_executable
        self.model_repo = model_repo
        self.disable_thinking = disable_thinking
        self.max_tokens = max_tokens
        self.cache_limit_mb = cache_limit_mb

        self._proc: asyncio.subprocess.Process | None = None
        self._endpoint: LLMEndpoint | None = None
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

    async def ensure_started(self, warm_terms: list[str] | None = None) -> LLMEndpoint:
        async with self._lock:
            if self.is_running and self._endpoint is not None:
                self.last_used_at = time.time()
                return self._endpoint

            cmd = [
                self.python_executable,
                "-m",
                "sotto.llm_worker",
                "--supervised",
                "--model",
                self.model_repo,
                "--host",
                "127.0.0.1",
                "--port",
                "0",
                "--max-tokens",
                str(self.max_tokens),
                "--cache-limit-mb",
                str(self.cache_limit_mb),
            ]
            if self.disable_thinking:
                cmd.append("--disable-thinking")

            self._proc = await asyncio.create_subprocess_exec(
                *cmd,
                stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
            )
            assert self._proc.stdout is not None
            try:
                raw_line = await asyncio.wait_for(self._proc.stdout.readline(), timeout=180.0)
            except asyncio.TimeoutError as exc:
                await self._force_kill()
                raise RuntimeError("Timed out waiting for llm_worker ready event") from exc

            if not raw_line:
                err = ""
                if self._proc.stderr is not None:
                    err = (await self._proc.stderr.read()).decode("utf-8", errors="replace")
                await self._force_kill()
                raise RuntimeError(f"llm_worker exited prematurely: {err}")

            event = json.loads(raw_line.decode("utf-8"))
            if event.get("event") != "ready":
                await self._force_kill()
                raise RuntimeError(f"llm_worker failed to start: {event}")

            self._endpoint = LLMEndpoint(
                host=event["host"],
                port=int(event["port"]),
                pid=int(event.get("server_pid", self._proc.pid)),
                model_name=str(event.get("model_name", self.model_repo)),
                startup_s=float(event.get("startup_s", 0.0)),
            )
            self.last_used_at = time.time()

        if warm_terms is not None:
            await self.warm_prefix(warm_terms)
        return self._endpoint

    async def warm_prefix(self, terms: list[str], *, style: str = "default") -> dict[str, Any]:
        ep = await self.ensure_started()
        async with aiohttp.ClientSession() as session:
            async with session.post(
                f"{ep.base_url}/v1/warm_prefix",
                json={"terms": terms, "style": style},
                timeout=aiohttp.ClientTimeout(total=60),
            ) as resp:
                data = await resp.json()
        self.last_used_at = time.time()
        return data

    async def cleanup(
        self,
        raw_text: str,
        terms: list[str],
        *,
        style: str = "default",
        context: str = "",
        max_tokens: int | None = None,
    ) -> dict[str, Any]:
        ep = await self.ensure_started()
        payload = {
            "raw_text": raw_text,
            "terms": terms,
            "style": style,
            "context": context,
            "max_tokens": max_tokens or self.max_tokens,
        }
        async with aiohttp.ClientSession() as session:
            async with session.post(
                f"{ep.base_url}/v1/cleanup",
                json=payload,
                timeout=aiohttp.ClientTimeout(total=120),
            ) as resp:
                if resp.status != 200:
                    raise RuntimeError(f"LLM worker HTTP {resp.status}: {await resp.text()}")
                data = await resp.json()
        self.last_used_at = time.time()
        return data

    async def command_rewrite(
        self,
        selected_text: str,
        instruction: str,
        terms: list[str],
        *,
        max_tokens: int | None = None,
    ) -> dict[str, Any]:
        ep = await self.ensure_started()
        payload = {
            "selected_text": selected_text,
            "instruction": instruction,
            "terms": terms,
            "max_tokens": max_tokens or max(self.max_tokens, 512),
        }
        async with aiohttp.ClientSession() as session:
            async with session.post(
                f"{ep.base_url}/v1/command",
                json=payload,
                timeout=aiohttp.ClientTimeout(total=120),
            ) as resp:
                if resp.status != 200:
                    raise RuntimeError(f"LLM worker HTTP {resp.status}: {await resp.text()}")
                data = await resp.json()
        self.last_used_at = time.time()
        return data

    async def stop(self) -> None:
        async with self._lock:
            if self._proc is None:
                return
            if self._proc.returncode is None and self._proc.stdin is not None:
                try:
                    self._proc.stdin.write(b'{"command":"shutdown"}\n')
                    await self._proc.stdin.drain()
                    await asyncio.wait_for(self._proc.wait(), timeout=5.0)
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


def main() -> None:
    parser = argparse.ArgumentParser(description="Sotto supervised MLX LLM cleanup worker")
    parser.add_argument("--model", required=True)
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--max-tokens", type=int, default=384)
    parser.add_argument("--cache-limit-mb", type=int, default=512)
    parser.add_argument("--disable-thinking", action="store_true")
    parser.add_argument("--supervised", action="store_true")
    args = parser.parse_args()
    asyncio.run(_serve_worker(args))


if __name__ == "__main__":
    main()
