import AppKit
import Observation
import os

struct DisplayRow: Identifiable, Equatable {
    enum Control: String, Equatable {
        /// DisplayServices: the built-in display, Apple's external displays.
        case native
        /// DDC/CI over the cable: the display's own backlight.
        case ddc
        /// The gamma table: macOS darkens the picture. Works on any display.
        case software
    }

    let id: CGDirectDisplayID
    var name: String
    var isBuiltin: Bool
    var control: Control
    /// The display has a DDC channel Mixette can try.
    var hasDDC: Bool
    var brightness: Double
    /// False while a DDC display's brightness is a guess: it ignores reads and Mixette never set it.
    var isKnown: Bool
}

/// Brightness of every display: a slider each in the panel, and the brightness keys
/// applied to the display under the pointer.
///
/// External displays are dimmed in software by default, whatever their brand: the same percentage
/// gives the same picture everywhere. DDC (the display's own backlight, whose range differs by
/// brand) can be chosen per display from the row's menu.
@Observable @MainActor final class BrightnessModel {
    private(set) var displays: [DisplayRow] = []
    private(set) var keysAllowed = false

    @ObservationIgnored private var ddc: [CGDirectDisplayID: DDCDisplay] = [:]
    @ObservationIgnored private var saved: [String: Double]
    /// Method chosen per display from the menu ("ddc" / "software"); software when absent.
    @ObservationIgnored private var methods: [String: String]
    /// The key each connected display's settings are saved under.
    @ObservationIgnored private var storageKeys: [CGDirectDisplayID: String] = [:]
    @ObservationIgnored private let keys = BrightnessKeys()
    @ObservationIgnored private let hud = BrightnessHUD()
    @ObservationIgnored private let dimmer = GammaDimmer()
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    /// Fades started by the brightness keys. The row already holds the target; these are on screen.
    @ObservationIgnored private var fades: [CGDirectDisplayID: Fade] = [:]
    @ObservationIgnored private var fadeTimer: Timer?
    @ObservationIgnored private var saveTimer: Timer?
    @ObservationIgnored private var savedDirty = false
    @ObservationIgnored private var reapplyTask: Task<Void, Never>?
    @ObservationIgnored private static let savedKey = "brightness"
    @ObservationIgnored private static let methodsKey = "brightnessOverrides"
    @ObservationIgnored private let log = Logger(subsystem: "app.matis.mixette", category: "display")

    init() {
        saved = UserDefaults.standard.dictionary(forKey: Self.savedKey) as? [String: Double] ?? [:]
        methods = UserDefaults.standard.dictionary(forKey: Self.methodsKey) as? [String: String] ?? [:]
        // Written by the automatic DDC detection of an earlier build: no longer followed.
        UserDefaults.standard.removeObject(forKey: "brightnessMethods")
        keys.handler = { [weak self] up, fine in self?.handleKey(up: up, fine: fine) ?? false }
        keys.onTrustChange = { [weak self] in
            guard let self else { return }
            keysAllowed = keys.isTrusted
        }
        keysAllowed = keys.isTrusted
        keys.start()
        refreshDisplays()
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.displaysChanged() }
        })
        // DDC services are recreated and gamma tables reset after sleep.
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.displaysChanged() }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.flushSaved()
                self?.dimmer.restoreAll()
            }
        })
    }

    // MARK: - Actions

    /// From the slider: applied at once, since the display follows the hand.
    func setBrightness(_ value: Double, for id: CGDirectDisplayID) {
        setBrightness(value, for: id, fade: false)
    }

    private func setBrightness(_ value: Double, for id: CGDirectDisplayID, fade: Bool) {
        guard let index = displays.firstIndex(where: { $0.id == id }) else { return }
        let value = min(max(value, 0), 1)
        let onScreen = fades[id]?.level(at: .now) ?? displays[index].brightness
        displays[index].brightness = value
        displays[index].isKnown = true
        // Not over DDC: its writes are 50 ms apart at best, and a stream of them can make a display
        // stop obeying DDC (seen on the MSI G255F).
        if fade, displays[index].control != .ddc, onScreen != value {
            fades[id] = Fade(from: onScreen, to: value, start: .now)
            startFading()
        } else {
            fades[id] = nil
            stopFadingIfIdle()
            apply(displays[index], at: value)
        }
        saved[storageKey(id)] = value
        scheduleSaveBrightness()
    }

    /// From the row's menu: the display's own backlight (DDC) or software dimming.
    func setControl(_ control: DisplayRow.Control, for id: CGDirectDisplayID) {
        guard let index = displays.firstIndex(where: { $0.id == id }), displays[index].control != control,
            control != .native, control != .ddc || displays[index].hasDDC
        else { return }
        if displays[index].control == .software { dimmer.clear(id) }
        fades[id] = nil
        stopFadingIfIdle()
        displays[index].control = control
        // The value now applies through the other method.
        displays[index].isKnown = true
        apply(displays[index], at: displays[index].brightness)
        methods[storageKey(id)] = control.rawValue
        UserDefaults.standard.set(methods, forKey: Self.methodsKey)
        log.info("\(self.displays[index].name, privacy: .public): \(control.rawValue, privacy: .public) chosen")
    }

    func requestKeysAccess() {
        keys.requestAccess()
    }

    /// Called when the panel opens: Accessibility trust may have been granted or revoked in System Settings.
    func refreshTrust() {
        keys.refreshTrust()
    }

    /// Called when the panel opens: the built-in display may have been changed by its own keys.
    func refreshNative() {
        for index in displays.indices where displays[index].control == .native {
            if let value = NativeBrightness.brightness(displays[index].id),
                abs(displays[index].brightness - value) > 0.0001
            {
                displays[index].brightness = value
            }
        }
    }

    private func apply(_ row: DisplayRow, at value: Double) {
        switch row.control {
        case .native: NativeBrightness.setBrightness(value, for: row.id)
        case .ddc: ddc[row.id]?.setBrightness(value)
        case .software: dimmer.setBrightness(value, for: row.id)
        }
    }

    // MARK: - Fades

    private struct Fade {
        let from: Double
        let to: Double
        let start: Date

        func level(at date: Date) -> Double {
            BrightnessFade.level(from: from, to: to, elapsed: date.timeIntervalSince(start)).value
        }
    }

    /// One timer for every display, running only while a fade is.
    private func startFading() {
        guard fadeTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.stepFades() }
        }
        RunLoop.main.add(timer, forMode: .common)
        fadeTimer = timer
    }

    private func stopFadingIfIdle() {
        guard fades.isEmpty else { return }
        fadeTimer?.invalidate()
        fadeTimer = nil
    }

    private func stepFades() {
        let now = Date.now
        for (id, fade) in fades {
            guard let row = displays.first(where: { $0.id == id }) else {
                fades[id] = nil
                continue
            }
            let step = BrightnessFade.level(from: fade.from, to: fade.to, elapsed: now.timeIntervalSince(fade.start))
            apply(row, at: step.value)
            if step.done { fades[id] = nil }
        }
        stopFadingIfIdle()
    }

    // MARK: - Keys

    private func handleKey(up: Bool, fine: Bool) -> Bool {
        let pointer = NSEvent.mouseLocation
        let screens = NSScreen.screens
        guard let screenIndex = ScreenLocator.index(of: pointer, in: screens.map(\.frame)),
            let id = Self.displayID(of: screens[screenIndex]),
            let row = displays.first(where: { $0.id == id })
        else { return false }
        // macOS sets the built-in display itself, with its own overlay.
        if row.isBuiltin { return false }
        // From the target, not the level mid-fade: quick presses each count a full step.
        let value = BrightnessStep.next(row.brightness, up: up, fine: fine)
        setBrightness(value, for: id, fade: true)
        hud.show(on: screens[screenIndex], name: row.name, value: value)
        return true
    }

    // MARK: - Displays

    private func displaysChanged() {
        refreshDisplays(applyGamma: false)
        dimmer.reapplyAll()
        // macOS may reset the gamma tables once more after the notification.
        reapplyTask?.cancel()
        reapplyTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            self?.dimmer.reapplyAll()
        }
    }

    private func refreshDisplays(applyGamma: Bool = true) {
        let screens = NSScreen.screens.compactMap { screen in Self.displayID(of: screen).map { ($0, screen) } }
        let canChangeNative = Dictionary(uniqueKeysWithValues: screens.map { ($0.0, NativeBrightness.canChange($0.0)) })
        let external = screens.map(\.0).filter { CGDisplayIsBuiltin($0) == 0 && canChangeNative[$0] != true }
        ddc = DDCDiscovery.displays(for: external)

        // Two displays of one model can share vendor, model and serial (cheap displays repeat a serial):
        // each then also gets the UUID macOS keeps for it, so it has its own settings.
        let bases = screens.map { Self.baseKey($0.0) }
        var baseCounts: [String: Int] = [:]
        for base in bases { baseCounts[base, default: 0] += 1 }
        storageKeys = [:]
        for ((id, _), base) in zip(screens, bases) {
            storageKeys[id] = (baseCounts[base] ?? 0) > 1 ? Self.uuidKey(id, base: base) : base
        }

        var rows: [DisplayRow] = []
        var softwareIDs = Set<CGDirectDisplayID>()
        var connectedIDs = Set<CGDirectDisplayID>()
        for (id, screen) in screens {
            connectedIDs.insert(id)
            let key = storageKey(id)
            // A display told apart from its twin starts from the settings they used to share.
            let base = Self.baseKey(id)
            let hasDDC = ddc[id] != nil
            let control: DisplayRow.Control
            if canChangeNative[id] == true {
                control = .native
            } else if hasDDC, (methods[key] ?? methods[base]) == DisplayRow.Control.ddc.rawValue {
                control = .ddc
            } else {
                control = .software
            }
            let previous = displays.first { $0.id == id }
            let stored = saved[key] ?? saved[base]
            var row = DisplayRow(
                id: id, name: screen.localizedName, isBuiltin: CGDisplayIsBuiltin(id) != 0, control: control,
                hasDDC: hasDDC, brightness: previous?.brightness ?? stored ?? 1,
                // Software dimming starts from the picture as it is (100 %); DDC never says its value.
                isKnown: previous?.isKnown ?? (stored != nil || control == .software))
            if control == .native, let value = NativeBrightness.brightness(id) {
                row.brightness = value
                row.isKnown = true
            }
            if control == .software {
                softwareIDs.insert(id)
                if row.brightness < 1 { dimmer.setBrightness(row.brightness, for: id, apply: applyGamma) }
            }
            rows.append(row)
        }
        dimmer.prune(keeping: softwareIDs)
        fades = fades.filter { connectedIDs.contains($0.key) }
        stopFadingIfIdle()
        // Built-in first, then left to right as the displays are arranged.
        rows.sort { a, b in
            if a.isBuiltin != b.isBuiltin { return a.isBuiltin }
            return CGDisplayBounds(a.id).minX < CGDisplayBounds(b.id).minX
        }
        if rows != displays { displays = rows }
        // Disable the global keyboard event tap when only the built-in display is connected.
        keys.setActive(rows.contains { !$0.isBuiltin })
        log.info(
            "displays: \(rows.map { "\($0.name) #\($0.id) [\($0.control.rawValue)] \(self.ddc[$0.id]?.token ?? "no DDC")" }.joined(separator: ", "), privacy: .public)"
        )
    }

    /// Coalesces rapid slider drags and repeated brightness key presses into one UserDefaults write.
    private func scheduleSaveBrightness() {
        savedDirty = true
        saveTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushSaved() }
        }
        timer.tolerance = 0.1
        saveTimer = timer
    }

    private func flushSaved() {
        saveTimer?.invalidate()
        saveTimer = nil
        guard savedDirty else { return }
        savedDirty = false
        UserDefaults.standard.set(saved, forKey: Self.savedKey)
    }

    private static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    private func storageKey(_ id: CGDirectDisplayID) -> String {
        storageKeys[id] ?? Self.baseKey(id)
    }

    /// Display IDs can change between connections: settings are saved by vendor, model and serial.
    private static func baseKey(_ id: CGDirectDisplayID) -> String {
        "\(CGDisplayVendorNumber(id))-\(CGDisplayModelNumber(id))-\(CGDisplaySerialNumber(id))"
    }

    private static func uuidKey(_ id: CGDirectDisplayID, base: String) -> String {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return "\(base)-\(id)" }
        return "\(base)-\(CFUUIDCreateString(nil, uuid) as String)"
    }
}
