import AppKit
import SwiftUI

struct MenuBarView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var updater: UpdateManager

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection
            if updater.shouldShowBanner {
                updateBanner
            }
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
            footerSection
        }
        .padding(14)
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
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            if controller.isDaemonOnline, let st = controller.daemonStatus {
                let gb = st.combined_footprint_mb / 1024.0
                HStack(spacing: 5) {
                    Circle().fill(.green).frame(width: 7, height: 7)
                    Text(String(format: "%.2f GB", gb))
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.quaternary.opacity(0.6), in: Capsule())
            } else {
                HStack(spacing: 5) {
                    Circle().fill(.orange).frame(width: 7, height: 7)
                    Text("Offline")
                        .font(.system(size: 11.5))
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
                if !controller.isDaemonOnline {
                    VStack(alignment: .leading, spacing: 4) {
                        Button {
                            Task { await controller.startAndWarmDaemon() }
                        } label: {
                            if controller.isStartingDaemon {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.small)
                                    Text("Starting & warming models…")
                                }
                            } else {
                                Label("Start & Warm", systemImage: "play.fill")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(controller.isStartingDaemon)

                        if controller.isStartingDaemon {
                            Text("First launch downloads ~3 GB of local models once.")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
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
                    .controlSize(.small)

                    Button("Unload LLM") {
                        Task { await controller.unloadLLM() }
                    }
                    .controlSize(.small)
                    .disabled(controller.daemonStatus?.llm.state != "warm")

                    Button("Stop") {
                        Task { await controller.stopDaemon() }
                    }
                    .controlSize(.small)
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

    private func workerRow(title: String, worker: WorkerStatus) -> some View {
        HStack {
            Text(title)
                .fontWeight(.semibold)
                .frame(width: 34, alignment: .leading)
            Text(worker.state == "warm" ? "warm" : "cold")
                .foregroundStyle(worker.state == "warm" ? .green : .secondary)
            Text(shortModelName(worker.model))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            if let fp = worker.memory.footprint_mb {
                Text(String(format: "%.0f MB", fp))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func shortModelName(_ repo: String) -> String {
        repo.split(separator: "/").last.map(String.init) ?? repo
    }

    // MARK: - Settings

    private var settingsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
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

            Toggle("Clause-level LLM pipelining", isOn: $controller.clausePipelineEnabled)
                .font(.system(size: 12))
                .controlSize(.small)

            Toggle("Chime when text is ready", isOn: $controller.soundCueEnabled)
                .font(.system(size: 12))
                .controlSize(.small)

            HStack {
                Button {
                    controller.openDictionaryWindow()
                } label: {
                    let count = controller.daemonStatus?.dictionary_terms ?? controller.dictionaryTerms.count
                    Label("Dictionary & Snippets (\(count))…", systemImage: "book.closed")
                }
                .controlSize(.small)
                Spacer()
            }

            Text("Hold \(controller.hotkeyChoice.shortHint) · Esc to cancel")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
        }
    }

    // MARK: - History

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Recent (click to copy)")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)

            ForEach(controller.recentHistory.prefix(4)) { item in
                Button {
                    controller.copyHistoryItem(item)
                } label: {
                    HStack(alignment: .top, spacing: 6) {
                        Text(item.clean_text)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 4)
                        if let e2e = item.timings_ms?["release_e2e_ms"]?.doubleValue ?? item.timings_ms?["e2e_ms"]?.doubleValue {
                            Text(String(format: "%.1fs", e2e / 1000.0))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.vertical, 3)
                    .padding(.horizontal, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Footer

    private var footerSection: some View {
        HStack(spacing: 8) {
            Button("Refresh") {
                controller.refreshPermissions()
                Task { await controller.refreshStatus() }
            }
            .controlSize(.small)

            updateFooterButton

            Spacer()

            Button("Quit Sotto") {
                NSApplication.shared.terminate(nil)
            }
            .controlSize(.small)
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
                Label("Up to date", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.green)
            }
            .buttonStyle(.plain)
        case .downloading, .installing:
            EmptyView()
        default:
            Button("Check Updates") {
                Task { await controller.checkForUpdates() }
            }
            .controlSize(.small)
        }
    }
}
