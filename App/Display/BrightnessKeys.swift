import AppKit
import ApplicationServices

/// Catches the brightness keys (F1/F2 on Apple keyboards) before macOS does.
///
/// The keys arrive as `NX_SYSDEFINED` events (subtype 8, key 2 = up, 3 = down), or on some
/// keyboards as key codes 144/145. A session event tap sees them first; `handler` decides whether
/// Mixette takes the key (an external display) or lets macOS have it (the built-in display).
/// The tap needs the Accessibility grant.
@MainActor final class BrightnessKeys {
    /// Called for each press and repeat. Returns true when Mixette handled it.
    var handler: ((_ up: Bool, _ fine: Bool) -> Bool)?
    private(set) var isTrusted = AXIsProcessTrusted()
    var onTrustChange: (() -> Void)?

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var trustTimer: Timer?
    /// A key release is swallowed only if its press was.
    private var consumedKeys = Set<Int>()

    private static let systemDefined = CGEventType(rawValue: 14)!  // NX_SYSDEFINED
    private static let auxControlButtons: Int16 = 8  // NX_SUBTYPE_AUX_CONTROL_BUTTONS
    private static let brightnessUp = 2  // NX_KEYTYPE_BRIGHTNESS_UP
    private static let brightnessDown = 3  // NX_KEYTYPE_BRIGHTNESS_DOWN

    func start() {
        if AXIsProcessTrusted() { install() } else { watchTrust() }
    }

    /// Shows the system prompt that leads to Settings › Privacy & Security › Accessibility.
    func requestAccess() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        watchTrust()
    }

    /// The grant can be given (or taken back) at any time in System Settings.
    private func watchTrust() {
        guard trustTimer == nil else { return }
        trustTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, AXIsProcessTrusted() else { return }
                self.trustTimer?.invalidate()
                self.trustTimer = nil
                self.install()
            }
        }
    }

    private func install() {
        isTrusted = true
        onTrustChange?()
        guard tap == nil else { return }
        let mask = CGEventMask(1 << Self.systemDefined.rawValue)
            | CGEventMask(1 << CGEventType.keyDown.rawValue) | CGEventMask(1 << CGEventType.keyUp.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: brightnessKeysCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque())
        else {
            isTrusted = false
            onTrustChange?()
            watchTrust()
            return
        }
        self.tap = tap
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    /// True to swallow the event.
    fileprivate func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        let key: (up: Bool, pressed: Bool, id: Int)
        if type == Self.systemDefined {
            guard let event = NSEvent(cgEvent: event), event.subtype.rawValue == Self.auxControlButtons else { return false }
            let code = (event.data1 & 0xFFFF_0000) >> 16
            guard code == Self.brightnessUp || code == Self.brightnessDown else { return false }
            key = (code == Self.brightnessUp, (event.data1 & 0xFF00) >> 8 == 0x0A, code)
        } else {
            let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
            guard code == 144 || code == 145 else { return false }
            key = (code == 144, type == .keyDown, code)
        }
        guard key.pressed else { return consumedKeys.remove(key.id) != nil }
        let flags = event.flags
        let fine = flags.contains(.maskAlternate) && flags.contains(.maskShift)
        guard handler?(key.up, fine) == true else { return false }
        consumedKeys.insert(key.id)
        return true
    }
}

/// Event tap callback: the tap's run loop source is on the main run loop.
nonisolated private func brightnessKeysCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let keys = Unmanaged<BrightnessKeys>.fromOpaque(userInfo).takeUnretainedValue()
    // The event stays on the main thread: it is only read there, then handed back to the system.
    nonisolated(unsafe) let unsafeEvent = event
    let swallowed = MainActor.assumeIsolated { keys.handle(type: type, event: unsafeEvent) }
    return swallowed ? nil : Unmanaged.passUnretained(event)
}
