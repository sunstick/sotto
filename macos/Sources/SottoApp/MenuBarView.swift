import AppKit
import SwiftUI

@MainActor
private final class MenuBarHoverState: ObservableObject {
    @Published var hoveredHistoryID: Int?
    @Published var copiedHistoryID: Int?
    @Published var hoveredDictionaryRow: Bool = false
    @Published var hoveredRefresh: Bool = false
    @Published var hoveredCheckUpdates: Bool = false
    @Published var hoveredQuit: Bool = false
}

struct MenuBarView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var updater: UpdateManager
    @StateObject private var hover = MenuBarHoverState()

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            headerSection
            if !controller.hasMicPermission {
                microphoneBanner
            }
            if !controller.hasAccessibilityPermission {
                if controller.preferClipboardMode {
                    clipboardModeNotice
                } else {
                    accessibilityPromptBanner
                }
            }
            daemonControlsSection
            Divider()
            settingsSection
            if !controller.recentHistory.isEmpty {
                Divider()
                historySection
            }
            Divider()
            if updater.shouldShowBanner {
                updateBanner
            }
            footerSection
        }
        .padding(16)
        .frame(width: 330)
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack {
            HStack(spacing: 7) {
                Image(systemName: "waveform")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.cyan)
                Text("Sotto")
                    .font(.system(size: 15, weight: .bold))
                Text("v\(updater.currentVersion)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let st = controller.daemonStatus {
                let gb = st.combined_footprint_mb / 1024.0
                HStack(spacing: 5) {
                    Circle().fill(.green).frame(width: 7, height: 7)
                    Text(String(format: "%.2f GB", gb))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.quaternary.opacity(0.6), in: Capsule())
            } else {
                HStack(spacing: 5) {
                    Circle().fill(.green).frame(width: 7, height: 7)
                    Text("Ready")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.quaternary.opacity(0.6), in: Capsule())
            }
        }
    }

    // MARK: - Updates

    @ViewBuilder
    private var updateBanner: some View {
        switch updater.state {
        case .available(let release):
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.cyan)
                    Text("Update Available · v\(release.version)")
                        .font(.system(size: 11.5, weight: .semibold))
                    Spacer()
                }
                let sizeHint: String = {
                    if let bytes = release.dmgSize, bytes > 0 {
                        return String(format: " · %.0f MB", Double(bytes) / (1024 * 1024))
                    }
                    return ""
                }()
                Text("v\(updater.currentVersion) → v\(release.version)\(sizeHint)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Button(release.dmgURL != nil ? "Upgrade Now" : "View Release") {
                        Task { await controller.installAvailableUpdate(release) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button("Notes") {
                        NSWorkspace.shared.open(release.htmlURL)
                    }
                    .controlSize(.small)

                    Spacer()

                    Button("Later") {
                        updater.dismissBanner(for: release.version)
                    }
                    .font(.system(size: 10.5))
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.cyan.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))

        case .downloading(let release, let progress, let receivedMB, let totalMB):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Downloading v\(release.version)…")
                        .font(.system(size: 11.5, weight: .semibold))
                    Spacer()
                    Button("Cancel") {
                        updater.cancelDownload()
                    }
                    .controlSize(.mini)
                }
                ProgressView(value: progress)
                    .controlSize(.small)
                Text(
                    totalMB > 0
                        ? String(format: "%.1f / %.1f MB (%.0f%%)", receivedMB, totalMB, progress * 100)
                        : String(format: "%.1f MB", receivedMB)
                )
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.cyan.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))

        case .installing(let release, let stage):
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Upgrading to v\(release.version)")
                        .font(.system(size: 11.5, weight: .semibold))
                    Text(stage)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.cyan.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))

        case .failed(let message, let release):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                    Text("Update Failed")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.orange)
                }
                Text(message)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Retry") {
                        if let release {
                            Task { await controller.installAvailableUpdate(release) }
                        } else {
                            Task { await controller.checkForUpdates() }
                        }
                    }
                    .controlSize(.small)

                    if let release {
                        Button("Open Release") {
                            NSWorkspace.shared.open(release.htmlURL)
                        }
                        .controlSize(.small)
                    }

                    Spacer()

                    Button("Dismiss") {
                        updater.state = .idle
                    }
                    .font(.system(size: 10.5))
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))

        default:
            EmptyView()
        }
    }

    // MARK: - Permissions

    private var microphoneBanner: some View {
        HStack {
            Label("Microphone permission required", systemImage: "mic.slash")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.orange)
            Spacer()
            Button("Grant") { controller.requestMicrophonePermission() }
                .controlSize(.small)
        }
        .padding(9)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    private var accessibilityPromptBanner: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.orange)
                Text("Accessibility Needed for Auto-Paste")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.orange)
            }
            Text("Grant Accessibility for single-key hold-to-talk & auto-paste, or switch to Clipboard Mode if restricted (e.g. corporate Mac).")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Grant Accessibility") {
                    controller.requestAccessibilityPermission()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button("Use Clipboard Mode") {
                    controller.switchToClipboardMode()
                }
                .controlSize(.small)
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    private var clipboardModeNotice: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "doc.on.clipboard")
                    .font(.system(size: 11))
                    .foregroundStyle(.cyan)
                Text("Clipboard Mode (No Accessibility)")
                    .font(.system(size: 11, weight: .semibold))
                Spacer(minLength: 4)
                Button("Enable Auto-Paste") {
                    controller.requestAccessibilityPermission()
                }
                .font(.system(size: 10.5))
                .buttonStyle(.link)
            }
            if controller.hotkeyChoice.requiresAccessibility {
                HStack(spacing: 6) {
                    Text("Current hotkey needs Accessibility.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("Use ⌥␣") {
                        controller.hotkeyChoice = .optionSpace
                    }
                    .controlSize(.mini)
                }
            } else {
                Text("Hold \(controller.hotkeyChoice.shortHint) → copies clean text, then press ⌘V.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.cyan.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Daemon Controls

    private var daemonControlsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let st = controller.daemonStatus {
                VStack(alignment: .leading, spacing: 4) {
                    workerRow(title: "ASR", worker: st.asr)
                    workerRow(title: "LLM", worker: st.llm)
                }
                .font(.system(size: 11.5))
            }

            HStack(spacing: 8) {
                let asrWarm = controller.daemonStatus?.asr.state == "warm"
                let llmWarm = controller.daemonStatus?.llm.state == "warm"
                let anyLocalWarm = (controller.daemonStatus?.asr.pid != nil) || (controller.daemonStatus?.llm.pid != nil)
                let needsWarm = !asrWarm || (controller.mode == .clean && !llmWarm)
                if controller.isStartingDaemon {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(controller.warmupStatusText ?? "Warming models…")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                } else {
                    Button {
                        Task { await controller.toggleManualDictation() }
                    } label: {
                        Label(
                            isRecordingNow ? "Stop & Paste" : "Dictate Now",
                            systemImage: isRecordingNow ? "stop.circle.fill" : "mic.fill"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(isRecordingNow ? .red : .accentColor)
                    .controlSize(.small)
                    .disabled(isFinalizingNow)

                    Spacer()

                    if needsWarm {
                        Button("Warm") {
                            Task { await controller.startAndWarmDaemon() }
                        }
                        .controlSize(.small)
                        .disabled(controller.isDictating)
                        .help("Pre-load models into memory for instant dictation")
                    }

                    if llmWarm && controller.daemonStatus?.llm.pid != nil {
                        Button("Unload LLM") {
                            Task { await controller.unloadLLM() }
                        }
                        .controlSize(.small)
                        .disabled(controller.isDictating)
                        .help("Free Stage-2 LLM RAM while keeping ASR warm")
                    }

                    if anyLocalWarm {
                        Button("Unload") {
                            Task { await controller.stopDaemon() }
                        }
                        .controlSize(.small)
                        .disabled(controller.isDictating)
                        .help("Unload all local models from memory")
                    }
                }
            }

            if let err = controller.lastError {
                Text(err)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
        }
    }

    private var isRecordingNow: Bool {
        if case .recording = controller.hudPhase { return true }
        return false
    }

    private var isFinalizingNow: Bool {
        if case .finalizing = controller.hudPhase { return true }
        return false
    }

    private func workerRow(title: String, worker: WorkerStatus) -> some View {
        let isWarm = worker.state == "warm"
        return HStack(spacing: 6) {
            Circle()
                .fill(isWarm ? Color.green : Color.secondary.opacity(0.4))
                .frame(width: 6, height: 6)
            Text(title)
                .fontWeight(.semibold)
                .frame(width: 30, alignment: .leading)
            Text(cleanModelName(worker.model))
                .foregroundStyle(isWarm ? Color.primary.opacity(0.85) : Color.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer()
            if isWarm, worker.pid == nil {
                Text("remote")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.cyan)
            } else if isWarm, let fp = worker.memory.footprint_mb {
                Text(String(format: "%.0f MB", fp))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            } else {
                Text("cold")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }
        }
        .help("\(title): \(worker.model) (\(worker.state))")
    }

    private func cleanModelName(_ repo: String) -> String {
        let base = repo.split(separator: "/").last.map(String.init) ?? repo
        // Trim noisy quantization / date suffixes like "-Instruct-2507-4bit" or "-4bit" for clean display
        let trimmed = base
            .replacingOccurrences(of: "-Instruct-2507-Q4_K_M", with: "")
            .replacingOccurrences(of: "-Instruct-2507-4bit", with: "")
            .replacingOccurrences(of: "-Instruct-4bit", with: "")
            .replacingOccurrences(of: "-Q4_K_M", with: "")
            .replacingOccurrences(of: "-4bit", with: "")
        return trimmed
    }

    // MARK: - Settings

    private var settingsSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Hotkey")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $controller.hotkeyChoice) {
                    ForEach(HotkeyChoice.allCases) { h in
                        Text(h.label).tag(h)
                    }
                }
                .labelsHidden()
                .frame(width: 175)
                .controlSize(.small)
            }

            HStack {
                Text("Mode")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $controller.mode) {
                    ForEach(DictationMode.allCases) { m in
                        Text(m.label).tag(m)
                    }
                }
                .labelsHidden()
                .frame(width: 175)
                .controlSize(.small)
            }

            HStack {
                Text("Style")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $controller.styleChoice) {
                    ForEach(StyleOption.allCases) { s in
                        Text(s.label).tag(s)
                    }
                }
                .labelsHidden()
                .frame(width: 175)
                .controlSize(.small)
            }

            HStack {
                Text("Clause-level LLM pipelining")
                    .font(.system(size: 12))
                Spacer()
                Toggle("", isOn: $controller.clausePipelineEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }
            .padding(.top, 2)

            HStack {
                Text("Chime when text is ready")
                    .font(.system(size: 12))
                Spacer()
                Toggle("", isOn: $controller.soundCueEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }

            // Full-width native settings row instead of half-width gray button
            Button {
                controller.openDictionaryWindow()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "book.closed")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Text("Dictionary & Snippets")
                        .font(.system(size: 12))
                        .foregroundStyle(.primary)
                    Spacer()
                    let count = controller.daemonStatus?.dictionary_terms ?? controller.dictionaryTerms.count
                    Text("\(count)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hover.hoveredDictionaryRow ? Color.primary.opacity(0.08) : Color.primary.opacity(0.035))
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hover.hoveredDictionaryRow = $0 }
            .padding(.top, 2)
        }
    }

    // MARK: - History

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Recent")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("Click to copy")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }

            VStack(spacing: 2) {
                ForEach(controller.recentHistory.prefix(3)) { item in
                    let isHovered = hover.hoveredHistoryID == item.id
                    let isCopied = hover.copiedHistoryID == item.id
                    Button {
                        controller.copyHistoryItem(item)
                        hover.copiedHistoryID = item.id
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                            if hover.copiedHistoryID == item.id {
                                hover.copiedHistoryID = nil
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(item.clean_text)
                                .font(.system(size: 11.5))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 4)
                            if isCopied {
                                Label("Copied", systemImage: "checkmark")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.green)
                            } else if isHovered {
                                Image(systemName: "doc.on.doc")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            } else if let e2e = item.timings_ms?["release_e2e_ms"]?.doubleValue
                                ?? item.timings_ms?["e2e_ms"]?.doubleValue
                            {
                                Text(String(format: "%.1fs", e2e / 1000.0))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.vertical, 4.5)
                        .padding(.horizontal, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isHovered ? Color.primary.opacity(0.08) : Color.clear)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(item.clean_text)
                    .onHover { hovering in
                        hover.hoveredHistoryID = hovering ? item.id : (hover.hoveredHistoryID == item.id ? nil : hover.hoveredHistoryID)
                    }
                }
            }
            .padding(.horizontal, -6)
        }
    }

    // MARK: - Footer

    private var footerSection: some View {
        HStack(spacing: 10) {
            Button {
                controller.refreshPermissions()
                Task { await controller.refreshStatus() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(hover.hoveredRefresh ? .primary : .secondary)
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(hover.hoveredRefresh ? Color.primary.opacity(0.08) : Color.clear)
                    )
            }
            .buttonStyle(.plain)
            .onHover { hover.hoveredRefresh = $0 }
            .help("Refresh status & permissions")

            updateFooterButton

            Spacer()

            Button("Quit") {
                NSApplication.shared.terminate(nil)
            }
            .font(.system(size: 11.5))
            .buttonStyle(.plain)
            .foregroundStyle(hover.hoveredQuit ? .primary : .secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(hover.hoveredQuit ? Color.primary.opacity(0.08) : Color.clear)
            )
            .onHover { hover.hoveredQuit = $0 }
        }
    }

    @ViewBuilder
    private var updateFooterButton: some View {
        switch updater.state {
        case .checking:
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text("Checking…")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        case .upToDate:
            Button {
                Task { await controller.checkForUpdates() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.green)
                    Text("Up to date")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
        case .available(let release) where updater.bannerDismissedVersion == release.version:
            Button {
                updater.bannerDismissedVersion = nil
            } label: {
                Label("v\(release.version) available", systemImage: "arrow.down.circle.fill")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.cyan)
            }
            .buttonStyle(.plain)
        case .downloading, .installing:
            EmptyView()
        default:
            Button("Check Updates") {
                Task { await controller.checkForUpdates() }
            }
            .font(.system(size: 11.5))
            .buttonStyle(.plain)
            .foregroundStyle(hover.hoveredCheckUpdates ? .primary : .secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(hover.hoveredCheckUpdates ? Color.primary.opacity(0.08) : Color.clear)
            )
            .onHover { hover.hoveredCheckUpdates = $0 }
        }
    }
}
