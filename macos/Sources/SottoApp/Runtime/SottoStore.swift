import Foundation
import SQLite3

/// Native SQLite3 persistence for personal dictionary, voice snippets, and dictation history.
/// Schema is 100% compatible with the existing `~/.sotto/sotto.db`.
final class SottoStore: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.sunstick.sotto.store")
    private let dbURL: URL
    private var db: OpaquePointer?

    private static let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(dbURL: URL = SottoConfig.dbURL) {
        self.dbURL = dbURL
        try? FileManager.default.createDirectory(
            at: dbURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        queue.sync {
            openAndInitLocked()
        }
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    private func openAndInitLocked() {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(dbURL.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            // Per SQLite docs, handle may still be allocated even on open error.
            if let handle {
                sqlite3_close(handle)
            }
            return
        }
        self.db = handle
        sqlite3_busy_timeout(handle, 3000)

        let schema = """
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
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
        sqlite3_exec(handle, schema, nil, nil, nil)
    }

    // MARK: - Counts (O(1) for periodic telemetry)

    func countTerms() -> Int {
        queue.sync { countRowsLocked(table: "dictionary") }
    }

    func countSnippets() -> Int {
        queue.sync { countRowsLocked(table: "snippets") }
    }

    func countsAsync() async -> (terms: Int, snippets: Int) {
        await withCheckedContinuation { cont in
            queue.async { [weak self] in
                guard let self else {
                    cont.resume(returning: (0, 0))
                    return
                }
                cont.resume(returning: (
                    self.countRowsLocked(table: "dictionary"),
                    self.countRowsLocked(table: "snippets")
                ))
            }
        }
    }

    private func countRowsLocked(table: String) -> Int {
        guard let db else { return 0 }
        let sql = "SELECT COUNT(*) FROM \(table)"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return 0 }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    // MARK: - Dictionary

    func listTerms() -> [DictionaryEntry] {
        queue.sync { listTermsLocked() }
    }

    func listTermsAsync() async -> [DictionaryEntry] {
        await withCheckedContinuation { cont in
            queue.async { [weak self] in
                cont.resume(returning: self?.listTermsLocked() ?? [])
            }
        }
    }

    private func listTermsLocked() -> [DictionaryEntry] {
        guard let db else { return [] }
        let sql = "SELECT term, COALESCE(note, '') FROM dictionary ORDER BY term COLLATE NOCASE"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }

        var out: [DictionaryEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(DictionaryEntry(term: columnText(stmt, 0), note: columnText(stmt, 1)))
        }
        return out
    }

    func addTerm(_ term: String, note: String = "") {
        let cleaned = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let cleanedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)

        queue.sync {
            guard let db else { return }
            let sql = """
            INSERT INTO dictionary (term, note, created_at) VALUES (?, ?, ?)
            ON CONFLICT(term) DO UPDATE SET note=excluded.note
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, cleaned, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, cleanedNote, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
            _ = sqlite3_step(stmt)
        }
    }

    @discardableResult
    func removeTerm(_ term: String) -> Bool {
        let cleaned = term.trimmingCharacters(in: .whitespacesAndNewlines)
        return queue.sync {
            guard let db else { return false }
            let sql = "DELETE FROM dictionary WHERE term = ?"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, cleaned, -1, Self.SQLITE_TRANSIENT)
            guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
            return sqlite3_changes(db) > 0
        }
    }

    // MARK: - Snippets

    func listSnippets() -> [SnippetEntry] {
        queue.sync { listSnippetsLocked() }
    }

    func listSnippetsAsync() async -> [SnippetEntry] {
        await withCheckedContinuation { cont in
            queue.async { [weak self] in
                cont.resume(returning: self?.listSnippetsLocked() ?? [])
            }
        }
    }

    private func listSnippetsLocked() -> [SnippetEntry] {
        guard let db else { return [] }
        let sql = "SELECT trigger, expansion FROM snippets ORDER BY trigger COLLATE NOCASE"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }

        var out: [SnippetEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(SnippetEntry(trigger: columnText(stmt, 0), expansion: columnText(stmt, 1)))
        }
        return out
    }

    func addSnippet(trigger: String, expansion: String) {
        let cleaned = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }

        queue.sync {
            guard let db else { return }
            let sql = """
            INSERT INTO snippets (trigger, expansion, created_at) VALUES (?, ?, ?)
            ON CONFLICT(trigger) DO UPDATE SET expansion=excluded.expansion
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, cleaned, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, expansion, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
            _ = sqlite3_step(stmt)
        }
    }

    @discardableResult
    func removeSnippet(trigger: String) -> Bool {
        let cleaned = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
        return queue.sync {
            guard let db else { return false }
            let sql = "DELETE FROM snippets WHERE trigger = ?"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, cleaned, -1, Self.SQLITE_TRANSIENT)
            guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
            return sqlite3_changes(db) > 0
        }
    }

    // MARK: - History

    @discardableResult
    func recordHistory(
        source: String,
        mode: String,
        durationS: Double?,
        rawText: String,
        cleanText: String,
        timings: [String: Any],
        asrModel: String,
        llmModel: String?
    ) -> Int {
        let timingsJSON: String = {
            if let data = try? JSONSerialization.data(withJSONObject: timings),
               let str = String(data: data, encoding: .utf8)
            {
                return str
            }
            return "{}"
        }()

        return queue.sync {
            guard let db else { return 0 }
            let sql = """
            INSERT INTO history (
                created_at, source, mode, duration_s,
                raw_text, clean_text, timings_json, asr_model, llm_model
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return 0 }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
            sqlite3_bind_text(stmt, 2, source, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, mode, -1, Self.SQLITE_TRANSIENT)
            if let durationS {
                sqlite3_bind_double(stmt, 4, durationS)
            } else {
                sqlite3_bind_null(stmt, 4)
            }
            sqlite3_bind_text(stmt, 5, rawText, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 6, cleanText, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 7, timingsJSON, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 8, asrModel, -1, Self.SQLITE_TRANSIENT)
            if let llmModel {
                sqlite3_bind_text(stmt, 9, llmModel, -1, Self.SQLITE_TRANSIENT)
            } else {
                sqlite3_bind_null(stmt, 9)
            }
            guard sqlite3_step(stmt) == SQLITE_DONE else { return 0 }
            return Int(sqlite3_last_insert_rowid(db))
        }
    }

    func recentHistory(limit: Int = 10) -> [HistoryItem] {
        queue.sync { recentHistoryLocked(limit: limit) }
    }

    func recentHistoryAsync(limit: Int = 10) async -> [HistoryItem] {
        await withCheckedContinuation { cont in
            queue.async { [weak self] in
                cont.resume(returning: self?.recentHistoryLocked(limit: limit) ?? [])
            }
        }
    }

    private func recentHistoryLocked(limit: Int) -> [HistoryItem] {
        guard let db else { return [] }
        let sql = """
        SELECT id, created_at, source, mode, duration_s, raw_text, clean_text, timings_json
        FROM history ORDER BY id DESC LIMIT ?
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int(stmt, 1, Int32(max(1, min(100, limit))))
        var items: [HistoryItem] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = Int(sqlite3_column_int64(stmt, 0))
            let createdAt = sqlite3_column_double(stmt, 1)
            let source = columnText(stmt, 2)
            let mode = columnText(stmt, 3)
            let durationS: Double? = sqlite3_column_type(stmt, 4) == SQLITE_NULL
                ? nil
                : sqlite3_column_double(stmt, 4)
            let rawText = columnText(stmt, 5)
            let cleanText = columnText(stmt, 6)
            let timingsStr = columnText(stmt, 7)

            var decodedTimings: [String: AnyCodableValue]? = nil
            if let data = timingsStr.data(using: .utf8) {
                decodedTimings = try? JSONDecoder().decode([String: AnyCodableValue].self, from: data)
            }

            items.append(
                HistoryItem(
                    id: id,
                    created_at: createdAt,
                    source: source,
                    mode: mode,
                    duration_s: durationS,
                    raw_text: rawText,
                    clean_text: cleanText,
                    timings_ms: decodedTimings
                )
            )
        }
        return items
    }

    private func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String {
        guard let cStr = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: cStr)
    }
}
