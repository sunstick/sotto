import Darwin
import Foundation

struct DictationResult: Sendable {
    let historyID: Int
    let rawText: String
    let cleanText: String
    let durationS: Double
    let releaseE2EMS: Double
}

enum RuntimeStatusSource: Sendable {
    case asr
    case llm
}

/// Self-contained in-process native runtime orchestrator that replaces the Python `sottod` daemon.
/// Manages `qwen3_asr_server` (Stage-1 MLX C++), `llama-server` / remote OpenAI API (Stage-2),
/// native SQLite persistence (`~/.sotto/sotto.db`), and idle auto-unload.
final class NativeEngine: @unchecked Sendable {
    private let config: SottoConfig
    private let store: SottoStore
    private let modelStore: HFModelStore
    private let asr: NativeASRSupervisor
    private let llm: NativeLLMService
    private let startedAt = Date()

    private var watchdogTask: Task<Void, Never>?

    init(config: SottoConfig = SottoConfig.load()) {
        self.config = config
        self.store = SottoStore()
        self.modelStore = HFModelStore()
        self.asr = NativeASRSupervisor(config: config, modelStore: modelStore)
        self.llm = NativeLLMService(config: config, modelStore: modelStore)
        startIdleWatchdog()
    }

    deinit {
        watchdogTask?.cancel()
    }

    // MARK: - Status & Telemetry

    func status() async -> DaemonStatusResponse {
        let appPID = getpid()
        let appMem = ProcessMemory.measure(pid: appPID)
        let asrSt = await asr.status()
        let llmSt = await llm.status()
        let counts = await store.countsAsync()

        let totalFP = (appMem.footprint_mb ?? 0)
            + (asrSt.memory.footprint_mb ?? 0)
            + (llmSt.memory.footprint_mb ?? 0)

        return DaemonStatusResponse(
            daemon: DaemonInfo(
                pid: Int(appPID),
                uptime_s: ((Date().timeIntervalSince(startedAt)) * 10).rounded() / 10,
                socket: "native-in-process",
                http_url: nil,
                memory: appMem
            ),
            asr: asrSt,
            llm: llmSt,
            combined_footprint_mb: (totalFP * 10).rounded() / 10,
            dictionary_terms: counts.terms,
            snippets_count: counts.snippets
        )
    }

    func warmup(
        asr warmASR: Bool = true,
        llm warmLLM: Bool = false,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws {
        if warmASR {
            _ = try await asr.ensureStarted(onStatus: onStatus)
        }
        if warmLLM {
            let terms = Prompts.formatGlossaryEntries(await store.listTermsAsync())
            try await llm.ensureStarted(warmTerms: terms, onStatus: onStatus)
        }
    }

    func unload(target: String = "llm") async {
        if target == "llm" || target == "all" {
            await llm.stop()
        }
        if target == "asr" || target == "all" {
            await asr.stop()
        }
    }

    func shutdown() async {
        watchdogTask?.cancel()
        watchdogTask = nil
        await llm.stop()
        await asr.stop()
    }

    /// Best-effort synchronous SIGTERM for `applicationWillTerminate` so no orphan C++ servers remain.
    /// Reads live PIDs updated immediately after `proc.run()` inside each supervisor.
    func shutdownSync() {
        llm.terminateSync()
        asr.terminateSync()
    }

    // MARK: - Idle Watchdog

    private func startIdleWatchdog() {
        watchdogTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled, let self else { return }

                // Atomic idle check + stop inside each actor prevents TOCTOU races with active sessions.
                await self.llm.stopIfIdle(olderThan: self.config.llmIdleUnloadS)
                await self.asr.stopIfIdle(olderThan: self.config.asrIdleUnloadS)
            }
        }
    }

    // MARK: - Store CRUD (Async Native SQLite — Never Blocks @MainActor)

    func recentHistoryAsync(limit: Int = 8) async -> [HistoryItem] {
        await store.recentHistoryAsync(limit: limit)
    }

    func listDictionaryAsync() async -> [DictionaryEntry] {
        await store.listTermsAsync()
    }

    func addDictionaryTerms(_ terms: [String], note: String = "") async -> [DictionaryEntry] {
        let storeRef = store
        let updated = await Task.detached(priority: .userInitiated) {
            for t in terms {
                storeRef.addTerm(t, note: note)
            }
            return storeRef.listTerms()
        }.value
        schedulePrefixRewarm(entries: updated)
        return updated
    }

    func removeDictionaryTerm(_ term: String) async -> [DictionaryEntry] {
        let storeRef = store
        let (removed, updated) = await Task.detached(priority: .userInitiated) {
            let didRemove = storeRef.removeTerm(term)
            return (didRemove, storeRef.listTerms())
        }.value
        if removed {
            schedulePrefixRewarm(entries: updated)
        }
        return updated
    }

    func listSnippetsAsync() async -> [SnippetEntry] {
        await store.listSnippetsAsync()
    }

    func addSnippet(trigger: String, expansion: String) async -> [SnippetEntry] {
        let storeRef = store
        return await Task.detached(priority: .userInitiated) {
            storeRef.addSnippet(trigger: trigger, expansion: expansion)
            return storeRef.listSnippets()
        }.value
    }

    func removeSnippet(trigger: String) async -> [SnippetEntry] {
        let storeRef = store
        return await Task.detached(priority: .userInitiated) {
            _ = storeRef.removeSnippet(trigger: trigger)
            return storeRef.listSnippets()
        }.value
    }

    private func schedulePrefixRewarm(entries: [DictionaryEntry]) {
        let terms = Prompts.formatGlossaryEntries(entries)
        Task.detached(priority: .utility) { [weak self] in
            guard let self, await self.llm.isRunning else { return }
            await self.llm.warmPrefix(terms: terms)
        }
    }

    // MARK: - Dictation Session Factory

    func startDictationSession(
        mode: String,
        style: String,
        useClausePipeline: Bool,
        selectedText: String,
        context: String,
        pcmStream: AsyncStream<Data>,
        onPreview: @escaping @Sendable (_ text: String, _ pipelinedClauses: Int) -> Void,
        onStatus: (@Sendable (RuntimeStatusSource, String) -> Void)? = nil
    ) async throws -> NativeDictationSession {
        try Task.checkCancellation()

        let dictRows = await store.listTermsAsync()
        let asrTerms = dictRows.map(\.term)
        let llmTerms = Prompts.formatGlossaryEntries(dictRows)
        let hotwordPrompt = Prompts.buildASRHotwordPrompt(
            terms: asrTerms,
            modelRepo: config.asrModelRepo
        )
        let normStyle = Prompts.normalizeStyle(style)

        // Pre-warm Stage-2 LLM in parallel during speech if Clean or Command mode.
        // Scoped under `.llm` so ASR completion never wipes an active LLM download message.
        if mode != "raw", !(await llm.isRunning) {
            let llmService = llm
            let warmTerms = llmTerms
            Task.detached(priority: .userInitiated) {
                try? await llmService.ensureStarted(
                    warmTerms: warmTerms,
                    onStatus: { msg in onStatus?(.llm, msg) }
                )
                onStatus?(.llm, "")
            }
        }

        // Hold an active ASR session count across handshake + recording + commit so the
        // idle watchdog can never unload `qwen3_asr_server` mid-dictation.
        await asr.beginSession()
        let ws: URLSessionWebSocketTask
        let sessionID: String
        do {
            (ws, sessionID) = try await asr.openRealtime(
                finalPrompt: hotwordPrompt,
                language: nil,
                onStatus: { msg in onStatus?(.asr, msg) }
            )
            onStatus?(.asr, "")
        } catch {
            onStatus?(.asr, "")
            await asr.endSession()
            throw error
        }

        if Task.isCancelled {
            ws.cancel(with: .normalClosure, reason: nil)
            await asr.endSession()
            throw CancellationError()
        }

        let pipeline: ClausePipeline?
        if mode == "clean" && useClausePipeline {
            let llmService = llm
            let termsCopy = llmTerms
            let styleCopy = normStyle
            let ctxCopy = context
            pipeline = ClausePipeline(
                cleanupFn: { clause in
                    try await llmService.cleanup(
                        rawText: clause,
                        terms: termsCopy,
                        style: styleCopy,
                        context: ctxCopy
                    )
                }
            )
        } else {
            pipeline = nil
        }

        let session = NativeDictationSession(
            config: config,
            store: store,
            asr: asr,
            llm: llm,
            ws: ws,
            asrSessionID: sessionID,
            mode: mode,
            style: normStyle,
            selectedText: selectedText,
            context: context,
            hotwordPrompt: hotwordPrompt,
            llmTerms: llmTerms,
            pipeline: pipeline,
            onPreview: onPreview
        )
        await session.start(pcmStream: pcmStream)
        return session
    }
}

// MARK: - Active Dictation Session

actor NativeDictationSession {
    private let config: SottoConfig
    private let store: SottoStore
    private let asr: NativeASRSupervisor
    private let llm: NativeLLMService
    private let ws: URLSessionWebSocketTask
    private let asrSessionID: String

    private let mode: String
    private let style: String
    private let selectedText: String
    private let context: String
    private let hotwordPrompt: String
    private let llmTerms: [String]
    private let pipeline: ClausePipeline?
    private let onPreview: @Sendable (_ text: String, _ pipelinedClauses: Int) -> Void

    private var pcmBuffer = Data()
    private var wsSkipped = false
    private var isCommitting = false
    private var isClosed = false
    private var sessionEnded = false
    private var latestSegments: [Int: String] = [:]
    private var relayTask: Task<Void, Never>?
    private var pcmPumpTask: Task<Void, Never>?

    init(
        config: SottoConfig,
        store: SottoStore,
        asr: NativeASRSupervisor,
        llm: NativeLLMService,
        ws: URLSessionWebSocketTask,
        asrSessionID: String,
        mode: String,
        style: String,
        selectedText: String,
        context: String,
        hotwordPrompt: String,
        llmTerms: [String],
        pipeline: ClausePipeline?,
        onPreview: @escaping @Sendable (_ text: String, _ pipelinedClauses: Int) -> Void
    ) {
        self.config = config
        self.store = store
        self.asr = asr
        self.llm = llm
        self.ws = ws
        self.asrSessionID = asrSessionID
        self.mode = mode
        self.style = style
        self.selectedText = selectedText
        self.context = context
        self.hotwordPrompt = hotwordPrompt
        self.llmTerms = llmTerms
        self.pipeline = pipeline
        self.onPreview = onPreview
    }

    /// Starts the realtime preview receiver and a single-consumer FIFO PCM pump so chunks
    /// can never be reordered by Swift actor reentrancy.
    func start(pcmStream: AsyncStream<Data>) {
        let wsTask = ws
        relayTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let msg = try await wsTask.receive()
                    guard case .string(let txt) = msg,
                          let data = txt.data(using: .utf8),
                          let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                          let mtype = obj["type"] as? String
                    else { continue }

                    if mtype == "transcription.segment" {
                        let segID = (obj["segment_id"] as? Int) ?? 0
                        let isFinal = (obj["is_final"] as? Bool) ?? false
                        let text = (obj["text"] as? String) ?? ""
                        await self?.handlePreviewSegment(segID: segID, text: text, isFinal: isFinal)
                    } else if mtype == "transcription.completed" {
                        break
                    }
                } catch {
                    break
                }
            }
        }

        pcmPumpTask = Task { [weak self] in
            for await chunk in pcmStream {
                guard let self else { break }
                await self.consumePCMChunk(chunk)
            }
        }
    }

    private func consumePCMChunk(_ chunk: Data) async {
        guard !isClosed, !chunk.isEmpty else { return }
        pcmBuffer.append(chunk)
        await asr.touchActivity()

        // If the user has already released the hotkey (commit started) or the preview WS failed,
        // skip realtime preview WS sends and rely on the complete WAV transcription in `commit()`.
        if isCommitting || wsSkipped {
            wsSkipped = true
            return
        }
        do {
            try await NativeASRSupervisor.sendPCM16Chunk(ws: ws, pcmBytes: chunk)
        } catch {
            wsSkipped = true
        }
    }

    private func handlePreviewSegment(segID: Int, text: String, isFinal: Bool) async {
        guard !isClosed, !isCommitting else { return }
        latestSegments[segID] = text
        let fullPreview = latestSegments.keys.sorted()
            .compactMap { latestSegments[$0] }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var locked = 0
        if let pipeline, !fullPreview.isEmpty {
            _ = await pipeline.onPreview(fullPreview, segmentIsFinal: isFinal)
            locked = await pipeline.lockedCount
        }
        onPreview(fullPreview, locked)
    }

    private func endASRSessionOnce() async {
        guard !sessionEnded else { return }
        sessionEnded = true
        await asr.endSession()
    }

    /// Drains the finished `pcmStream`, transcribes the complete WAV audio, runs Stage-2 cleanup,
    /// and unconditionally tears down WebSocket, pipeline, and ASR active-session tracking on exit.
    func commit() async throws -> DictationResult {
        isCommitting = true

        // Drain all remaining buffered PCM chunks (including trailing tail) in exact FIFO order.
        let pump = pcmPumpTask
        pcmPumpTask = nil
        await pump?.value

        isClosed = true
        relayTask?.cancel()
        relayTask = nil

        let tRelease = CFAbsoluteTimeGetCurrent()
        let bytesPerSec = Double(max(1, config.sampleRate * config.channels * 2))
        let durationS = ((Double(pcmBuffer.count) / bytesPerSec) * 100).rounded() / 100

        var wsClosed = false
        var pipelineCleanedUp = false

        do {
            if pcmBuffer.count < 1600 {
                await pipeline?.cancel()
                pipelineCleanedUp = true
                ws.cancel(with: .normalClosure, reason: nil)
                wsClosed = true
                await endASRSessionOnce()
                return DictationResult(historyID: 0, rawText: "", cleanText: "", durationS: durationS, releaseE2EMS: 0)
            }

            let shortFullDecode = wsSkipped
                || (config.asrShortUtteranceFullDecodeS > 0 && durationS <= config.asrShortUtteranceFullDecodeS)
            let wavBytes = NativeASRSupervisor.pcm16ToWAV(
                pcmBuffer,
                sampleRate: config.sampleRate,
                channels: config.channels
            )

            let (rawText, asrReleaseMS) = try await asr.transcribeWAV(
                wavBytes: wavBytes,
                prompt: hotwordPrompt,
                language: nil,
                realtimeSession: shortFullDecode ? nil : asrSessionID,
                guessAutoLanguage: true
            )
            ws.cancel(with: .normalClosure, reason: nil)
            wsClosed = true

            var cleanText = ""
            var llmInfo: [String: Any] = [
                "llm_ms": 0.0,
                "llm_ttft_ms": 0.0,
                "prefix_cache_hit": false,
            ]
            let snippets = await store.listSnippetsAsync()

            if Prompts.isNoiseOrHotwordEcho(rawText) {
                await pipeline?.cancel()
                pipelineCleanedUp = true
            } else if mode == "raw" {
                await pipeline?.cancel()
                pipelineCleanedUp = true
                cleanText = Prompts.applySnippets(Prompts.deterministicCleanup(rawText), snippets: snippets)
            } else if mode == "command" {
                await pipeline?.cancel()
                pipelineCleanedUp = true
                let res = try await llm.commandRewrite(
                    selectedText: selectedText,
                    instruction: rawText,
                    terms: llmTerms
                )
                cleanText = res.cleanText
                llmInfo = [
                    "llm_ms": res.totalMS,
                    "llm_ttft_ms": res.ttftMS,
                    "llm_tps": res.tps,
                    "cached_prefix_tokens": res.cachedPrefixTokens,
                    "prefix_cache_hit": res.prefixCacheHit,
                ]
            } else if let pipeline {
                let (cleaned, pInfo) = try await pipeline.finalize(rawText)
                pipelineCleanedUp = true
                cleanText = Prompts.applySnippets(cleaned, snippets: snippets)
                llmInfo = pInfo
            } else {
                let res = try await llm.cleanup(
                    rawText: rawText,
                    terms: llmTerms,
                    style: style,
                    context: context
                )
                cleanText = Prompts.applySnippets(res.cleanText, snippets: snippets)
                llmInfo = [
                    "llm_ms": res.totalMS,
                    "llm_ttft_ms": res.ttftMS,
                    "llm_tps": res.tps,
                    "cached_prefix_tokens": res.cachedPrefixTokens,
                    "prefix_cache_hit": res.prefixCacheHit,
                ]
            }

            let releaseE2EMS = ((CFAbsoluteTimeGetCurrent() - tRelease) * 1000.0 * 10).rounded() / 10
            var timings: [String: Any] = [
                "asr_release_ms": asrReleaseMS,
                "asr_full_decode": shortFullDecode,
                "release_e2e_ms": releaseE2EMS,
            ]
            for (k, v) in llmInfo {
                timings[k] = v
            }

            let modeLabel = (mode == "clean" && style != "default") ? "\(mode):\(style)" : mode
            let llmModelLabel: String? = (mode == "raw") ? nil : config.effectiveLLMDisplayModel
            let histID = store.recordHistory(
                source: mode == "command" ? "stream:cmd" : "stream",
                mode: modeLabel,
                durationS: durationS,
                rawText: rawText,
                cleanText: cleanText,
                timings: timings,
                asrModel: config.asrModelRepo,
                llmModel: llmModelLabel
            )

            await endASRSessionOnce()

            return DictationResult(
                historyID: histID,
                rawText: rawText,
                cleanText: cleanText,
                durationS: durationS,
                releaseE2EMS: releaseE2EMS
            )
        } catch {
            if !wsClosed {
                ws.cancel(with: .goingAway, reason: nil)
            }
            if !pipelineCleanedUp {
                await pipeline?.cancel()
            }
            await endASRSessionOnce()
            throw error
        }
    }

    func cancel() async {
        isClosed = true
        isCommitting = true
        pcmPumpTask?.cancel()
        pcmPumpTask = nil
        relayTask?.cancel()
        relayTask = nil
        await pipeline?.cancel()
        ws.cancel(with: .normalClosure, reason: nil)
        await endASRSessionOnce()
    }
}
