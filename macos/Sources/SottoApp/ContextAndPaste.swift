import AppKit
import ApplicationServices
import AVFoundation
import Carbon.HIToolbox
import Foundation

/// Handles macOS TCC permissions, active-app context detection, selected text reading,
/// and pasteboard-safe text injection.
enum ContextAndPaste {
    // MARK: - Permissions

    static func microphoneAuthorized() -> Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    static func requestMicrophonePermission(completion: @escaping (Bool) -> Void) {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            completion(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        default:
            completion(false)
        }
    }

    static func accessibilityAuthorized(prompt: Bool = false) -> Bool {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    static func openPrivacySettings(pane: String) {
        // pane: "Privacy_Microphone" | "Privacy_Accessibility" | "Privacy_ListenEvent"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Active App Style Resolution

    static func frontmostBundleID() -> String {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
    }

    static func frontmostAppName() -> String {
        NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
    }

    static func frontmostWindowTitle() -> String {
        guard accessibilityAuthorized(prompt: false),
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        else {
            return ""
        }
        let appElem = AXUIElementCreateApplication(pid)
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let winObj = winRef
        else {
            return ""
        }
        let winElem = winObj as! AXUIElement
        var titleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(winElem, kAXTitleAttribute as CFString, &titleRef) == .success,
              let title = titleRef as? String
        else {
            return ""
        }
        let cleaned = title
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return String(cleaned.prefix(96))
    }

    /// Lightweight one-line active app + window context for Stage-2 LLM disambiguation.
    static func frontmostContextSummary() -> String {
        let app = frontmostAppName().trimmingCharacters(in: .whitespacesAndNewlines)
        let win = frontmostWindowTitle().trimmingCharacters(in: .whitespacesAndNewlines)
        if !app.isEmpty && !win.isEmpty {
            return "App: \(app) | Window: \(win)"
        }
        if !app.isEmpty {
            return "App: \(app)"
        }
        if !win.isEmpty {
            return "Window: \(win)"
        }
        return ""
    }

    static func resolveStyle(choice: StyleOption, bundleID: String) -> String {
        if choice != .auto {
            return choice.rawValue
        }
        let bid = bundleID.lowercased()
        let chatApps = [
            "com.tinyspeck.slackmacgap",
            "com.electron.lark",
            "com.bytedance.lark",
            "com.apple.mobilesms",
            "com.tencent.xinwechat",
            "com.hnc.discord",
            "ru.keepcoder.telegram",
            "net.whatsapp.whatsapp",
        ]
        if chatApps.contains(where: { bid.contains($0) }) {
            return "chat"
        }

        let emailApps = [
            "com.apple.mail",
            "com.microsoft.outlook",
            "com.readdle.smartemail",
            "com.superhuman.electron",
        ]
        if emailApps.contains(where: { bid.contains($0) }) {
            return "email"
        }

        let codeApps = [
            "com.todesktop.230313mzl4w4u92", // Cursor
            "com.microsoft.vscode",
            "com.apple.terminal",
            "com.googlecode.iterm2",
            "com.mitchellh.ghostty",
            "dev.warp.warp-stable",
            "com.jetbrains.",
            "com.apple.dt.xcode",
            "antigravity",
        ]
        if codeApps.contains(where: { bid.contains($0) }) {
            return "code"
        }
        return "default"
    }

    // MARK: - Selected Text Reader (for Voice Command Mode)

    static func readSelectedText() -> String {
        // 1. Try direct Accessibility selected text (zero clipboard side-effects)
        if accessibilityAuthorized(prompt: false) {
            let sysWide = AXUIElementCreateSystemWide()
            var focusedRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(sysWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
               let focused = focusedRef
            {
                let elem = focused as! AXUIElement
                var selectedRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(elem, kAXSelectedTextAttribute as CFString, &selectedRef) == .success,
                   let str = selectedRef as? String,
                   !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                {
                    return str
                }
            }
        }
        // 2. Fallback: read current clipboard if user copied selection beforehand
        return NSPasteboard.general.string(forType: .string) ?? ""
    }

    // MARK: - Pasteboard-Safe Text Injection

    private struct PasteboardSnapshot {
        let items: [[NSPasteboard.PasteboardType: Data]]
    }

    private static func snapshotPasteboard(_ pb: NSPasteboard) -> PasteboardSnapshot {
        var saved: [[NSPasteboard.PasteboardType: Data]] = []
        for item in pb.pasteboardItems ?? [] {
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    dict[type] = data
                }
            }
            if !dict.isEmpty {
                saved.append(dict)
            }
        }
        return PasteboardSnapshot(items: saved)
    }

    private static func restorePasteboard(_ pb: NSPasteboard, snapshot: PasteboardSnapshot) {
        pb.clearContents()
        var pbItems: [NSPasteboardItem] = []
        for dict in snapshot.items {
            let item = NSPasteboardItem()
            for (t, data) in dict {
                item.setData(data, forType: t)
            }
            pbItems.append(item)
        }
        if !pbItems.isEmpty {
            pb.writeObjects(pbItems)
        }
    }

    /// Writes `text` to the pasteboard, simulates Cmd+V in the active app, and restores
    /// the previous clipboard after a short delay. Falls back to keeping text on clipboard
    /// if Accessibility permission is missing.
    static func pasteText(_ text: String) -> Bool {
        let pb = NSPasteboard.general
        let hasAX = accessibilityAuthorized(prompt: false)
        let snapshot = hasAX ? snapshotPasteboard(pb) : nil

        pb.clearContents()
        pb.setString(text, forType: .string)
        let changeCount = pb.changeCount

        guard hasAX else {
            return false
        }

        // Brief delay so target app sees pasteboard change, then post synthetic Cmd+V
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
            postKeyCombo(keyCode: CGKeyCode(kVK_ANSI_V), flags: .maskCommand)
            if let snapshot {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) {
                    // Only restore if nothing else overwrote the clipboard meanwhile
                    if pb.changeCount == changeCount {
                        restorePasteboard(pb, snapshot: snapshot)
                    }
                }
            }
        }
        return true
    }

    private static func postKeyCombo(keyCode: CGKeyCode, flags: CGEventFlags) {
        guard let src = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false)
        else { return }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cgAnnotatedSessionEventTap)
        up.post(tap: .cgAnnotatedSessionEventTap)
    }
}
