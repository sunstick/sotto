"""Clause-level streaming LLM pipeline for low-latency long dictation.

While the user is still speaking and `qwen3_asr_server /v1/realtime` streams live
previews, stable completed sentences are asynchronously dispatched to Stage-2 LLM
cleanup. On release (`commit`), finalized ASR text is verified against locked prefix
clauses; matching clauses reuse their pre-cleaned outputs so Stage-2 LLM only cleans
the short trailing clause.
"""
from __future__ import annotations

import asyncio
from dataclasses import dataclass
from difflib import SequenceMatcher
import re
import time
from typing import Any, Awaitable, Callable

# Split on CJK sentence terminators or English `.?!` not preceded by a digit (avoids `0.6B`, `1.7B`)
_SENTENCE_RE = re.compile(
    r"[^。？！?!\n]+(?:[。？！?!]+|(?<![0-9])\.(?=\s|$|[A-Z\u4e00-\u9fff]))"
)
_NORM_STRIP_RE = re.compile(r"[\s,，、。？！?!.:：;；\-—\"'“”‘’()（）]+")
_SELF_CORRECT_TAIL_RE = re.compile(r"(?:不对|错了|重来|wait\s+no|actually|sorry)", re.IGNORECASE)


def split_completed_sentences(text: str) -> tuple[list[str], str]:
    """Return (completed_sentences, trailing_incomplete_text)."""
    sentences: list[str] = []
    pos = 0
    for m in _SENTENCE_RE.finditer(text):
        start, end = m.span()
        chunk = text[pos:end].strip()
        if chunk:
            sentences.append(chunk)
        pos = end
    tail = text[pos:].strip()
    return sentences, tail


def _normalize_for_match(s: str) -> str:
    return _NORM_STRIP_RE.sub("", s).lower()


def _align_clause_prefix(final_text: str, start_idx: int, raw_clause: str, min_ratio: float = 0.78) -> int | None:
    """Try to align `raw_clause` at `final_text[start_idx:]`.

    Returns the end index in `final_text` if the prefix matches closely enough
    (tolerating minor ASR punctuation/casing changes between live preview and Final),
    or None if the Final ASR revised the clause significantly.
    """
    remaining = final_text[start_idx:]
    if not remaining.strip():
        return None

    # Candidate boundary in `remaining`: prefer matching up to the next sentence terminator
    # near the length of `raw_clause`, falling back to character-length window.
    target_norm = _normalize_for_match(raw_clause)
    if not target_norm:
        return start_idx

    best_end: int | None = None
    best_ratio = 0.0

    # Collect candidate cut points: sentence ends + length-based neighborhood
    cut_points: set[int] = set()
    for m in _SENTENCE_RE.finditer(remaining):
        cut_points.add(m.end())
    approx_len = len(raw_clause)
    for delta in (-6, -3, 0, 3, 6):
        c = approx_len + delta
        if 1 <= c <= len(remaining):
            cut_points.add(c)
    cut_points.add(len(remaining))

    for cut in sorted(cut_points):
        cand = remaining[:cut]
        cand_norm = _normalize_for_match(cand)
        if not cand_norm:
            continue
        # Reject wildly different lengths quickly
        len_ratio = min(len(cand_norm), len(target_norm)) / max(len(cand_norm), len(target_norm))
        if len_ratio < 0.65:
            continue
        ratio = SequenceMatcher(None, target_norm, cand_norm).ratio()
        if ratio > best_ratio:
            best_ratio = ratio
            best_end = cut

    if best_end is not None and best_ratio >= min_ratio:
        return start_idx + best_end
    return None


def _join_cleaned_clauses(clauses: list[str]) -> str:
    """Join cleaned clauses naturally for ZH/EN mixed text and numbered lists."""
    parts = [c.strip() for c in clauses if c and c.strip()]
    if not parts:
        return ""
    out = parts[0]
    for nxt in parts[1:]:
        # Put numbered list items on separate lines
        if re.match(r"^(?:\d+[.、)]|[-*]\s)", nxt):
            out = out.rstrip() + "\n" + nxt
            continue
        last_ch = out[-1]
        first_ch = nxt[0]
        if last_ch.isascii() and first_ch.isascii() and last_ch not in "\n":
            out = out + " " + nxt
        else:
            out = out + nxt
    return out


@dataclass
class LockedClause:
    index: int
    raw_text: str
    task: asyncio.Task[dict[str, Any]]
    dispatched_at: float


class ClausePipeline:
    """Tracks live ASR previews and pipelines stable completed sentences to Stage-2 LLM."""

    def __init__(
        self,
        *,
        cleanup_fn: Callable[[str], Awaitable[dict[str, Any]]],
        min_clause_chars: int = 10,
        min_tail_chars: int = 4,
        stability_hits: int = 2,
    ) -> None:
        self._cleanup_fn = cleanup_fn
        self._min_clause_chars = min_clause_chars
        self._min_tail_chars = min_tail_chars
        self._stability_hits = stability_hits

        self._seen_counts: dict[tuple[int, str], int] = {}
        self._locked: list[LockedClause] = []
        self._llm_lock = asyncio.Lock()

    @property
    def locked_count(self) -> int:
        return len(self._locked)

    def on_preview(self, full_preview_text: str, *, segment_is_final: bool = False) -> int:
        """Inspect latest preview text and dispatch newly stable sentences.

        Returns the number of newly dispatched clauses.
        """
        sentences, tail = split_completed_sentences(full_preview_text)
        if not sentences:
            return 0

        # Only consider sentences that already have subsequent speech after them,
        # unless the segment itself was finalized by the ASR server.
        eligible_count = len(sentences) if segment_is_final else (
            len(sentences) if len(tail) >= self._min_tail_chars else max(0, len(sentences) - 1)
        )

        dispatched = 0
        for idx in range(len(self._locked), eligible_count):
            sent = sentences[idx]
            if len(sent) < self._min_clause_chars:
                break
            key = (idx, sent)
            hits = self._seen_counts.get(key, 0) + 1
            self._seen_counts[key] = hits
            if not segment_is_final and hits < self._stability_hits:
                break

            task = asyncio.create_task(self._run_clause(sent))
            self._locked.append(
                LockedClause(index=idx, raw_text=sent, task=task, dispatched_at=time.perf_counter())
            )
            dispatched += 1
        return dispatched

    async def _run_clause(self, raw_clause: str) -> dict[str, Any]:
        async with self._llm_lock:
            return await self._cleanup_fn(raw_clause)

    async def finalize(self, final_raw_text: str) -> tuple[str, dict[str, Any]]:
        """Reconcile finalized ASR transcript against pre-cleaned clauses and clean only the tail."""
        t0 = time.perf_counter()
        if not final_raw_text.strip():
            await self.cancel()
            return "", {
                "llm_ms": 0.0,
                "llm_ttft_ms": 0.0,
                "pipelined_clauses": 0,
                "reused_clauses": 0,
                "prefix_cache_hit": False,
            }

        # Fast path: nothing was pipelined during recording (short utterance)
        if not self._locked:
            res = await self._cleanup_fn(final_raw_text)
            return res["clean_text"], {
                "llm_ms": res["total_ms"],
                "llm_ttft_ms": res["ttft_ms"],
                "llm_tps": res["tps"],
                "cached_prefix_tokens": res["cached_prefix_tokens"],
                "prefix_cache_hit": res["prefix_cache_hit"],
                "pipelined_clauses": 0,
                "reused_clauses": 0,
            }

        # Check which locked clauses still align cleanly with `final_raw_text`
        aligned_results: list[tuple[LockedClause, int]] = []
        cursor = 0
        for item in self._locked:
            # Stop reusing if the trailing text immediately starts with a self-correction
            # referencing the clause we locked!
            nxt_end = _align_clause_prefix(final_raw_text, cursor, item.raw_text)
            if nxt_end is None:
                break
            after_slice = final_raw_text[nxt_end : nxt_end + 16]
            if _SELF_CORRECT_TAIL_RE.search(after_slice):
                break
            aligned_results.append((item, nxt_end))
            cursor = nxt_end

        # Cancel any unaligned locked tasks so they don't waste GPU time
        aligned_set = {item.index for item, _ in aligned_results}
        for item in self._locked:
            if item.index not in aligned_set and not item.task.done():
                item.task.cancel()

        cleaned_prefix: list[str] = []
        last_cache_hit = False
        last_cached_tokens = 0
        for item, _ in aligned_results:
            res = await item.task
            cleaned_prefix.append(res["clean_text"])
            last_cache_hit = bool(res.get("prefix_cache_hit", last_cache_hit))
            last_cached_tokens = int(res.get("cached_prefix_tokens", last_cached_tokens))

        tail_raw = final_raw_text[cursor:].strip()
        tail_ttft_ms = 0.0
        tail_tps = 0.0
        if tail_raw:
            tail_res = await self._run_clause(tail_raw)
            cleaned_prefix.append(tail_res["clean_text"])
            tail_ttft_ms = float(tail_res["ttft_ms"])
            tail_tps = float(tail_res["tps"])
            last_cache_hit = bool(tail_res.get("prefix_cache_hit", last_cache_hit))
            last_cached_tokens = int(tail_res.get("cached_prefix_tokens", last_cached_tokens))

        final_clean = _join_cleaned_clauses(cleaned_prefix)
        llm_release_ms = round((time.perf_counter() - t0) * 1000.0, 1)
        return final_clean, {
            "llm_ms": llm_release_ms,
            "llm_ttft_ms": round(tail_ttft_ms, 1),
            "llm_tps": round(tail_tps, 1),
            "cached_prefix_tokens": last_cached_tokens,
            "prefix_cache_hit": last_cache_hit,
            "pipelined_clauses": len(self._locked),
            "reused_clauses": len(aligned_results),
            "tail_chars": len(tail_raw),
        }

    async def cancel(self) -> None:
        for item in self._locked:
            if not item.task.done():
                item.task.cancel()
        for item in self._locked:
            try:
                await item.task
            except (asyncio.CancelledError, Exception):
                pass
        self._locked.clear()
