"""sotto — CLI for 100% local Wispr Flow on Apple Silicon."""
from __future__ import annotations

import asyncio
import json
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Any, Optional

import aiohttp
import typer
from rich.console import Console
from rich.live import Live
from rich.panel import Panel
from rich.table import Table
from rich.text import Text

from sotto.config import LOG_PATH, SOCKET_PATH, SOTTO_HOME, SottoConfig
from sotto.store import SottoStore

app = typer.Typer(help="Sotto — 100% local Wispr Flow powered by sglang-omni MLX", no_args_is_help=True)
dict_app = typer.Typer(help="Manage personal dictionary / hotwords")
snippet_app = typer.Typer(help="Manage voice snippets (trigger -> expansion)")
app.add_typer(dict_app, name="dict")
app.add_typer(snippet_app, name="snippet")

console = Console()


def _copy_to_clipboard(text: str) -> bool:
    try:
        subprocess.run(["pbcopy"], input=text.encode("utf-8"), check=True)
        return True
    except Exception:
        return False


def _read_clipboard() -> str:
    try:
        return subprocess.check_output(["pbpaste"]).decode("utf-8")
    except Exception:
        return ""


def _unix_session() -> aiohttp.ClientSession:
    connector = aiohttp.UnixConnector(path=str(SOCKET_PATH))
    return aiohttp.ClientSession(connector=connector)


async def _api_json(method: str, path: str, payload: dict[str, Any] | None = None, timeout_s: float = 180.0) -> dict[str, Any]:
    if not SOCKET_PATH.exists():
        raise RuntimeError("sottod is not running. Start it with: sotto up")
    async with _unix_session() as session:
        async with session.request(
            method,
            f"http://localhost{path}",
            json=payload,
            timeout=aiohttp.ClientTimeout(total=timeout_s),
        ) as resp:
            data = await resp.json()
            if resp.status >= 400:
                raise RuntimeError(data.get("error", f"HTTP {resp.status}"))
            return data


def _is_daemon_alive() -> bool:
    if not SOCKET_PATH.exists():
        return False
    try:
        asyncio.run(_api_json("GET", "/v1/health", timeout_s=2.0))
        return True
    except Exception:
        return False


def _ensure_daemon_running(warm: bool = False) -> None:
    if _is_daemon_alive():
        return
    SOTTO_HOME.mkdir(parents=True, exist_ok=True)
    log_f = open(LOG_PATH, "ab")
    cmd = [sys.executable, "-m", "sotto.daemon", "--log-file", str(LOG_PATH)]
    subprocess.Popen(
        cmd,
        stdout=log_f,
        stderr=log_f,
        stdin=subprocess.DEVNULL,
        start_new_session=True,
    )
    t0 = time.perf_counter()
    while time.perf_counter() - t0 < 15.0:
        if _is_daemon_alive():
            break
        time.sleep(0.15)
    else:
        raise RuntimeError(f"sottod failed to start; inspect {LOG_PATH}")

    if warm:
        asyncio.run(_api_json("POST", "/v1/warmup", {"asr": True, "llm": True}, timeout_s=180.0))


@app.command()
def up(
    warm: bool = typer.Option(True, "--warm/--no-warm", help="Pre-warm ASR and Stage-2 LLM on startup"),
    llm_model: Optional[str] = typer.Option(None, "--llm-model", help="Override Stage-2 LLM repo in config"),
    asr_model: Optional[str] = typer.Option(None, "--asr-model", help="Override Stage-1 ASR repo in config"),
) -> None:
    """Start sottod in the background."""
    cfg = SottoConfig.load()
    changed = False
    if llm_model:
        cfg.llm_model_repo = llm_model
        cfg.llm_disable_thinking = "Instruct-2507" not in llm_model and "Qwen3-" in llm_model
        changed = True
    if asr_model:
        cfg.asr_model_repo = asr_model
        changed = True
    if changed:
        cfg.save()
        if _is_daemon_alive():
            console.print("[yellow]Config updated; restarting sottod...[/yellow]")
            asyncio.run(_api_json("POST", "/v1/shutdown", timeout_s=10.0))
            time.sleep(0.5)

    already = _is_daemon_alive()
    with console.status("[bold cyan]Starting sottod" + (" & warming models..." if warm else "..."), spinner="dots"):
        _ensure_daemon_running(warm=False)
        if warm:
            w = asyncio.run(_api_json("POST", "/v1/warmup", {"asr": True, "llm": True}, timeout_s=180.0))
            console.print(f"[green]sottod ready[/green] (warmup {w['total_s']}s)")
        else:
            console.print("[green]sottod already running[/green]" if already else "[green]sottod started (cold)[/green]")
    status()


@app.command()
def down() -> None:
    """Gracefully stop sottod and all supervised model servers."""
    if not _is_daemon_alive():
        console.print("[dim]sottod is not running.[/dim]")
        return
    asyncio.run(_api_json("POST", "/v1/shutdown", timeout_s=10.0))
    for _ in range(30):
        if not SOCKET_PATH.exists():
            break
        time.sleep(0.1)
    console.print("[green]sottod stopped.[/green]")


@app.command()
def unload(
    target: str = typer.Option("all", "--target", "-t", help="all | llm | asr"),
) -> None:
    """Unload warm model workers to reclaim unified memory immediately."""
    res = asyncio.run(_api_json("POST", "/v1/unload", {"target": target}))
    console.print(f"Unloaded: [bold]{', '.join(res['unloaded']) or 'nothing warm'}[/bold]")


@app.command()
def status() -> None:
    """Show daemon status, loaded models, and true unified memory footprint."""
    if not _is_daemon_alive():
        console.print("[yellow]sottod is stopped.[/yellow] Run [bold]sotto up[/bold] to start.")
        return
    st = asyncio.run(_api_json("GET", "/v1/status"))
    table = Table(title=f"Sotto Status (Combined Unified Mem: {st['combined_footprint_mb']:.0f} MB)")
    table.add_column("Component", style="bold")
    table.add_column("State")
    table.add_column("Model / Info")
    table.add_column("PID", justify="right")
    table.add_column("RSS", justify="right")
    table.add_column("Unified Mem", justify="right")

    d = st["daemon"]
    table.add_row(
        "sottod",
        "[green]running[/green]",
        f"uptime {d['uptime_s']}s | dict {st['dictionary_terms']} | snippets {st.get('snippets_count', 0)}",
        str(d["pid"]),
        f"{d['memory']['rss_mb'] or '-'} MB",
        f"{d['memory']['footprint_mb'] or '-'} MB",
    )
    for label, key in (("Stage 1 · ASR", "asr"), ("Stage 2 · LLM", "llm")):
        s = st[key]
        state_str = "[green]warm[/green]" if s["state"] == "warm" else "[dim]cold[/dim]"
        info = s["model"]
        if s["state"] == "warm":
            info += f" (port {s['port']}, idle {s['idle_s']}s)"
        table.add_row(
            label,
            state_str,
            info,
            str(s["pid"] or "-"),
            f"{s['memory']['rss_mb']} MB" if s["memory"]["rss_mb"] is not None else "-",
            f"{s['memory']['footprint_mb']} MB" if s["memory"]["footprint_mb"] is not None else "-",
        )
    console.print(table)


@app.command("file")
def dictate_file(
    path: Path = typer.Argument(..., exists=True, help="Audio file (wav, mp3, m4a, etc.)"),
    mode: str = typer.Option("clean", "--mode", "-m", help="clean | raw"),
    style: str = typer.Option("default", "--style", "-s", help="default | chat | email | code"),
    copy: bool = typer.Option(False, "--copy/--no-copy", help="Copy cleaned output to macOS clipboard"),
    language: Optional[str] = typer.Option(None, "--language", "-l", help="Optional language hint"),
) -> None:
    """Transcribe and clean an audio file through sottod."""
    _ensure_daemon_running(warm=False)
    with console.status(f"[cyan]Processing {path.name} ({mode}/{style})...", spinner="dots"):
        res = asyncio.run(
            _api_json(
                "POST",
                "/v1/dictate/file",
                {"path": str(path), "mode": mode, "style": style, "language": language},
                timeout_s=180.0,
            )
        )
    _print_dictation_result(res, copy=copy)


@app.command()
def rec(
    mode: str = typer.Option("clean", "--mode", "-m", help="clean | raw"),
    style: str = typer.Option("default", "--style", "-s", help="default | chat | email | code"),
    pipeline: bool = typer.Option(True, "--pipeline/--no-pipeline", help="Enable clause-level LLM pipelining during speech"),
    copy: bool = typer.Option(True, "--copy/--no-copy", help="Copy final result to macOS clipboard"),
    language: Optional[str] = typer.Option(None, "--language", "-l", help="Optional language hint"),
    device: Optional[int] = typer.Option(None, "--device", help="Input audio device index"),
) -> None:
    """Record from microphone with live sglang-omni preview; press Enter to finish."""
    _ensure_daemon_running(warm=False)
    res = asyncio.run(
        _run_live_recording(
            mode=mode,
            style=style,
            pipeline=pipeline,
            language=language,
            device=device,
        )
    )
    if res:
        _print_dictation_result(res, copy=copy)


@app.command()
def cmd(
    text: Optional[str] = typer.Option(None, "--text", "-t", help="Selected text to rewrite"),
    from_clipboard: bool = typer.Option(False, "--from-clipboard", "-p", help="Read selected text from macOS clipboard"),
    instruction: Optional[str] = typer.Option(None, "--instruction", "-i", help="Text instruction (skips mic recording)"),
    audio_file: Optional[Path] = typer.Option(None, "--file", "-f", exists=True, help="Audio file containing spoken instruction"),
    copy: bool = typer.Option(True, "--copy/--no-copy", help="Copy rewritten text back to clipboard"),
    device: Optional[int] = typer.Option(None, "--device", help="Input audio device index"),
) -> None:
    """Voice Command Mode: rewrite selected/clipboard text using a spoken instruction."""
    selected = _read_clipboard() if from_clipboard else (text or "")
    if not selected.strip():
        console.print("[red]No selected text provided.[/red] Pass --text '...' or --from-clipboard.")
        raise typer.Exit(code=1)

    _ensure_daemon_running(warm=False)
    if instruction:
        with console.status("[cyan]Rewriting text...", spinner="dots"):
            res = asyncio.run(
                _api_json(
                    "POST",
                    "/v1/command/text",
                    {"selected_text": selected, "instruction": instruction},
                    timeout_s=180.0,
                )
            )
    elif audio_file:
        with console.status(f"[cyan]Running voice command from {audio_file.name}...", spinner="dots"):
            res = asyncio.run(
                _api_json(
                    "POST",
                    "/v1/dictate/file",
                    {"path": str(audio_file), "mode": "command", "selected_text": selected},
                    timeout_s=180.0,
                )
            )
    else:
        console.print(Panel(selected[:400], title="Selected Text", border_style="blue"))
        res = asyncio.run(
            _run_live_recording(
                mode="command",
                style="default",
                pipeline=False,
                language=None,
                device=device,
                selected_text=selected,
            )
        )
    if res:
        _print_dictation_result(res, copy=copy, title="Rewritten Output")


async def _run_live_recording(
    *,
    mode: str,
    style: str,
    pipeline: bool,
    language: str | None,
    device: int | None,
    selected_text: str = "",
) -> dict[str, Any] | None:
    import sounddevice as sd

    cfg = SottoConfig.load()
    audio_q: asyncio.Queue[bytes | None] = asyncio.Queue()
    stop_event = asyncio.Event()
    loop = asyncio.get_running_loop()

    def _wait_enter() -> None:
        try:
            sys.stdin.readline()
        except Exception:
            pass
        loop.call_soon_threadsafe(stop_event.set)

    def _audio_cb(indata, _frames, _time_info, _status) -> None:
        loop.call_soon_threadsafe(audio_q.put_nowait, bytes(indata))

    qs = f"?mode={mode}&style={style}&pipeline={'1' if pipeline else '0'}" + (
        f"&language={language}" if language else ""
    )
    async with _unix_session() as session:
        async with session.ws_connect(f"http://localhost/v1/dictate/stream{qs}") as ws:
            first = await ws.receive_json()
            if first.get("type") != "ready":
                console.print(f"[red]Stream error:[/red] {first}")
                return None

            if selected_text:
                await ws.send_json({"type": "start", "mode": mode, "style": style, "selected_text": selected_text})

            preview_text = ""
            pipelined_n = 0
            t_start = time.perf_counter()
            title = (
                "Sotto Voice Command (Speak instruction, press Enter)"
                if mode == "command"
                else f"Sotto Live Dictation [{mode}/{style}] (Press Enter to finish)"
            )

            def _render_panel(status_line: str) -> Panel:
                elapsed = time.perf_counter() - t_start
                pipe_badge = f"  |  pipelined {pipelined_n} clauses" if pipelined_n else ""
                body = Text()
                body.append(f"{status_line}  [{elapsed:.1f}s{pipe_badge}]\n\n", style="bold cyan")
                body.append(preview_text or "(listening...)", style="white" if preview_text else "dim")
                return Panel(body, title=title, border_style="cyan")

            threading.Thread(target=_wait_enter, daemon=True).start()

            result_holder: dict[str, Any] = {}
            done_evt = asyncio.Event()

            with Live(_render_panel("● Recording"), console=console, refresh_per_second=10) as live:
                async def _recv_loop() -> None:
                    nonlocal preview_text, pipelined_n
                    async for msg in ws:
                        if msg.type != aiohttp.WSMsgType.TEXT:
                            continue
                        ev = json.loads(msg.data)
                        etype = ev.get("type")
                        if etype == "preview":
                            preview_text = ev.get("text", "")
                            pipelined_n = int(ev.get("pipelined_clauses", pipelined_n))
                            live.update(_render_panel("● Recording"))
                        elif etype == "result":
                            result_holder["data"] = ev
                            done_evt.set()
                            break
                        elif etype == "error":
                            result_holder["error"] = ev
                            done_evt.set()
                            break

                async def _send_loop() -> None:
                    while True:
                        chunk = await audio_q.get()
                        if chunk is None:
                            break
                        await ws.send_bytes(chunk)

                recv_task = asyncio.create_task(_recv_loop())
                send_task = asyncio.create_task(_send_loop())

                stream = sd.RawInputStream(
                    samplerate=cfg.sample_rate,
                    channels=cfg.channels,
                    dtype="int16",
                    blocksize=1600,  # 100ms chunks
                    device=device,
                    callback=_audio_cb,
                )
                try:
                    with stream:
                        await stop_event.wait()
                except KeyboardInterrupt:
                    pass
                finally:
                    await audio_q.put(None)
                    await send_task

                live.update(_render_panel("⟳ Finalizing & cleaning..."))
                await ws.send_json(
                    {
                        "type": "commit",
                        "mode": mode,
                        "style": style,
                        "selected_text": selected_text,
                        "final_reuse": True,
                    }
                )
                await asyncio.wait_for(done_evt.wait(), timeout=60.0)
                recv_task.cancel()

            if "error" in result_holder:
                console.print(f"[red]Error:[/red] {result_holder['error']}")
                return None
            return result_holder.get("data")


def _print_dictation_result(res: dict[str, Any], *, copy: bool, title: str = "Clean Output") -> None:
    t = res.get("timings_ms", {})
    asr_key = "asr_release_ms" if "asr_release_ms" in t else "asr_ms"
    e2e_key = "release_e2e_ms" if "release_e2e_ms" in t else "e2e_ms"
    hit_tag = " [green](KV cache hit)[/green]" if t.get("prefix_cache_hit") else ""
    pipe_tag = (
        f" [cyan](pipelined {t['reused_clauses']}/{t['pipelined_clauses']} clauses)[/cyan]"
        if t.get("pipelined_clauses")
        else ""
    )

    console.print(Panel(res.get("clean_text", ""), title=title, border_style="green"))
    if res.get("raw_text") and res.get("raw_text") != res.get("clean_text"):
        label = "Instruction" if res.get("mode") == "command" else "Raw ASR"
        console.print(f"[dim]{label}:[/dim] {res['raw_text']}")
    console.print(
        f"[dim]Audio {res.get('duration_s', 0)}s | "
        f"ASR {t.get(asr_key, 0)}ms | "
        f"LLM {t.get('llm_ms', 0)}ms (TTFT {t.get('llm_ttft_ms', 0)}ms) | "
        f"Total {t.get(e2e_key, 0)}ms[/dim]{hit_tag}{pipe_tag}"
    )
    if copy and res.get("clean_text"):
        if _copy_to_clipboard(res["clean_text"]):
            console.print("[dim]Copied to clipboard.[/dim]")


# --- Dictionary subcommands ---

@dict_app.command("list")
def dict_list() -> None:
    """List personal dictionary / hotword terms."""
    store = SottoStore()
    store.seed_defaults(SottoConfig.load().default_hotwords)
    terms = store.list_terms()
    table = Table(title=f"Personal Dictionary ({len(terms)} terms)")
    table.add_column("Term", style="bold cyan")
    table.add_column("Note")
    for row in terms:
        table.add_row(row["term"], row["note"] or "")
    console.print(table)


@dict_app.command("add")
def dict_add(term: str, note: str = typer.Option("", "--note", "-n")) -> None:
    """Add a term to the personal dictionary."""
    store = SottoStore()
    store.add_term(term, note)
    console.print(f"[green]Added:[/green] {term}")


@dict_app.command("rm")
def dict_rm(term: str) -> None:
    """Remove a term from the personal dictionary."""
    store = SottoStore()
    if store.remove_term(term):
        console.print(f"[yellow]Removed:[/yellow] {term}")
    else:
        console.print(f"[red]Not found:[/red] {term}")


# --- Snippet subcommands ---

@snippet_app.command("list")
def snippet_list() -> None:
    """List configured voice snippets."""
    store = SottoStore()
    rows = store.list_snippets()
    if not rows:
        console.print("[dim]No snippets configured. Add one with: sotto snippet add <trigger> <expansion>[/dim]")
        return
    table = Table(title=f"Voice Snippets ({len(rows)})")
    table.add_column("Trigger", style="bold cyan")
    table.add_column("Expansion")
    for r in rows:
        table.add_row(r["trigger"], r["expansion"])
    console.print(table)


@snippet_app.command("add")
def snippet_add(trigger: str, expansion: str) -> None:
    """Add or update a voice snippet."""
    store = SottoStore()
    store.add_snippet(trigger, expansion)
    console.print(f"[green]Saved snippet:[/green] {trigger} -> {expansion}")


@snippet_app.command("rm")
def snippet_rm(trigger: str) -> None:
    """Remove a voice snippet."""
    store = SottoStore()
    if store.remove_snippet(trigger):
        console.print(f"[yellow]Removed snippet:[/yellow] {trigger}")
    else:
        console.print(f"[red]Not found:[/red] {trigger}")


@app.command()
def history(limit: int = typer.Option(10, "-n", "--limit")) -> None:
    """Show recent dictation history and latencies."""
    store = SottoStore()
    rows = store.recent_history(limit=limit)
    if not rows:
        console.print("[dim]No history yet.[/dim]")
        return
    table = Table(title=f"Recent Dictations (last {len(rows)})")
    table.add_column("ID", justify="right")
    table.add_column("Source")
    table.add_column("Mode")
    table.add_column("E2E ms", justify="right")
    table.add_column("Clean Text")
    for r in rows:
        t = r["timings_ms"]
        e2e = t.get("release_e2e_ms", t.get("e2e_ms", "-"))
        table.add_row(str(r["id"]), r["source"], r["mode"], str(e2e), r["clean_text"][:90])
    console.print(table)
