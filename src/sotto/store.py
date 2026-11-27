"""SQLite persistence for personal dictionary, snippets, and dictation history."""
from __future__ import annotations

import json
import sqlite3
import time
from pathlib import Path
from typing import Any

from sotto.config import DB_PATH, SOTTO_HOME


class SottoStore:
    def __init__(self, db_path: Path = DB_PATH) -> None:
        SOTTO_HOME.mkdir(parents=True, exist_ok=True)
        self.db_path = db_path
        self._init_schema()

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(self.db_path)
        conn.row_factory = sqlite3.Row
        return conn

    def _init_schema(self) -> None:
        with self._connect() as conn:
            conn.executescript(
                """
                CREATE TABLE IF NOT EXISTS dictionary (
                    term TEXT PRIMARY KEY,
                    note TEXT DEFAULT '',
                    created_at REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS snippets (
                    trigger TEXT PRIMARY KEY,
                    expansion TEXT NOT NULL,
                    created_at REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS history (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    created_at REAL NOT NULL,
                    source TEXT NOT NULL,
                    mode TEXT NOT NULL,
                    duration_s REAL,
                    raw_text TEXT NOT NULL,
                    clean_text TEXT NOT NULL,
                    timings_json TEXT NOT NULL,
                    asr_model TEXT NOT NULL,
                    llm_model TEXT
                );
                """
            )

    # --- Dictionary ---
    def list_terms(self) -> list[dict[str, Any]]:
        with self._connect() as conn:
            rows = conn.execute(
                "SELECT term, note, created_at FROM dictionary ORDER BY term COLLATE NOCASE"
            ).fetchall()
        return [dict(r) for r in rows]

    def add_term(self, term: str, note: str = "") -> None:
        term = term.strip()
        if not term:
            return
        with self._connect() as conn:
            conn.execute(
                "INSERT INTO dictionary (term, note, created_at) VALUES (?, ?, ?) "
                "ON CONFLICT(term) DO UPDATE SET note=excluded.note",
                (term, note.strip(), time.time()),
            )

    def remove_term(self, term: str) -> bool:
        with self._connect() as conn:
            cur = conn.execute("DELETE FROM dictionary WHERE term = ?", (term.strip(),))
        return cur.rowcount > 0

    def seed_defaults(self, default_terms: list[str]) -> None:
        if self.list_terms():
            return
        for t in default_terms:
            self.add_term(t)

    # --- Snippets ---
    def list_snippets(self) -> list[dict[str, Any]]:
        with self._connect() as conn:
            rows = conn.execute(
                "SELECT trigger, expansion, created_at FROM snippets ORDER BY trigger COLLATE NOCASE"
            ).fetchall()
        return [dict(r) for r in rows]

    def add_snippet(self, trigger: str, expansion: str) -> None:
        trigger = trigger.strip()
        if not trigger:
            return
        with self._connect() as conn:
            conn.execute(
                "INSERT INTO snippets (trigger, expansion, created_at) VALUES (?, ?, ?) "
                "ON CONFLICT(trigger) DO UPDATE SET expansion=excluded.expansion",
                (trigger, expansion, time.time()),
            )

    def remove_snippet(self, trigger: str) -> bool:
        with self._connect() as conn:
            cur = conn.execute("DELETE FROM snippets WHERE trigger = ?", (trigger.strip(),))
        return cur.rowcount > 0

    # --- History ---
    def record_history(
        self,
        *,
        source: str,
        mode: str,
        duration_s: float | None,
        raw_text: str,
        clean_text: str,
        timings_ms: dict[str, Any],
        asr_model: str,
        llm_model: str | None,
    ) -> int:
        with self._connect() as conn:
            cur = conn.execute(
                """
                INSERT INTO history (
                    created_at, source, mode, duration_s,
                    raw_text, clean_text, timings_json, asr_model, llm_model
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    time.time(),
                    source,
                    mode,
                    duration_s,
                    raw_text,
                    clean_text,
                    json.dumps(timings_ms, ensure_ascii=False),
                    asr_model,
                    llm_model,
                ),
            )
            return int(cur.lastrowid)

    def recent_history(self, limit: int = 10) -> list[dict[str, Any]]:
        with self._connect() as conn:
            rows = conn.execute(
                "SELECT * FROM history ORDER BY id DESC LIMIT ?", (limit,)
            ).fetchall()
        out = []
        for r in rows:
            d = dict(r)
            d["timings_ms"] = json.loads(d.pop("timings_json"))
            out.append(d)
        return out
