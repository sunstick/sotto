import AppKit
import Combine
import Foundation
import SwiftUI

/// Central @MainActor coordinator tying global hotkeys, audio capture, sottod WS streaming,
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
    @Published var isDaemonOnline: Bool = false
    @Published var isStartingDaemon: Bool = false
    @Published var daemonStatus: DaemonStatusResponse?
    @Published var recentHistory: [HistoryItem] = []
    @Published var dictionaryTerms: [DictionaryEntry] = []
    @Published var snippetsList: [SnippetEntry] = []
    @Published var hasMicPermission: Bool = false
    @Published var hasAccessibilityPermission: Bool = false
    @Published var hotkeyActive: Bool = false
    @Published var lastError: String?

    let updater = UpdateManager()

    private let client = SottoClient()
    private let audio = AudioCapture()
    private let hotkeyManager = HotkeyManager()
    private lazy var hud = FloatingHUDWindowController(controller: self)
    private lazy var dictionaryWindow = DictionaryWindowController(controller: self)

    private var activeWS: URLSessionWebSocketTask?
    private var wsReady: Bool = false
    private var bufferedPCM: [Data] = []
    private var activeMode: String = "clean"
    private var activeStyle: String = "default"
    private var activeSelectedText: String = ""
    private var activeContext: String = ""
    private var isRecording = false
    private var isAcceptingPCM = false
    private var dictationSessionID: UInt64 = 0
    private var hideToastTask: Task<Void, Never>?
    private var pollTimer: Timer?

    var menuBarIcon: String {
        switch hudPhase {
        case .recording: return "waveform.circle.fill"
        case .finalizing: return "ellipsis.circle.fill"
        default: return isDaemonOnline ? "waveform" : "waveform.slash"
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
        Task { await refreshStatus() }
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
        audio.onPCMChunk = { [weak self] pcm in
            Task { @MainActor in
                guard let self, self.isAcceptingPCM else { return }
                if self.wsReady, let ws = self.activeWS {
                    try? await ws.send(.data(pcm))
                } else {
                    // Buffer early audio captured during the ~5-20ms WS handshake so no first syllable is lost
                    if self.bufferedPCM.count < 100 {
                        self.bufferedPCM.append(pcm)
                    }
                }
            }
        }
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

    // MARK: - Daemon Control

    func refreshStatus() async {
        let healthy = await client.isHealthy()
        isDaemonOnline = healthy
        if healthy {
            if let st = try? await client.fetchStatus() {
                daemonStatus = st
            }
            if let hist = try? await client.fetchHistory(limit: 8) {
                recentHistory = hist
            }
        } else {
            daemonStatus = nil
        }
    }

    func startAndWarmDaemon() async {
        guard !isStartingDaemon else { return }
        isStartingDaemon = true
        lastError = nil
        defer { isStartingDaemon = false }

        do {
            if !(await client.isHealthy()) {
                try SottoClient.launchDaemonProcess()
                for _ in 0..<40 {
                    if await client.isHealthy() { break }
                    try await Task.sleep(nanoseconds: 200_000_000)
                }
            }
            guard await client.isHealthy() else {
                lastError = "sottod did not respond on 127.0.0.1:18765"
                return
            }
            try await client.warmup(asr: true, llm: true)
            await refreshStatus()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func unloadLLM() async {
        try? await client.unload(target: "llm")
        await refreshStatus()
    }

    func stopDaemon() async {
        try? await client.shutdown()
        try? await Task.sleep(nanoseconds: 300_000_000)
        await refreshStatus()
    }

    // MARK: - Updates

    func checkForUpdates() async {
        await updater.checkForUpdates(userInitiated: true)
    }

    func installAvailableUpdate(_ release: AppReleaseInfo) async {
        await updater.upgrade(to: release) { [weak self] in
            await self?.stopDaemon()
        }
    }

    // MARK: - Dictation Lifecycle

    func toggleManualDictation() async {
        if isRecording {
            await commitDictation()
        } else {
            await beginDictation(isCommand: false)
        }
    }

    func beginDictation(isCommand: Bool) async {
        guard !isRecording else { return }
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
        wsReady = false
        bufferedPCM.removeAll(keepingCapacity: true)

        // Show HUD and start mic capture asynchronously off the main thread while WS connects
        dictationSessionID &+= 1
        let sessionID = dictationSessionID
        isRecording = true
        isAcceptingPCM = true
        hudPhase = .recording(isCommand: effectiveMode == "command", style: resolvedStyle)
        hud.show()

        do {
            try await audio.startAsync()
        } catch is CancellationError {
            if self.dictationSessionID == sessionID {
                isRecording = false
                isAcceptingPCM = false
                hotkeyManager.resetSessionState()
                hudPhase = .hidden
                hud.hide()
            }
            return
        } catch {
            if self.dictationSessionID == sessionID {
                isRecording = false
                isAcceptingPCM = false
                hotkeyManager.resetSessionState()
                showErrorToast(error.localizedDescription)
            }
            return
        }

        // If user already released or cancelled while audio was starting, bail cleanly.
        guard self.dictationSessionID == sessionID, self.isRecording else {
            audio.stop()
            return
        }

        let ws = client.openDictationStream(
            mode: effectiveMode,
            style: resolvedStyle,
            pipeline: clausePipelineEnabled && effectiveMode == "clean",
            context: appContext
        )
        activeWS = ws

        do {
            // Wait for `{"type":"ready"}` from sottod while audio is already capturing into bufferedPCM
            let firstMsg = try await ws.receive()
            guard self.activeWS === ws else { return }
            guard case .string(let text) = firstMsg,
                  let data = text.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (obj["type"] as? String) == "ready"
            else {
                audio.stop()
                ws.cancel(with: .goingAway, reason: nil)
                activeWS = nil
                isRecording = false
                isAcceptingPCM = false
                hotkeyManager.resetSessionState()
                showErrorToast("ASR stream failed to initialize")
                return
            }

            if !selected.isEmpty {
                let startPayload: [String: Any] = [
                    "type": "start",
                    "mode": effectiveMode,
                    "style": resolvedStyle,
                    "selected_text": selected,
                ]
                let jsonData = try JSONSerialization.data(withJSONObject: startPayload)
                if let str = String(data: jsonData, encoding: .utf8) {
                    try await ws.send(.string(str))
                }
            }

            // Flush any early PCM chunks captured during handshake
            let early = bufferedPCM
            bufferedPCM.removeAll(keepingCapacity: true)
            for chunk in early {
                try await ws.send(.data(chunk))
            }
            wsReady = true
            startReceiveLoop(ws: ws)
        } catch {
            audio.stop()
            ws.cancel(with: .goingAway, reason: nil)
            activeWS = nil
            wsReady = false
            isRecording = false
            isAcceptingPCM = false
            hotkeyManager.resetSessionState()
            showErrorToast("sottod offline — click Start in menu bar")
        }
    }

    func commitDictation() async {
        guard isRecording else { return }
        isRecording = false
        hotkeyManager.resetSessionState()
        hudPhase = .finalizing(isCommand: activeMode == "command")
        hud.reposition()

        let finalTail = await audio.stopAndDrainTailAsync()
        // Allow any in-flight @MainActor onPCMChunk tasks queued just before stop to land first
        await Task.yield()
        isAcceptingPCM = false

        // Wait briefly if WS handshake is still finishing on an ultra-short utterance
        var waited = 0
        while !wsReady && activeWS != nil && waited < 20 {
            try? await Task.sleep(nanoseconds: 50_000_000)
            waited += 1
        }
        guard let ws = activeWS, wsReady else {
            activeWS?.cancel(with: .goingAway, reason: nil)
            activeWS = nil
            bufferedPCM.removeAll(keepingCapacity: true)
            hudPhase = .hidden
            hud.hide()
            return
        }

        // Flush any final tail PCM captured right before stop
        var tail = bufferedPCM
        bufferedPCM.removeAll(keepingCapacity: true)
        if !finalTail.isEmpty {
            tail.append(finalTail)
        }
        for chunk in tail {
            try? await ws.send(.data(chunk))
        }

        let payload: [String: Any] = [
            "type": "commit",
            "mode": activeMode,
            "style": activeStyle,
            "selected_text": activeSelectedText,
            "context": activeContext,
            "final_reuse": true,
        ]
        do {
            let data = try JSONSerialization.data(withJSONObject: payload)
            if let str = String(data: data, encoding: .utf8) {
                try await ws.send(.string(str))
            }
        } catch {
            ws.cancel(with: .goingAway, reason: nil)
            activeWS = nil
            wsReady = false
            showErrorToast("Commit failed: \(error.localizedDescription)")
        }
    }

    func cancelDictation() async {
        guard isRecording || activeWS != nil else { return }
        dictationSessionID &+= 1
        isRecording = false
        isAcceptingPCM = false
        hotkeyManager.resetSessionState()
        audio.stop()
        bufferedPCM.removeAll(keepingCapacity: true)
        if let ws = activeWS {
            if wsReady {
                try? await ws.send(.string(#"{"type":"cancel"}"#))
            }
            ws.cancel(with: .normalClosure, reason: nil)
        }
        activeWS = nil
        wsReady = false
        hudPhase = .hidden
        hud.hide()
    }

    private func startReceiveLoop(ws: URLSessionWebSocketTask) {
        Task { @MainActor [weak self] in
            while let self, self.activeWS === ws {
                do {
                    let msg = try await ws.receive()
                    guard case .string(let txt) = msg,
                          let data = txt.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let type = obj["type"] as? String
                    else { continue }

                    switch type {
                    case "preview":
                        self.livePreview = obj["text"] as? String ?? ""
                        self.pipelinedClauses = obj["pipelined_clauses"] as? Int ?? self.pipelinedClauses
                        self.hud.reposition()

                    case "result":
                        let cleanText = (obj["clean_text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        let timings = obj["timings_ms"] as? [String: Any]
                        let e2eMs = (timings?["release_e2e_ms"] as? Double) ?? 0
                        ws.cancel(with: .normalClosure, reason: nil)
                        self.activeWS = nil

                        if cleanText.isEmpty {
                            self.hudPhase = .hidden
                            self.hud.hide()
                        } else {
                            let pasted = ContextAndPaste.pasteText(cleanText)
                            let secStr = String(format: "%.2fs", e2eMs / 1000.0)
                            let badge = pasted ? "Pasted · \(secStr)" : "Copied · \(secStr) (⌘V)"
                            if self.soundCueEnabled {
                                self.playReadyCue()
                            }
                            self.showDoneToast(badge)
                        }
                        await self.refreshStatus()
                        return

                    case "error":
                        let msg = obj["message"] as? String ?? "Stream error"
                        ws.cancel(with: .goingAway, reason: nil)
                        self.activeWS = nil
                        self.isRecording = false
                        self.isAcceptingPCM = false
                        self.audio.stop()
                        self.showErrorToast(msg)
                        return

                    default:
                        break
                    }
                } catch {
                    if self.activeWS === ws {
                        self.activeWS = nil
                        if self.isRecording {
                            self.isRecording = false
                            self.isAcceptingPCM = false
                            self.audio.stop()
                        }
                        self.hudPhase = .hidden
                        self.hud.hide()
                    }
                    return
                }
            }
        }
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
        dictionaryWindow.show()
    }

    func refreshVocabulary() async {
        guard await client.isHealthy() else { return }
        if let terms = try? await client.fetchDictionary() {
            dictionaryTerms = terms
        }
        if let snips = try? await client.fetchSnippets() {
            snippetsList = snips
        }
    }

    func addDictionaryTerms(_ terms: [String], note: String = "") async {
        if let updated = try? await client.addDictionaryTerms(terms, note: note) {
            dictionaryTerms = updated
            await refreshStatus()
        }
    }

    func deleteDictionaryTerm(_ term: String) async {
        if let updated = try? await client.removeDictionaryTerm(term) {
            dictionaryTerms = updated
            await refreshStatus()
        }
    }

    func addSnippet(trigger: String, expansion: String) async {
        if let updated = try? await client.addSnippet(trigger: trigger, expansion: expansion) {
            snippetsList = updated
            await refreshStatus()
        }
    }

    func deleteSnippet(trigger: String) async {
        if let updated = try? await client.removeSnippet(trigger: trigger) {
            snippetsList = updated
            await refreshStatus()
        }
    }
}
