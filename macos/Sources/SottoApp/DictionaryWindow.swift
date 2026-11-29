import AppKit
import SwiftUI

@MainActor
final class DictionaryFormState: ObservableObject {
    @Published var activeTab: VocabTab = .dictionary
    @Published var termInput: String = ""
    @Published var noteInput: String = ""
    @Published var snippetTrigger: String = ""
    @Published var snippetExpansion: String = ""
    @Published var statusMessage: String?
}

/// Dedicated native macOS window for editing Personal Dictionary terms and Voice Snippets.
@MainActor
final class DictionaryWindowController {
    private var window: NSWindow?
    private let controller: AppController
    private let formState = DictionaryFormState()

    init(controller: AppController) {
        self.controller = controller
    }

    func show() {
        if window == nil {
            let hosting = NSHostingController(
                rootView: DictionaryManagerView(controller: controller, form: formState)
            )
            let win = NSWindow(contentViewController: hosting)
            win.title = "Sotto — Dictionary & Snippets"
            win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            win.setContentSize(NSSize(width: 480, height: 460))
            win.minSize = NSSize(width: 420, height: 360)
            win.isReleasedWhenClosed = false
            win.center()
            self.window = win
        }
        Task {
            await controller.refreshVocabulary()
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

enum VocabTab: String, CaseIterable, Identifiable {
    case dictionary = "Dictionary"
    case snippets = "Snippets"
    var id: String { rawValue }
}

struct DictionaryManagerView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var form: DictionaryFormState

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("", selection: $form.activeTab) {
                ForEach(VocabTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if !controller.isDaemonOnline {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("Start sottod from the menu bar to edit your dictionary and snippets.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Start") {
                        Task {
                            await controller.startAndWarmDaemon()
                            await controller.refreshVocabulary()
                        }
                    }
                    .controlSize(.small)
                }
                .padding(10)
                .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }

            if form.activeTab == .dictionary {
                dictionaryView
            } else {
                snippetsView
            }

            if let msg = form.statusMessage {
                Text(msg)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(minWidth: 440, minHeight: 400)
        .onAppear {
            Task { await controller.refreshVocabulary() }
        }
    }

    // MARK: - Dictionary Tab

    private var dictionaryView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Add names, technical terms, or acronyms (separate multiple terms with commas). Sotto feeds them into both speech recognition and LLM cleanup immediately.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                TextField("e.g. Sotto, sglang-omni, Qwen3-ASR", text: $form.termInput)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { addTerms() }

                TextField("Note (optional)", text: $form.noteInput)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 120)
                    .onSubmit { addTerms() }

                Button("Add") { addTerms() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!controller.isDaemonOnline || form.termInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            List {
                ForEach(controller.dictionaryTerms) { entry in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.term)
                                .font(.system(size: 13, weight: .medium))
                            if !entry.note.isEmpty {
                                Text(entry.note)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button {
                            Task {
                                await controller.deleteDictionaryTerm(entry.term)
                                form.statusMessage = "Removed \"\(entry.term)\""
                            }
                        } label: {
                            Image(systemName: "trash")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.vertical, 2)
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(.quaternary, lineWidth: 1)
            )
        }
    }

    private func addTerms() {
        let separators = CharacterSet(charactersIn: ",，\n")
        let parsed = form.termInput
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !parsed.isEmpty else { return }
        let note = form.noteInput.trimmingCharacters(in: .whitespacesAndNewlines)
        form.termInput = ""
        form.noteInput = ""
        Task {
            await controller.addDictionaryTerms(parsed, note: note)
            form.statusMessage = "Added \(parsed.count) term\(parsed.count == 1 ? "" : "s") (KV cache refreshing in background)"
        }
    }

    // MARK: - Snippets Tab

    private var snippetsView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Voice snippets replace a spoken phrase or recurring misrecognition automatically (e.g. \"my email\" → your address, or \"骚头\" → \"Sotto\").")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                TextField("Trigger phrase", text: $form.snippetTrigger)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 140)
                    .onSubmit { addSnippet() }

                Image(systemName: "arrow.right")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)

                TextField("Replacement text", text: $form.snippetExpansion)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { addSnippet() }

                Button("Add") { addSnippet() }
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        !controller.isDaemonOnline
                            || form.snippetTrigger.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || form.snippetExpansion.isEmpty
                    )
            }

            List {
                ForEach(controller.snippetsList) { item in
                    HStack(spacing: 8) {
                        Text(item.trigger)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.cyan)
                        Image(systemName: "arrow.right")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                        Text(item.expansion)
                            .font(.system(size: 12.5))
                            .lineLimit(2)
                        Spacer()
                        Button {
                            Task {
                                await controller.deleteSnippet(trigger: item.trigger)
                                form.statusMessage = "Removed snippet \"\(item.trigger)\""
                            }
                        } label: {
                            Image(systemName: "trash")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.vertical, 2)
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(.quaternary, lineWidth: 1)
            )
        }
    }

    private func addSnippet() {
        let trig = form.snippetTrigger.trimmingCharacters(in: .whitespacesAndNewlines)
        let exp = form.snippetExpansion
        guard !trig.isEmpty, !exp.isEmpty else { return }
        form.snippetTrigger = ""
        form.snippetExpansion = ""
        Task {
            await controller.addSnippet(trigger: trig, expansion: exp)
            form.statusMessage = "Saved snippet \"\(trig)\" → \"\(exp)\""
        }
    }
}
