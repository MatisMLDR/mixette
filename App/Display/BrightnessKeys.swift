import AppKit
import ApplicationServices

/// Catches the brightness keys (F1/F2 on Apple keyboards) before macOS does.
///
/// The keys arrive as `NX_SYSDEFINED` events (subtype 8, key 2 = up, 3 = down), or on some
/// keyboards as key codes 144/145. A session event tap sees them first; `handler` decides whether
/// Mixette takes the key (an external display) or lets macOS have it (the built-in display).
/// The tap needs the Accessibility grant and is disabled whenever no external display is connected.
@MainActor final class BrightnessKeys {
    /// Called for each press and repeat. Returns true when Mixette handled it.
    var handler: ((_ up: Bool, _ fine: Bool) -> Bool)?
    private(set) var isTrusted = AXIsProcessTrusted()
    var onTrustChange: (() -> Void)?

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var isActive = false
    private var trustObserver: NSObjectProtocol?
    private var promptTimer: Timer?
    private var promptRemainingChecks = 0
    /// A key release is swallowed only if its press was.
    private var consumedKeys = Set<Int>()

    private static let systemDefined = CGEventType(rawValue: 14)!  // NX_SYSDEFINED
    private static let auxControlButtons: Int16 = 8  // NX_SUBTYPE_AUX_CONTROL_BUTTONS
    private static let brightnessUp = 2  // NX_KEYTYPE_BRIGHTNESS_UP
    private static let brightnessDown = 3  // NX_KEYTYPE_BRIGHTNESS_DOWN
    private static let accessibilityNotification = Notification.Name("com.apple.accessibility.api")

    func start() {
        observeTrustChanges()
        refreshTrust()
    }

    /// Installs or tears down the event tap: removed from WindowServer when only the built-in display
    /// is connected, avoiding system-wide keystroke interception while unused.
    func setActive(_ active: Bool) {
        guard isActive != active else { return }
        isActive = active
        if active {
            if isTrusted { install() }
        } else {
            tearDown()
        }
    }

    /// Shows the system prompt that leads to Settings › Privacy & Security › Accessibility.
    func requestAccess() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        // Distributed notifications usually fire on grant, plus a bounded fallback while Settings is open.
        startBoundedPromptWatch()
    }

    /// Re-checks Accessibility trust (called on panel open and when macOS broadcasts a change).
    func refreshTrust() {
        let trusted = AXIsProcessTrusted()
        if trusted {
            stopPromptWatch()
            if isActive {
                if tap == nil {
                    install()
                } else if !isTrusted {
                    isTrusted = true
                    onTrustChange?()
                }
            } else if !isTrusted {
                isTrusted = true
                onTrustChange?()
            }
        } else {
            tearDown()
            if isTrusted {
                isTrusted = false
                onTrustChange?()
            }
        }
    }

    /// macOS broadcasts `com.apple.accessibility.api` whenever any Accessibility toggle changes:
    /// detects both grants and revocations with zero background polling.
    private func observeTrustChanges() {
        guard trustObserver == nil else { return }
        trustObserver = DistributedNotificationCenter.default().addObserver(
            forName: Self.accessibilityNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshTrust()
                // AXIsProcessTrusted() can lag briefly behind the notification on macOS.
                Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(200))
                    self?.refreshTrust()
                }
            }
        }
    }

    /// Bounded fallback polling only after clicking "Allow" (stops as soon as trusted or after 60 s).
    private func startBoundedPromptWatch() {
        stopPromptWatch()
        promptRemainingChecks = 30
        let timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshTrust()
                self.promptRemainingChecks -= 1
                if self.isTrusted || self.promptRemainingChecks <= 0 {
                    self.stopPromptWatch()
                }
            }
        }
        timer.tolerance = 0.5
        promptTimer = timer
    }

    private func stopPromptWatch() {
        promptTimer?.invalidate()
        promptTimer = nil
        promptRemainingChecks = 0
    }

    private func install() {
        guard tap == nil else { return }
        let mask = CGEventMask(1 << Self.systemDefined.rawValue)
            | CGEventMask(1 << CGEventType.keyDown.rawValue) | CGEventMask(1 << CGEventType.keyUp.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: brightnessKeysCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque())
        else {
            if isTrusted {
                isTrusted = false
                onTrustChange?()
            }
            return
        }
        self.tap = tap
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: isActive)
        if !isTrusted {
            isTrusted = true
            onTrustChange?()
        }
    }

    private func tearDown() {
        consumedKeys.removeAll()
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        tap = nil
        source = nil
    }

    /// True to swallow the event.
    fileprivate func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout {
            if let tap, isActive { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        if type == .tapDisabledByUserInput {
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
    // Fast-path reject regular keyboard events before touching MainActor or Swift objects.
    if type == .keyDown || type == .keyUp {
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        if code != 144 && code != 145 {
            return Unmanaged.passUnretained(event)
        }
    }
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let keys = Unmanaged<BrightnessKeys>.fromOpaque(userInfo).takeUnretainedValue()
    // The event stays on the main thread: it is only read there, then handed back to the system.
    nonisolated(unsafe) let unsafeEvent = event
    let swallowed = MainActor.assumeIsolated { keys.handle(type: type, event: unsafeEvent) }
    return swallowed ? nil : Unmanaged.passUnretained(event)
}
