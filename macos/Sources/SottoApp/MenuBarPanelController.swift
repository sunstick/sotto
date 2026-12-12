import AppKit
import Combine
import SwiftUI

/// Native NSStatusItem + instant-open (mouseDown, 0ms) Liquid Glass floating panel
/// combining true 22pt continuous rounded outer corners with native MenuBarExtra responsiveness.
@MainActor
final class MenuBarPanelController: NSObject {
    private let controller: AppController
    private let statusItem: NSStatusItem
    private let panel: MenuBarPanel
    private let hostingView: AutoSizingHostingView<MenuBarView>

    private var cancellables = Set<AnyCancellable>()
    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?
    private var localKeyMonitor: Any?
    private var resignObserver: NSObjectProtocol?
    private var otherWindowKeyObserver: NSObjectProtocol?
    private var cachedContentSize: NSSize = NSSize(width: 330, height: 390)

    init(controller: AppController) {
        self.controller = controller
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        let rootView = MenuBarView(controller: controller, updater: controller.updater)
        let hosting = AutoSizingHostingView(rootView: rootView)
        hosting.translatesAutoresizingMaskIntoConstraints = false
        self.hostingView = hosting

        let p = MenuBarPanel(
            contentRect: NSRect(x: 0, y: 0, width: 330, height: 390),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.isMovable = false
        p.hidesOnDeactivate = false
        p.contentView = Self.makeGlassContainer(wrapping: hosting)
        self.panel = p

        super.init()

        p.onEscape = { [weak self] in
            self?.close()
        }

        hosting.onFittingSizeChange = { [weak self] newSize in
            guard let self else { return }
            self.cachedContentSize = NSSize(
                width: max(330, ceil(newSize.width)),
                height: max(120, ceil(newSize.height))
            )
            self.resizePanelKeepingTopEdge(to: self.cachedContentSize)
        }

        configureStatusItem()
        observeIconChanges()

        controller.onRequestClosePopover = { [weak self] in
            self?.close()
        }

        // Pre-warm initial SwiftUI layout off-screen so the very first click opens in 0ms
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.hostingView.layoutSubtreeIfNeeded()
            let fit = self.hostingView.fittingSize
            if fit.height > 80 {
                self.cachedContentSize = NSSize(
                    width: max(330, ceil(fit.width)),
                    height: ceil(fit.height)
                )
            }
        }
    }

    private static func makeGlassContainer(wrapping contentView: NSView) -> NSView {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = 22
            glass.style = .regular
            glass.contentView = contentView
            return glass
        } else {
            let effect = NSVisualEffectView()
            effect.material = .popover
            effect.blendingMode = .behindWindow
            effect.state = .active
            effect.wantsLayer = true
            effect.layer?.cornerRadius = 22
            effect.layer?.cornerCurve = .continuous
            effect.layer?.masksToBounds = true
            effect.addSubview(contentView)
            NSLayoutConstraint.activate([
                contentView.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
                contentView.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
                contentView.topAnchor.constraint(equalTo: effect.topAnchor),
                contentView.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
            ])
            return effect
        }
    }

    private func configureStatusItem() {
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(handleStatusItemClick(_:))
        // Trigger on mouseDown (not mouseUp) to match native MenuBarExtra 0ms response
        button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        updateStatusIcon()
    }

    private func observeIconChanges() {
        controller.$hudPhase
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateStatusIcon() }
            .store(in: &cancellables)
    }

    private func updateStatusIcon() {
        guard let button = statusItem.button else { return }
        let symbolName = controller.menuBarIcon
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Sotto")?
            .withSymbolConfiguration(config)
        img?.isTemplate = true
        button.image = img
    }

    @objc private func handleStatusItemClick(_ sender: Any?) {
        if panel.isVisible {
            close()
        } else {
            open()
        }
    }

    func open() {
        let fit = hostingView.fittingSize
        if fit.height > 80 {
            cachedContentSize = NSSize(width: max(330, ceil(fit.width)), height: ceil(fit.height))
        }
        let frame = anchoredFrame(for: cachedContentSize)
        panel.setFrame(frame, display: true)
        panel.alphaValue = 1
        // Show immediately on frame 0 without fade delay, then make key for Pickers/Menus
        panel.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKey()

        installDismissMonitors()

        // Refresh permissions/status asynchronously after panel is already visible
        DispatchQueue.main.async { [weak self] in
            self?.controller.refreshPermissions()
        }
        Task { await controller.refreshStatus() }
    }

    func close() {
        guard panel.isVisible else { return }
        removeDismissMonitors()
        panel.orderOut(nil)
    }

    private func anchoredFrame(for size: NSSize) -> NSRect {
        let buttonWindowFrame = statusItem.button?.window?.frame
        let screen = NSScreen.screens.first(where: { screen in
            if let rect = buttonWindowFrame {
                return screen.frame.intersects(rect)
            }
            return false
        }) ?? NSScreen.main

        guard let visible = screen?.visibleFrame else {
            return NSRect(x: 200, y: 200, width: size.width, height: size.height)
        }

        let gap: CGFloat = 6
        let topY: CGFloat
        let centerX: CGFloat

        if let rect = buttonWindowFrame {
            topY = rect.minY - gap
            centerX = rect.midX
        } else {
            topY = visible.maxY - gap
            centerX = visible.maxX - size.width / 2 - 12
        }

        let minX = visible.minX + 10
        let maxX = visible.maxX - size.width - 10
        let x = min(max(centerX - size.width / 2, minX), maxX)
        let y = max(visible.minY + 10, topY - size.height)
        return NSRect(x: round(x), y: round(y), width: round(size.width), height: round(size.height))
    }

    private func resizePanelKeepingTopEdge(to size: NSSize) {
        guard panel.isVisible else { return }
        let width = round(max(330, size.width))
        let height = round(max(120, size.height))
        let current = panel.frame
        if abs(current.width - width) < 1 && abs(current.height - height) < 1 {
            return
        }
        let newY = round(current.maxY - height)
        panel.setFrame(NSRect(x: current.origin.x, y: newY, width: width, height: height), display: true)
    }

    private func installDismissMonitors() {
        removeDismissMonitors()

        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.panel.isVisible else { return }
                let loc = NSEvent.mouseLocation
                // Let handleStatusItemClick own toggling when clicking the status bar icon itself
                if let btnFrame = self.statusItem.button?.window?.frame, btnFrame.contains(loc) {
                    return
                }
                if !self.panel.frame.contains(loc) {
                    self.close()
                }
            }
        }

        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, self.panel.isVisible else { return event }
            if let win = event.window,
               win !== self.panel,
               win !== self.statusItem.button?.window,
               win.level == .normal
            {
                self.close()
            }
            return event
        }

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53, self?.panel.isVisible == true { // Esc
                self?.close()
                return nil
            }
            return event
        }

        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.close()
            }
        }

        otherWindowKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let win = note.object as? NSWindow else { return }
            Task { @MainActor [weak self] in
                guard let self, self.panel.isVisible else { return }
                if win !== self.panel && win.level == .normal {
                    self.close()
                }
            }
        }
    }

    private func removeDismissMonitors() {
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
        if let monitor = localClickMonitor {
            NSEvent.removeMonitor(monitor)
            localClickMonitor = nil
        }
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
        if let observer = resignObserver {
            NotificationCenter.default.removeObserver(observer)
            resignObserver = nil
        }
        if let observer = otherWindowKeyObserver {
            NotificationCenter.default.removeObserver(observer)
            otherWindowKeyObserver = nil
        }
    }
}

private final class MenuBarPanel: NSPanel {
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

private final class AutoSizingHostingView<Content: View>: NSHostingView<Content> {
    var onFittingSizeChange: ((NSSize) -> Void)?
    private var lastReportedSize: NSSize = .zero

    override func layout() {
        super.layout()
        let fit = fittingSize
        if abs(fit.width - lastReportedSize.width) >= 1 || abs(fit.height - lastReportedSize.height) >= 1 {
            lastReportedSize = fit
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.onFittingSizeChange?(self.fittingSize)
            }
        }
    }
}
