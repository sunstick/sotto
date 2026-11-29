import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Global hold-to-talk hotkey monitor powered by CGEventTap.
///
/// - Hold configured modifier (default Right Option) -> start dictation, release -> commit
/// - Hold modifier + Shift -> start Voice Command Mode on selected text
/// - Press Esc while active -> cancel immediately
final class HotkeyManager {
    var hotkey: HotkeyChoice = .rightOption

    var onPressStart: ((_ isCommand: Bool) -> Void)?
    var onReleaseCommit: (() -> Void)?
    var onCancel: (() -> Void)?

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var isHeld = false
    private var pressStartedAt: TimeInterval = 0
    private var minimumHoldSeconds: TimeInterval = 0.16

    var isRunning: Bool { eventTap != nil }

    @discardableResult
    func start() -> Bool {
        stop()

        let mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.keyDown.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let mgr = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()
                mgr.handle(type: type, event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: userInfo
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.eventTap = tap
        self.runLoopSource = source
        return true
    }

    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
        isHeld = false
    }

    private func handle(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return
        }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)

        if type == .keyDown {
            // Esc cancels active recording
            if isHeld && keyCode == Int64(kVK_Escape) {
                isHeld = false
                DispatchQueue.main.async { [weak self] in
                    self?.onCancel?()
                }
            }
            return
        }

        guard type == .flagsChanged else { return }
        guard keyCode == hotkey.keyCode else { return }

        let flags = event.flags
        let pressedNow: Bool
        switch hotkey {
        case .rightOption:
            pressedNow = flags.contains(.maskAlternate)
        case .fnKey:
            pressedNow = flags.contains(.maskSecondaryFn)
        case .rightCommand:
            pressedNow = flags.contains(.maskCommand)
        }

        if pressedNow && !isHeld {
            isHeld = true
            pressStartedAt = Date().timeIntervalSinceReferenceDate
            let isCommand = flags.contains(.maskShift)
            DispatchQueue.main.async { [weak self] in
                self?.onPressStart?(isCommand)
            }
        } else if !pressedNow && isHeld {
            isHeld = false
            let heldFor = Date().timeIntervalSinceReferenceDate - pressStartedAt
            if heldFor < minimumHoldSeconds {
                DispatchQueue.main.async { [weak self] in
                    self?.onCancel?()
                }
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.onReleaseCommit?()
                }
            }
        }
    }
}
