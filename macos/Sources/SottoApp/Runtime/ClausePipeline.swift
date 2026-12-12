import Foundation

/// Clause-level streaming LLM pipeline for low-latency long dictation (native Swift port).
actor ClausePipeline {
    private struct LockedClause {
        let index: Int
        let rawText: String
        let task: Task<LLMCleanupResult, Error>
    }

    private let cleanupFn: @Sendable (String) async throws -> LLMCleanupResult
    private let minClauseChars: Int
    private let minTailChars: Int
    private let stabilityHits: Int

    private var seenCounts: [String: Int] = [:]
    private var locked: [LockedClause] = []

    // Serialize clause LLM calls so single-slot llama-server never contends with itself
    private var lastQueuedTask: Task<LLMCleanupResult, Error>?

    private static let sentenceRegex = try! NSRegularExpression(
        pattern: #"[^。？！?!\n]+(?:[。？！?!]+|(?<![0-9])\.(?=\s|$|[A-Z\u4e00-\u9fff]))"#
    )
    private static let normStripRegex = try! NSRegularExpression(
        pattern: #"[\s,，、。？！?!.:：;；\-—"'“”‘’()（）]+"#
    )
    private static let selfCorrectTailRegex = try! NSRegularExpression(
        pattern: #"(?:不对|错了|重来|wait\s+no|actually|sorry)"#,
        options: [.caseInsensitive]
    )
    private static let listItemRegex = try! NSRegularExpression(
        pattern: #"^(?:\d+[.、)]|[-*]\s)"#
    )

    init(
        cleanupFn: @escaping @Sendable (String) async throws -> LLMCleanupResult,
        minClauseChars: Int = 10,
        minTailChars: Int = 4,
        stabilityHits: Int = 2
    ) {
        self.cleanupFn = cleanupFn
        self.minClauseChars = minClauseChars
        self.minTailChars = minTailChars
        self.stabilityHits = stabilityHits
    }

    var lockedCount: Int { locked.count }

    func onPreview(_ fullPreviewText: String, segmentIsFinal: Bool = false) -> Int {
        let (sentences, tail) = Self.splitCompletedSentences(fullPreviewText)
        guard !sentences.isEmpty else { return 0 }

        let eligibleCount: Int
        if segmentIsFinal {
            eligibleCount = sentences.count
        } else if tail.count >= minTailChars {
            eligibleCount = sentences.count
        } else {
            eligibleCount = max(0, sentences.count - 1)
        }

        var dispatched = 0
        guard locked.count < eligibleCount else { return 0 }

        for idx in locked.count..<eligibleCount {
            let sent = sentences[idx]
            if sent.count < minClauseChars {
                break
            }
            let key = "\(idx)::\(sent)"
            let hits = (seenCounts[key] ?? 0) + 1
            seenCounts[key] = hits
            if !segmentIsFinal && hits < stabilityHits {
                break
            }
            let task = enqueueClause(sent)
            locked.append(LockedClause(index: idx, rawText: sent, task: task))
            dispatched += 1
        }
        return dispatched
    }

    private func enqueueClause(_ rawClause: String) -> Task<LLMCleanupResult, Error> {
        let prev = lastQueuedTask
        let fn = cleanupFn
        let next = Task<LLMCleanupResult, Error> {
            _ = try? await prev?.value
            try Task.checkCancellation()
            return try await fn(rawClause)
        }
        lastQueuedTask = next
        return next
    }

    func finalize(_ finalRawText: String) async throws -> (cleanText: String, timings: [String: Any]) {
        let t0 = CFAbsoluteTimeGetCurrent()
        let trimmed = finalRawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            await cancel()
            return ("", [
                "llm_ms": 0.0,
                "llm_ttft_ms": 0.0,
                "pipelined_clauses": 0,
                "reused_clauses": 0,
                "prefix_cache_hit": false,
            ])
        }

        // Short utterance fast path: nothing pipelined yet
        if locked.isEmpty {
            let res = try await cleanupFn(finalRawText)
            return (res.cleanText, [
                "llm_ms": res.totalMS,
                "llm_ttft_ms": res.ttftMS,
                "llm_tps": res.tps,
                "cached_prefix_tokens": res.cachedPrefixTokens,
                "prefix_cache_hit": res.prefixCacheHit,
                "pipelined_clauses": 0,
                "reused_clauses": 0,
            ])
        }

        // Align locked prefix clauses against finalized ASR text
        var aligned: [(LockedClause, String.Index)] = []
        var cursor = finalRawText.startIndex
        for item in locked {
            guard let nextEnd = Self.alignClausePrefix(
                finalText: finalRawText,
                startIndex: cursor,
                rawClause: item.rawText
            ) else {
                break
            }
            let afterSlice = String(finalRawText[nextEnd...].prefix(16))
            let afterRange = NSRange(afterSlice.startIndex..., in: afterSlice)
            if Self.selfCorrectTailRegex.firstMatch(in: afterSlice, range: afterRange) != nil {
                break
            }
            aligned.append((item, nextEnd))
            cursor = nextEnd
        }

        let alignedIndices = Set(aligned.map(\.0.index))
        for item in locked where !alignedIndices.contains(item.index) {
            item.task.cancel()
        }

        var cleanedParts: [String] = []
        var lastCacheHit = false
        var lastCachedTokens = 0
        for (item, _) in aligned {
            let res = try await item.task.value
            cleanedParts.append(res.cleanText)
            lastCacheHit = res.prefixCacheHit
            lastCachedTokens = res.cachedPrefixTokens
        }

        let tailRaw = String(finalRawText[cursor...]).trimmingCharacters(in: .whitespacesAndNewlines)
        var tailTTFT = 0.0
        var tailTPS = 0.0
        if !tailRaw.isEmpty {
            let tailTask = enqueueClause(tailRaw)
            let tailRes = try await tailTask.value
            cleanedParts.append(tailRes.cleanText)
            tailTTFT = tailRes.ttftMS
            tailTPS = tailRes.tps
            lastCacheHit = tailRes.prefixCacheHit
            lastCachedTokens = tailRes.cachedPrefixTokens
        }

        let joined = Self.joinCleanedClauses(cleanedParts)
        let llmMS = ((CFAbsoluteTimeGetCurrent() - t0) * 1000.0 * 10).rounded() / 10
        return (joined, [
            "llm_ms": llmMS,
            "llm_ttft_ms": tailTTFT,
            "llm_tps": tailTPS,
            "cached_prefix_tokens": lastCachedTokens,
            "prefix_cache_hit": lastCacheHit,
            "pipelined_clauses": locked.count,
            "reused_clauses": aligned.count,
            "tail_chars": tailRaw.count,
        ])
    }

    func cancel() async {
        for item in locked {
            item.task.cancel()
        }
        lastQueuedTask?.cancel()
        lastQueuedTask = nil
        locked.removeAll()
    }

    // MARK: - Text Splitting & Alignment Helpers

    private static func splitCompletedSentences(_ text: String) -> ([String], String) {
        let nsRange = NSRange(text.startIndex..., in: text)
        let matches = sentenceRegex.matches(in: text, range: nsRange)
        var sentences: [String] = []
        var pos = text.startIndex

        for m in matches {
            guard let r = Range(m.range, in: text) else { continue }
            let chunk = String(text[pos..<r.upperBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !chunk.isEmpty {
                sentences.append(chunk)
            }
            pos = r.upperBound
        }
        let tail = String(text[pos...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (sentences, tail)
    }

    private static func normalizeForMatch(_ s: String) -> String {
        let r = NSRange(s.startIndex..., in: s)
        return normStripRegex.stringByReplacingMatches(in: s, range: r, withTemplate: "").lowercased()
    }

    private static func alignClausePrefix(
        finalText: String,
        startIndex: String.Index,
        rawClause: String,
        minRatio: Double = 0.78
    ) -> String.Index? {
        let remaining = String(finalText[startIndex...])
        guard !remaining.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        let targetNorm = normalizeForMatch(rawClause)
        guard !targetNorm.isEmpty else { return startIndex }

        var cutOffsets = Set<Int>()
        let remNSRange = NSRange(remaining.startIndex..., in: remaining)
        for m in sentenceRegex.matches(in: remaining, range: remNSRange) {
            if let r = Range(m.range, in: remaining) {
                cutOffsets.insert(remaining.distance(from: remaining.startIndex, to: r.upperBound))
            }
        }
        let approxLen = rawClause.count
        for delta in [-6, -3, 0, 3, 6] {
            let c = approxLen + delta
            if c >= 1 && c <= remaining.count {
                cutOffsets.insert(c)
            }
        }
        cutOffsets.insert(remaining.count)

        var bestOffset: Int?
        var bestRatio = 0.0

        for cut in cutOffsets.sorted() {
            let endIdx = remaining.index(remaining.startIndex, offsetBy: cut)
            let cand = String(remaining[..<endIdx])
            let candNorm = normalizeForMatch(cand)
            guard !candNorm.isEmpty else { continue }

            let lenRatio = Double(min(candNorm.count, targetNorm.count)) / Double(max(candNorm.count, targetNorm.count))
            if lenRatio < 0.65 { continue }

            let ratio = similarityRatio(candNorm, targetNorm)
            if ratio > bestRatio {
                bestRatio = ratio
                bestOffset = cut
            }
        }

        if let bestOffset, bestRatio >= minRatio {
            return finalText.index(startIndex, offsetBy: bestOffset)
        }
        return nil
    }

    /// Character-level normalized Levenshtein similarity in [0, 1].
    private static func similarityRatio(_ a: String, _ b: String) -> Double {
        let arrA = Array(a)
        let arrB = Array(b)
        let m = arrA.count
        let n = arrB.count
        if m == 0 && n == 0 { return 1.0 }
        if m == 0 || n == 0 { return 0.0 }

        var prev = Array(0...n)
        var curr = Array(repeating: 0, count: n + 1)
        for i in 1...m {
            curr[0] = i
            for j in 1...n {
                let cost = arrA[i - 1] == arrB[j - 1] ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &curr)
        }
        let dist = prev[n]
        return 1.0 - (Double(dist) / Double(max(m, n)))
    }

    private static func joinCleanedClauses(_ clauses: [String]) -> String {
        let parts = clauses.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard var out = parts.first else { return "" }
        for nxt in parts.dropFirst() {
            let range = NSRange(nxt.startIndex..., in: nxt)
            if listItemRegex.firstMatch(in: nxt, range: range) != nil {
                out = out.trimmingCharacters(in: .whitespaces) + "\n" + nxt
                continue
            }
            if let lastCh = out.last, let firstCh = nxt.first, lastCh.isASCII, firstCh.isASCII, lastCh != "\n" {
                out += " " + nxt
            } else {
                out += nxt
            }
        }
        return out
    }
}
