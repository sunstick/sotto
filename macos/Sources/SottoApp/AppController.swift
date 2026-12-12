import AppKit
import Combine
import Foundation
import os
import SwiftUI

/// Central @MainActor coordinator tying global hotkeys, audio capture, native ASR/LLM runtime,
/// floating HUD, and pasteboard-safe text injection together.
@MainActor
final class AppController: ObservableObject {
    // User settings
    @Published var mode: DictationMode = .clean {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "sotto.mode") }
    }
    @Published var styleChoice: StyleOption = .auto {
        didSet { UserDefaults.standard.set(styleChoice.rawValue, forKey: "sotto.style") }
    }
    @Published var hotkeyChoice: HotkeyChoice = .optionSpace {
        didSet {
            UserDefaults.standard.set(hotkeyChoice.rawValue, forKey: "sotto.hotkey")
            hotkeyManager.hotkey = hotkeyChoice
            hotkeyActive = hotkeyManager.start()
        }
    }
    @Published var clausePipelineEnabled: Bool = true {
        didSet { UserDefaults.standard.set(clausePipelineEnabled, forKey: "sotto.pipeline") }
    }
    @Published var soundCueEnabled: Bool = true {
        didSet { UserDefaults.standard.set(soundCueEnabled, forKey: "sotto.soundCue") }
    }
    @Published var preferClipboardMode: Bool = false {
        didSet { UserDefaults.standard.set(preferClipboardMode, forKey: "sotto.preferClipboardMode") }
    }

    // Live UI & status state
    @Published var hudPhase: HUDPhase = .hidden
    @Published var livePreview: String = ""
    @Published var audioLevel: Float = 0.0
    @Published var pipelinedClauses: Int = 0
    @Published var isStartingDaemon: Bool = false
    @Published var warmupStatusText: String?
    @Published var daemonStatus: DaemonStatusResponse?
    @Published var recentHistory: [HistoryItem] = []
    @Published var dictionaryTerms: [DictionaryEntry] = []
    @Published var snippetsList: [SnippetEntry] = []
    @Published var hasMicPermission: Bool = false
    @Published var hasAccessibilityPermission: Bool = false
    @Published var hotkeyActive: Bool = false
    @Published var lastError: String?

    let updater = UpdateManager()
    var onRequestClosePopover: (() -> Void)?

    private let engine = NativeEngine()
    private let audio = AudioCapture()
    private let hotkeyManager = HotkeyManager()
    private lazy var hud = FloatingHUDWindowController(controller: self)
    private lazy var dictionaryWindow = DictionaryWindowController(controller: self)

    // Synchronous FIFO sink written directly from AudioCapture's serial pcmQueue (no MainActor hop,
    // no actor reentrancy reordering).
    private let pcmSinkLock = OSAllocatedUnfairLock<AsyncStream<Data>.Continuation?>(initialState: nil)

    private var activeSession: NativeDictationSession?
    private var sessionStartTask: Task<NativeDictationSession, Error>?
    private var activeCommitTask: Task<DictationResult, Error>?
    private var activeMode: String = "clean"
    private var activeStyle: String = "default"
    private var activeSelectedText: String = ""
    private var activeContext: String = ""
    private var isRecording = false
    private var isFinalizing = false
    private var dictationSessionID: UInt64 = 0
    private var hideToastTask: Task<Void, Never>?
    private var pollTimer: Timer?

    // Scoped status slots so ASR and background LLM warmup never wipe each other's messages.
    private var manualWarmupStatusText: String?
    private var asrStatusText: String?
    private var llmStatusText: String?

    var isDictating: Bool { isRecording || isFinalizing }

    var menuBarIcon: String {
        switch hudPhase {
        case .recording: return "waveform.circle.fill"
        case .finalizing: return "ellipsis.circle.fill"
        default: return "waveform"
        }
    }

    init() {
        refreshPermissions()
        loadSavedSettings()
        wireCallbacks()
        hotkeyManager.hotkey = hotkeyChoice
        hotkeyActive = hotkeyManager.start()
        startPolling()
        updater.startPeriodicChecks()
        Task {
            await refreshStatus()
            await refreshVocabulary()
        }
    }

    func shutdownForTermination() {
        finishPCMSink(trailingChunk: nil)
        audio.stop()
        engine.shutdownSync()
    }

    private func loadSavedSettings() {
        if let m = UserDefaults.standard.string(forKey: "sotto.mode"), let val = DictationMode(rawValue: m) {
            mode = val
        }
        if let s = UserDefaults.standard.string(forKey: "sotto.style"), let val = StyleOption(rawValue: s) {
            styleChoice = val
        }
        if UserDefaults.standard.object(forKey: "sotto.preferClipboardMode") != nil {
            preferClipboardMode = UserDefaults.standard.bool(forKey: "sotto.preferClipboardMode")
        }
        if let h = UserDefaults.standard.string(forKey: "sotto.hotkey"), let val = HotkeyChoice(rawValue: h) {
            hotkeyChoice = val
        } else {
            // Default to Right Option (best experience with Accessibility); if user explicitly chose
            // Clipboard Mode, use zero-permission Option+Space.
            hotkeyChoice = preferClipboardMode ? .optionSpace : .rightOption
        }
        if UserDefaults.standard.object(forKey: "sotto.pipeline") != nil {
            clausePipelineEnabled = UserDefaults.standard.bool(forKey: "sotto.pipeline")
        }
        if UserDefaults.standard.object(forKey: "sotto.soundCue") != nil {
            soundCueEnabled = UserDefaults.standard.bool(forKey: "sotto.soundCue")
        }
    }

    private func wireCallbacks() {
        hotkeyManager.onPressStart = { [weak self] isCommand in
            Task { @MainActor in
                await self?.beginDictation(isCommand: isCommand)
            }
        }
        hotkeyManager.onReleaseCommit = { [weak self] in
            Task { @MainActor in
                await self?.commitDictation()
            }
        }
        hotkeyManager.onCancel = { [weak self] in
            Task { @MainActor in
                await self?.cancelDictation()
            }
        }

        audio.onAudioLevel = { [weak self] lvl in
            Task { @MainActor in
                self?.audioLevel = lvl
            }
        }
        // Yield directly from AudioCapture's serial pcmQueue into the FIFO AsyncStream so chunks
        // arrive in exact chronological order with zero MainActor scheduling overhead.
        audio.onPCMChunk = { [weak self] pcm in
            guard let self, !pcm.isEmpty else { return }
            self.pcmSinkLock.withLock { cont in
                _ = cont?.yield(pcm)
            }
        }
    }

    private func finishPCMSink(trailingChunk: Data?) {
        let cont = pcmSinkLock.withLock { state -> AsyncStream<Data>.Continuation? in
            let current = state
            state = nil
            return current
        }
        if let trailingChunk, !trailingChunk.isEmpty {
            _ = cont?.yield(trailingChunk)
        }
        cont?.finish()
    }

    private func updateWarmupStatusText() {
        let next = manualWarmupStatusText ?? asrStatusText ?? llmStatusText
        if warmupStatusText != next {
            warmupStatusText = next
            if hudPhase != .hidden {
                hud.reposition()
            }
        }
    }

    private func clearDictationStatusText() {
        asrStatusText = nil
        llmStatusText = nil
        updateWarmupStatusText()
    }

    private func startPolling() {
        pollTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshPermissions()
                await self?.refreshStatus()
            }
        }
    }

    func refreshPermissions() {
        hasMicPermission = ContextAndPaste.microphoneAuthorized()
        let axNow = ContextAndPaste.accessibilityAuthorized(prompt: false)
        hasAccessibilityPermission = axNow
        if (!hotkeyChoice.requiresAccessibility || axNow) && !hotkeyManager.isRunning {
            hotkeyActive = hotkeyManager.start()
        }
    }

    func requestMicrophonePermission() {
        ContextAndPaste.requestMicrophonePermission { [weak self] granted in
            self?.hasMicPermission = granted
            if !granted {
                ContextAndPaste.openPrivacySettings(pane: "Privacy_Microphone")
            }
        }
    }

    func requestAccessibilityPermission() {
        preferClipboardMode = false
        let granted = ContextAndPaste.accessibilityAuthorized(prompt: true)
        hasAccessibilityPermission = granted
        if granted {
            hotkeyActive = hotkeyManager.start()
        } else {
            ContextAndPaste.openPrivacySettings(pane: "Privacy_Accessibility")
        }
    }

    func switchToClipboardMode() {
        preferClipboardMode = true
        if hotkeyChoice.requiresAccessibility {
            hotkeyChoice = .optionSpace
        }
    }

    // MARK: - Native Runtime Control

    func refreshStatus() async {
        async let st = engine.status()
        async let hist = engine.recentHistoryAsync(limit: 8)
        daemonStatus = await st
        recentHistory = await hist
    }

    func startAndWarmDaemon() async {
        guard !isStartingDaemon, !isDictating else { return }
        isStartingDaemon = true
        manualWarmupStatusText = "Starting native runtime…"
        updateWarmupStatusText()
        lastError = nil
        defer {
            isStartingDaemon = false
            manualWarmupStatusText = nil
            updateWarmupStatusText()
        }

        do {
            let warmLLM = (mode == .clean)
            try await engine.warmup(asr: true, llm: warmLLM) { [weak self] msg in
                Task { @MainActor in
                    guard let self else { return }
                    self.manualWarmupStatusText = msg.isEmpty ? nil : msg
                    self.updateWarmupStatusText()
                }
            }
            await refreshStatus()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func unloadLLM() async {
        guard !isDictating else { return }
        await engine.unload(target: "llm")
        await refreshStatus()
    }

    func stopDaemon() async {
        guard !isDictating else { return }
        await engine.unload(target: "all")
        await refreshStatus()
    }

    // MARK: - Updates

    func checkForUpdates() async {
        await updater.checkForUpdates(userInitiated: true)
    }

    func installAvailableUpdate(_ release: AppReleaseInfo) async {
        await updater.upgrade(to: release) { [weak self] in
            await self?.engine.shutdown()
        }
    }

    // MARK: - Dictation Lifecycle

    func toggleManualDictation() async {
        if isRecording {
            await commitDictation()
        } else if !isFinalizing {
            await beginDictation(isCommand: false)
        }
    }

    func beginDictation(isCommand: Bool) async {
        guard !isRecording, !isFinalizing else { return }
        hideToastTask?.cancel()
        lastError = nil

        if !ContextAndPaste.microphoneAuthorized() {
            hotkeyManager.resetSessionState()
            ContextAndPaste.requestMicrophonePermission { [weak self] granted in
                self?.hasMicPermission = granted
                if !granted {
                    self?.showErrorToast("Grant Microphone permission in System Settings")
                }
            }
            return
        }

        let bundleID = ContextAndPaste.frontmostBundleID()
        let resolvedStyle = ContextAndPaste.resolveStyle(choice: styleChoice, bundleID: bundleID)
        let appContext = ContextAndPaste.frontmostContextSummary()
        var effectiveMode = isCommand ? "command" : mode.rawValue
        var selected = ""
        if isCommand {
            selected = ContextAndPaste.readSelectedText()
            if selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // Fall back gracefully to regular dictation if nothing is selected
                effectiveMode = mode.rawValue
            }
        }

        activeMode = effectiveMode
        activeStyle = resolvedStyle
        activeSelectedText = selected
        activeContext = appContext
        livePreview = ""
        pipelinedClauses = 0
        audioLevel = 0
        activeSession = nil
        sessionStartTask = nil
        clearDictationStatusText()

        dictationSessionID &+= 1
        let sessionID = dictationSessionID

        // Install a fresh FIFO AsyncStream sink before opening the mic so the very first PCM
        // chunk is captured in strict chronological order even while ASR cold-starts.
        let (pcmStream, pcmContinuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(6000))
        let previousCont = pcmSinkLock.withLock { state -> AsyncStream<Data>.Continuation? in
            let old = state
            state = pcmContinuation
            return old
        }
        previousCont?.finish()

        isRecording = true
        hudPhase = .recording(isCommand: effectiveMode == "command", style: resolvedStyle)
        hud.show()

        do {
            try await audio.startAsync()
        } catch is CancellationError {
            finishPCMSink(trailingChunk: nil)
            if self.dictationSessionID == sessionID && self.isRecording {
                isRecording = false
                hotkeyManager.resetSessionState()
                hudPhase = .hidden
                hud.hide()
            }
            return
        } catch {
            finishPCMSink(trailingChunk: nil)
            if self.dictationSessionID == sessionID && self.isRecording {
                isRecording = false
                hotkeyManager.resetSessionState()
                showErrorToast(error.localizedDescription)
            }
            return
        }

        // If user already released or cancelled while mic was opening, bail cleanly.
        guard self.dictationSessionID == sessionID, self.isRecording else {
            audio.stop()
            finishPCMSink(trailingChunk: nil)
            return
        }

        let engineRef = engine
        let usePipeline = clausePipelineEnabled && effectiveMode == "clean"
        let onPreview: @Sendable (String, Int) -> Void = { [weak self] text, lockedCount in
            Task { @MainActor in
                guard let self, self.dictationSessionID == sessionID else { return }
                self.livePreview = text
                self.pipelinedClauses = lockedCount
                self.hud.reposition()
            }
        }
        let onStatus: @Sendable (RuntimeStatusSource, String) -> Void = { [weak self] source, msg in
            Task { @MainActor in
                guard let self, self.dictationSessionID == sessionID else { return }
                let cleaned: String? = msg.isEmpty ? nil : msg
                switch source {
                case .asr: self.asrStatusText = cleaned
                case .llm: self.llmStatusText = cleaned
                }
                self.updateWarmupStatusText()
            }
        }
        let startTask = Task<NativeDictationSession, Error> {
            try await engineRef.startDictationSession(
                mode: effectiveMode,
                style: resolvedStyle,
                useClausePipeline: usePipeline,
                selectedText: selected,
                context: appContext,
                pcmStream: pcmStream,
                onPreview: onPreview,
                onStatus: onStatus
            )
        }
        sessionStartTask = startTask

        do {
            let sess = try await startTask.value
            // If user cancelled while ASR was warming/connecting, tear down immediately.
            guard self.dictationSessionID == sessionID else {
                await sess.cancel()
                return
            }
            // Only attach if still recording; if commitDictation() already started, it owns `sess`.
            if self.isRecording {
                self.activeSession = sess
                self.sessionStartTask = nil
            }
        } catch is CancellationError {
            if self.dictationSessionID == sessionID && self.isRecording {
                self.sessionStartTask = nil
                self.finishPCMSink(trailingChunk: nil)
                self.audio.stop()
                self.isRecording = false
                self.clearDictationStatusText()
                self.hotkeyManager.resetSessionState()
                self.hudPhase = .hidden
                self.hud.hide()
            }
        } catch {
            if self.dictationSessionID == sessionID && self.isRecording {
                self.sessionStartTask = nil
                self.finishPCMSink(trailingChunk: nil)
                self.audio.stop()
                self.isRecording = false
                self.clearDictationStatusText()
                self.hotkeyManager.resetSessionState()
                self.showErrorToast(error.localizedDescription)
            }
        }
    }

    func commitDictation() async {
        guard isRecording else { return }
        let sessionID = dictationSessionID
        isRecording = false
        isFinalizing = true
        hotkeyManager.resetSessionState()
        hudPhase = .finalizing(isCommand: activeMode == "command")
        hud.reposition()

        // Stop mic and drain final tail; AudioCapture guarantees all earlier onPCMChunk callbacks
        // have already returned before `stopAndDrainTailAsync()` completes.
        let finalTail = await audio.stopAndDrainTailAsync()
        finishPCMSink(trailingChunk: finalTail)

        guard dictationSessionID == sessionID else {
            isFinalizing = false
            return
        }

        // Obtain the session, awaiting cold startup / model download if still in progress
        // (never silently dropping audio after a hard 15s cutoff; user can press Esc anytime).
        let sess: NativeDictationSession
        if let ready = activeSession {
            activeSession = nil
            sess = ready
        } else if let pendingTask = sessionStartTask {
            do {
                let started = try await pendingTask.value
                sessionStartTask = nil
                guard dictationSessionID == sessionID else {
                    await started.cancel()
                    isFinalizing = false
                    return
                }
                activeSession = nil
                sess = started
            } catch is CancellationError {
                sessionStartTask = nil
                if dictationSessionID == sessionID {
                    clearDictationStatusText()
                    isFinalizing = false
                    hudPhase = .hidden
                    hud.hide()
                }
                return
            } catch {
                sessionStartTask = nil
                if dictationSessionID == sessionID {
                    clearDictationStatusText()
                    isFinalizing = false
                    showErrorToast("Dictation failed: \(error.localizedDescription)")
                    await refreshStatus()
                }
                return
            }
        } else {
            // Hotkey released before AudioCapture finished starting (<50ms tap).
            clearDictationStatusText()
            isFinalizing = false
            hudPhase = .hidden
            hud.hide()
            return
        }

        activeSession = sess
        let commitTask = Task<DictationResult, Error> {
            try await sess.commit()
        }
        activeCommitTask = commitTask

        do {
            let result = try await commitTask.value
            activeCommitTask = nil
            activeSession = nil
            isFinalizing = false
            guard dictationSessionID == sessionID else { return }
            clearDictationStatusText()

            let cleanText = result.cleanText.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleanText.isEmpty {
                hudPhase = .hidden
                hud.hide()
            } else {
                let pasted = ContextAndPaste.pasteText(cleanText)
                let secStr = String(format: "%.2fs", result.releaseE2EMS / 1000.0)
                let badge = pasted ? "Pasted · \(secStr)" : "Copied · \(secStr) (⌘V)"
                if soundCueEnabled {
                    playReadyCue()
                }
                showDoneToast(badge)
            }
            await refreshStatus()
        } catch is CancellationError {
            activeCommitTask = nil
            activeSession = nil
            isFinalizing = false
            if dictationSessionID == sessionID {
                clearDictationStatusText()
                hudPhase = .hidden
                hud.hide()
            }
        } catch {
            activeCommitTask = nil
            activeSession = nil
            isFinalizing = false
            guard dictationSessionID == sessionID else { return }
            clearDictationStatusText()
            showErrorToast("Dictation failed: \(error.localizedDescription)")
            await refreshStatus()
        }
    }

    func cancelDictation() async {
        guard isRecording || isFinalizing || activeSession != nil || sessionStartTask != nil || activeCommitTask != nil else {
            return
        }
        dictationSessionID &+= 1
        isRecording = false
        isFinalizing = false
        hotkeyManager.resetSessionState()
        audio.stop()
        finishPCMSink(trailingChunk: nil)
        sessionStartTask?.cancel()
        sessionStartTask = nil
        activeCommitTask?.cancel()
        activeCommitTask = nil
        clearDictationStatusText()
        if let sess = activeSession {
            activeSession = nil
            await sess.cancel()
        }
        hudPhase = .hidden
        hud.hide()
    }

    private func showDoneToast(_ summary: String) {
        hudPhase = .done(summary: summary)
        hud.show()
        hideToastTask?.cancel()
        hideToastTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 950_000_000)
            guard !Task.isCancelled else { return }
            self.hudPhase = .hidden
            self.hud.hide()
        }
    }

    private func showErrorToast(_ message: String) {
        lastError = message
        hudPhase = .error(message: message)
        hud.show()
        hideToastTask?.cancel()
        hideToastTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            guard !Task.isCancelled else { return }
            self.hudPhase = .hidden
            self.hud.hide()
        }
    }

    private func playReadyCue() {
        if let sound = NSSound(named: NSSound.Name("Tink")) {
            sound.volume = 0.35
            sound.play()
        }
    }

    func copyHistoryItem(_ item: HistoryItem) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(item.clean_text, forType: .string)
        showDoneToast("Copied from history")
    }

    // MARK: - Dictionary & Snippets

    func openDictionaryWindow() {
        onRequestClosePopover?()
        dictionaryWindow.show()
    }

    func refreshVocabulary() async {
        async let terms = engine.listDictionaryAsync()
        async let snippets = engine.listSnippetsAsync()
        dictionaryTerms = await terms
        snippetsList = await snippets
    }

    func addDictionaryTerms(_ terms: [String], note: String = "") async {
        dictionaryTerms = await engine.addDictionaryTerms(terms, note: note)
        await refreshStatus()
    }

    func deleteDictionaryTerm(_ term: String) async {
        dictionaryTerms = await engine.removeDictionaryTerm(term)
        await refreshStatus()
    }

    func addSnippet(trigger: String, expansion: String) async {
        snippetsList = await engine.addSnippet(trigger: trigger, expansion: expansion)
        await refreshStatus()
    }

    func deleteSnippet(trigger: String) async {
        snippetsList = await engine.removeSnippet(trigger: trigger)
        await refreshStatus()
    }
}
