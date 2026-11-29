import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Global hotkey manager supporting TWO backends:
///
/// 1. **Zero-Permission Carbon `RegisterEventHotKey`** (`⌥ + Space`, `⌃ + Space` + `+⇧` Command Mode):
///    Works on locked-down / corporate MDM Macs with ZERO Accessibility or Input Monitoring permissions.
///    Supports hybrid Hold-to-Talk (hold > 0.35s & release) AND Tap-to-Toggle (quick tap to lock
///    hands-free recording, tap again to commit). Temporarily binds `Esc` only while recording.
///
/// 2. **Accessibility `CGEventTap`** (`Right Option`, `Fn`, `Right Command`):
///    Single-modifier hold-to-talk when Accessibility permission is available.
final class HotkeyManager {
    var hotkey: HotkeyChoice = .optionSpace

    var onPressStart: ((_ isCommand: Bool) -> Void)?
    var onLockHandsFree: (() -> Void)?
    var onReleaseCommit: (() -> Void)?
    var onCancel: (() -> Void)?

    // CGEventTap state
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var isHeld = false
    private var pressStartedAt: TimeInterval = 0
    private let minimumModifierHoldSeconds: TimeInterval = 0.16

    // Carbon RegisterEventHotKey state
    private var carbonHandlerRef: EventHandlerRef?
    private var dictateHotKeyRef: EventHotKeyRef?
    private var commandHotKeyRef: EventHotKeyRef?
    private var escapeHotKeyRef: EventHotKeyRef?
    private var carbonSessionActive = false
    private var carbonLocked = false
    private var carbonPressedAt: TimeInterval = 0
    private let holdThresholdSeconds: TimeInterval = 0.35

    private static let hotKeySignature: OSType = 0x534F5454 // 'SOTT'
    private static let dictateHotKeyID: UInt32 = 1
    private static let commandHotKeyID: UInt32 = 2
    private static let escapeHotKeyID: UInt32 = 3

    var isRunning: Bool {
        eventTap != nil || dictateHotKeyRef != nil
    }

    @discardableResult
    func start() -> Bool {
        stop()
        if hotkey.requiresAccessibility {
            return startEventTap()
        } else {
            return startCarbonHotKeys()
        }
    }

    func stop() {
        stopEventTap()
        stopCarbonHotKeys()
    }

    /// Call when recording finishes externally (e.g. from menu bar button) so toggle state resets.
    func resetSessionState() {
        isHeld = false
        carbonSessionActive = false
        carbonLocked = false
        unregisterEscapeHotKey()
    }

    // MARK: - Backend 1: Zero-Permission Carbon RegisterEventHotKey

    private func startCarbonHotKeys() -> Bool {
        var eventTypes = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        let userData = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData in
                guard let eventRef, let userData else { return noErr }
                let mgr = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                mgr.handleCarbonEvent(eventRef)
                return noErr
            },
            eventTypes.count,
            &eventTypes,
            userData,
            &carbonHandlerRef
        )
        guard installStatus == noErr else { return false }

        let baseMods = hotkey.carbonModifiers
        let dictID = EventHotKeyID(signature: Self.hotKeySignature, id: Self.dictateHotKeyID)
        let s1 = RegisterEventHotKey(
            UInt32(kVK_Space),
            baseMods,
            dictID,
            GetApplicationEventTarget(),
            0,
            &dictateHotKeyRef
        )
        if s1 != noErr {
            stopCarbonHotKeys()
            return false
        }

        // Register +Shift variant for Voice Command Mode (reads clipboard/selection)
        let cmdID = EventHotKeyID(signature: Self.hotKeySignature, id: Self.commandHotKeyID)
        _ = RegisterEventHotKey(
            UInt32(kVK_Space),
            baseMods | UInt32(shiftKey),
            cmdID,
            GetApplicationEventTarget(),
            0,
            &commandHotKeyRef
        )
        return true
    }

    private func stopCarbonHotKeys() {
        unregisterEscapeHotKey()
        if let ref = dictateHotKeyRef {
            UnregisterEventHotKey(ref)
            dictateHotKeyRef = nil
        }
        if let ref = commandHotKeyRef {
            UnregisterEventHotKey(ref)
            commandHotKeyRef = nil
        }
        if let handler = carbonHandlerRef {
            RemoveEventHandler(handler)
            carbonHandlerRef = nil
        }
        carbonSessionActive = false
        carbonLocked = false
    }

    private func registerEscapeHotKey() {
        guard escapeHotKeyRef == nil else { return }
        let escID = EventHotKeyID(signature: Self.hotKeySignature, id: Self.escapeHotKeyID)
        _ = RegisterEventHotKey(
            UInt32(kVK_Escape),
            0,
            escID,
            GetApplicationEventTarget(),
            0,
            &escapeHotKeyRef
        )
    }

    private func unregisterEscapeHotKey() {
        if let ref = escapeHotKeyRef {
            UnregisterEventHotKey(ref)
            escapeHotKeyRef = nil
        }
    }

    private func handleCarbonEvent(_ event: EventRef) {
        var hkID = EventHotKeyID()
        let status = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &hkID
        )
        guard status == noErr, hkID.signature == Self.hotKeySignature else { return }

        let kind = GetEventKind(event)
        if hkID.id == Self.escapeHotKeyID {
            if kind == UInt32(kEventHotKeyPressed) && carbonSessionActive {
                carbonSessionActive = false
                carbonLocked = false
                unregisterEscapeHotKey()
                DispatchQueue.main.async { [weak self] in
                    self?.onCancel?()
                }
            }
            return
        }

        let isCommand = (hkID.id == Self.commandHotKeyID)

        if kind == UInt32(kEventHotKeyPressed) {
            if !carbonSessionActive {
                // Start recording immediately
                carbonSessionActive = true
                carbonLocked = false
                carbonPressedAt = Date().timeIntervalSinceReferenceDate
                registerEscapeHotKey()
                DispatchQueue.main.async { [weak self] in
                    self?.onPressStart?(isCommand)
                }
            } else if carbonLocked {
                // Second press while hands-free locked -> commit!
                carbonSessionActive = false
                carbonLocked = false
                unregisterEscapeHotKey()
                DispatchQueue.main.async { [weak self] in
                    self?.onReleaseCommit?()
                }
            }
        } else if kind == UInt32(kEventHotKeyReleased) {
            guard carbonSessionActive, !carbonLocked else { return }
            let heldFor = Date().timeIntervalSinceReferenceDate - carbonPressedAt
            if heldFor >= holdThresholdSeconds {
                // Hold-to-Talk: user held the combo while speaking -> commit on release
                carbonSessionActive = false
                unregisterEscapeHotKey()
                DispatchQueue.main.async { [weak self] in
                    self?.onReleaseCommit?()
                }
            } else {
                // Quick tap (< 0.35s): lock into hands-free toggle mode!
                carbonLocked = true
                DispatchQueue.main.async { [weak self] in
                    self?.onLockHandsFree?()
                }
            }
        }
    }

    // MARK: - Backend 2: Accessibility CGEventTap (Single Modifier Keys)

    private func startEventTap() -> Bool {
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
                mgr.handleTapEvent(type: type, event: event)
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

    private func stopEventTap() {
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

    private func handleTapEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return
        }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)

        if type == .keyDown {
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
        case .optionSpace, .controlSpace:
            return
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
            if heldFor < minimumModifierHoldSeconds {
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
