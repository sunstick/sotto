import AppKit
import SwiftUI

/// Non-activating bottom-center floating HUD panel (never steals focus from active app).
final class FloatingHUDWindowController {
    private var panel: NSPanel?
    private let hostingView: NSHostingView<FloatingHUDView>

    init(controller: AppController) {
        self.hostingView = NSHostingView(rootView: FloatingHUDView(controller: controller))
    }

    func show() {
        if panel == nil {
            let p = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 460, height: 84),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.level = .statusBar
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            p.backgroundColor = .clear
            p.isOpaque = false
            p.hasShadow = true
            p.ignoresMouseEvents = true
            p.isMovable = false
            p.contentView = hostingView
            self.panel = p
        }
        reposition()
        panel?.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
    }

    func reposition() {
        guard let panel else { return }
        let mouseLoc = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) }) ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let size = hostingView.fittingSize
        let width = max(240, min(560, size.width))
        let height = max(52, min(140, size.height))
        let x = visible.midX - width / 2.0
        let y = visible.minY + 28.0
        panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
    }
}

struct FloatingHUDView: View {
    @ObservedObject var controller: AppController

    var body: some View {
        Group {
            switch controller.hudPhase {
            case .hidden:
                EmptyView()
            case .recording(let isCommand, let style, let locked):
                recordingPill(isCommand: isCommand, style: style, locked: locked)
            case .finalizing(let isCommand):
                statusPill(
                    icon: "sparkles",
                    color: .cyan,
                    title: isCommand ? "Rewriting selection..." : "Cleaning...",
                    subtitle: controller.livePreview
                )
            case .done(let summary):
                statusPill(
                    icon: "checkmark.circle.fill",
                    color: .green,
                    title: summary,
                    subtitle: ""
                )
            case .error(let message):
                statusPill(
                    icon: "exclamationmark.triangle.fill",
                    color: .orange,
                    title: message,
                    subtitle: ""
                )
            }
        }
        .padding(6)
    }

    private func recordingPill(isCommand: Bool, style: String, locked: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Circle()
                    .fill(isCommand ? Color.purple : Color.red)
                    .frame(width: 9, height: 9)

                WaveformBars(level: controller.audioLevel, tint: isCommand ? .purple : .cyan)
                    .frame(width: 48, height: 18)

                Text(isCommand ? "Command" : "Sotto · \(style)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))

                if locked {
                    Text("LOCKED")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.yellow)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.yellow.opacity(0.18), in: Capsule())
                }

                if controller.pipelinedClauses > 0 {
                    Text("⚡\(controller.pipelinedClauses)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.cyan)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.cyan.opacity(0.18), in: Capsule())
                }

                Spacer(minLength: 8)
                Text(
                    locked
                        ? (controller.autoStopOnSilence ? "Pause to finish · Esc cancel" : "Tap hotkey to finish · Esc cancel")
                        : "Esc to cancel"
                )
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.45))
            }

            if !controller.livePreview.isEmpty {
                Text(controller.livePreview)
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(3)
                    .truncationMode(.head)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .frame(minWidth: 280, maxWidth: 540, alignment: .leading)
        .background(.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.white.opacity(0.14), lineWidth: 1)
        )
    }

    private func statusPill(icon: String, color: Color, title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .foregroundStyle(color)
                    .font(.system(size: 13, weight: .semibold))
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
            }
            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(2)
                    .truncationMode(.head)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minWidth: 200, maxWidth: 500, alignment: .leading)
        .background(.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(color.opacity(0.35), lineWidth: 1)
        )
    }
}

struct WaveformBars: View {
    let level: Float
    let tint: Color
    private let multipliers: [CGFloat] = [0.45, 0.85, 1.0, 0.72, 0.92, 0.55]

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<multipliers.count, id: \.self) { i in
                let h = max(3.5, min(18.0, CGFloat(level) * 18.0 * multipliers[i] + 3.0))
                Capsule()
                    .fill(tint)
                    .frame(width: 4, height: h)
                    .animation(.easeOut(duration: 0.08), value: level)
            }
        }
    }
}
