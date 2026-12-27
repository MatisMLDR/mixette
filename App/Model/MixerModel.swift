import AppKit
import CoreAudio
import Observation
import os

/// One app's saved volume. Saved under its `AppIdentity.key`, reapplied whenever the app plays again.
nonisolated struct AppSetting: Codable, Equatable, Sendable {
    var volume: Double = 1
    var muted = false

    /// At 100 % and not muted, the app is left alone: no tap, no added latency.
    var isDefault: Bool { volume >= 0.995 && !muted }
    var gain: Float { muted ? 0 : Float(volume) }
}

struct MixerRow: Identifiable, Equatable {
    let id: String
    var name: String
    var kind: AppIdentity.Kind
    var iconPath: String?
    /// Simulator: the iOS apps making sound.
    var detail: String?
    var recency: Recency
    var setting: AppSetting
    /// Why the volume cannot be applied, if it cannot.
    var failure: String?

    /// Ignores sub-minute jitter in `.recent(seconds)` so SwiftUI only diffs when visible state changes.
    static func == (lhs: MixerRow, rhs: MixerRow) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name && lhs.kind == rhs.kind && lhs.iconPath == rhs.iconPath
            && lhs.detail == rhs.detail && lhs.setting == rhs.setting && lhs.failure == rhs.failure
            && lhs.recency.displaysSame(as: rhs.recency)
    }
}

@Observable @MainActor final class MixerModel {
    /// How long an app that stopped playing stays listed.
    static let recentWindow: TimeInterval = 10 * 60

    private(set) var rows: [MixerRow] = []
    private(set) var permission = AudioCapturePermission.status()
    /// Stored separately so `MenuBarExtra` only re-renders when the mute state flips, not on every row update.
    private(set) var hasMutedRow = false

    private struct Group {
        var identity: AppIdentity
        var processes: [AudioObjectID] = []
        var isPlaying = false
        var details: [String] = []
    }

    @ObservationIgnored private let monitor = ProcessMonitor()
    @ObservationIgnored private let resolver = IdentityResolver()
    @ObservationIgnored private let taps = TapController()
    @ObservationIgnored private var groups: [String: Group] = [:]
    @ObservationIgnored private var lastOutput: [String: Date] = [:]
    @ObservationIgnored private var settings: [String: AppSetting]
    @ObservationIgnored private var requestingPermission = false
    @ObservationIgnored private var permissionPrompted = false
    @ObservationIgnored private var panelVisible = false
    @ObservationIgnored private var recencyTimer: Timer?
    @ObservationIgnored private var saveTimer: Timer?
    @ObservationIgnored private var settingsDirty = false
    @ObservationIgnored private static let settingsKey = "settings"
    @ObservationIgnored private var loggedPlaying: [String] = []
    @ObservationIgnored private let log = Logger(subsystem: "app.matis.mixette", category: "apps")

    init() {
        settings = Self.loadSettings()
        monitor.onChange = { [weak self] in self?.processesChanged() }
        taps.onOutputChange = { [weak self] in self?.reconcileTaps() }
        monitor.start()
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.flushSettings()
                self?.taps.removeAll()
            }
        }
    }

    // MARK: - Panel lifecycle

    /// Runs the recency timer only while the panel is open: zero idle wakeups while closed.
    func setPanelVisible(_ visible: Bool) {
        guard panelVisible != visible else { return }
        panelVisible = visible
        if visible {
            refreshPermission()
            rebuildRows()
        } else {
            recencyTimer?.invalidate()
            recencyTimer = nil
        }
    }

    // MARK: - Actions

    func setVolume(_ volume: Double, for key: String) {
        update(key) { $0.volume = min(max(volume, 0), 1) }
    }

    func toggleMute(_ key: String) {
        update(key) { $0.muted.toggle() }
    }

    func reset(_ key: String) {
        update(key) { $0 = AppSetting() }
    }

    /// Called when the panel opens or the user clicks Check Again: the grant may have changed in System Settings.
    func refreshPermission() {
        permissionPrompted = false
        let status = AudioCapturePermission.status()
        guard status != permission else { return }
        permission = status
        reconcileTaps()
    }

    func openPermissionSettings() {
        NSWorkspace.shared.open(AudioCapturePermission.settingsURL)
    }

    private func update(_ key: String, _ change: (inout AppSetting) -> Void) {
        var setting = settings[key] ?? AppSetting()
        let before = setting
        change(&setting)
        guard setting != before else { return }
        settings[key] = setting.isDefault ? nil : setting
        scheduleSaveSettings()
        if let index = rows.firstIndex(where: { $0.id == key }) {
            if rows[index].recency == .idle && setting.isDefault {
                rebuildRows()
            } else {
                rows[index].setting = setting
                updateHasMutedRow()
            }
        }
        // While a slider moves only the atomic gain changes; a tap is created or removed at the edges.
        if setting.isDefault || !taps.setGain(setting.gain, for: key) {
            reconcileTaps()
        }
    }

    // MARK: - Processes

    private func processesChanged() {
        let now = Date()
        var updated: [String: Group] = [:]
        for process in monitor.processes {
            guard let identity = resolver.identity(pid: process.pid, bundleID: process.bundleID) else { continue }
            var group = updated[identity.key] ?? Group(identity: identity)
            group.processes.append(process.objectID)
            if process.isRunningOutput {
                group.isPlaying = true
                if let detail = identity.detail, !group.details.contains(detail) { group.details.append(detail) }
            }
            updated[identity.key] = group
        }
        resolver.prune(alive: Set(monitor.processes.map(\.pid)))
        // An app that just went quiet starts its recent window now.
        for (key, group) in groups where group.isPlaying && updated[key]?.isPlaying != true {
            lastOutput[key] = now
        }
        // Prune expired timestamps so memory stays bounded over long uptimes.
        lastOutput = lastOutput.filter { key, date in
            updated[key]?.isPlaying == true || now.timeIntervalSince(date) <= Self.recentWindow
        }
        groups = updated
        let playing = groups.values.filter(\.isPlaying).map { "\($0.identity.name) [\($0.identity.key)]" }.sorted()
        if playing != loggedPlaying {
            loggedPlaying = playing
            log.info("playing: \(playing.joined(separator: ", "), privacy: .public)")
        }
        reconcileTaps()
        rebuildRows()
    }

    private func reconcileTaps() {
        var requests: [String: TapController.Request] = [:]
        for (key, group) in groups {
            guard let setting = settings[key], !setting.isDefault else { continue }
            requests[key] = .init(
                name: group.identity.name, processes: group.processes.sorted(), gain: setting.gain,
                isPlaying: group.isPlaying)
        }
        guard !requests.isEmpty else { return applyTaps([:]) }
        switch permission {
        case .authorized:
            applyTaps(requests)
        case .denied:
            applyTaps([:])
        case .unknown:
            applyTaps([:])
            requestPermission()
        }
    }

    private func applyTaps(_ requests: [String: TapController.Request]) {
        taps.apply(requests)
        let failures = taps.failures
        for index in rows.indices where rows[index].failure != failures[rows[index].id] {
            rows[index].failure = failures[rows[index].id]
        }
    }

    private func requestPermission() {
        guard !requestingPermission, !permissionPrompted else { return }
        requestingPermission = true
        permissionPrompted = true
        Task {
            _ = await AudioCapturePermission.request()
            requestingPermission = false
            permission = AudioCapturePermission.status()
            if permission == .authorized { reconcileTaps() }
        }
    }

    private func rebuildRows() {
        let now = Date()
        for (key, group) in groups where group.isPlaying { lastOutput[key] = now }
        let failures = taps.failures
        var rows: [MixerRow] = []
        for (key, group) in groups {
            let setting = settings[key] ?? AppSetting()
            let recency = Recency.of(
                isPlaying: group.isPlaying, lastOutput: lastOutput[key], now: now, window: Self.recentWindow)
            // A silent app stays listed while its volume is changed, so a mute is never hidden.
            if recency == .idle && setting.isDefault { continue }
            rows.append(MixerRow(
                id: key, name: group.identity.name, kind: group.identity.kind, iconPath: group.identity.iconPath,
                detail: group.details.isEmpty ? nil : group.details.joined(separator: ", "),
                recency: recency, setting: setting, failure: failures[key]))
        }
        rows.sort(by: Self.order)
        if rows != self.rows { self.rows = rows }
        updateHasMutedRow()
        scheduleRecencyTimer(for: rows)
    }

    private func updateHasMutedRow() {
        let muted = rows.contains { $0.setting.muted }
        if muted != hasMutedRow { hasMutedRow = muted }
    }

    /// Schedules a single one-shot timer for the next visible label change or expiry while the panel is open.
    private func scheduleRecencyTimer(for currentRows: [MixerRow]) {
        recencyTimer?.invalidate()
        recencyTimer = nil
        guard panelVisible else { return }
        let nextDelay = currentRows.compactMap { $0.recency.nextTransitionDelay(window: Self.recentWindow) }.min()
        guard let nextDelay else { return }
        // Fire slightly past the boundary so `Date()` has cleanly crossed it.
        let delay = nextDelay + 0.05
        let timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuildRows() }
        }
        timer.tolerance = min(1, delay * 0.1)
        recencyTimer = timer
    }

    /// Playing apps first, then the most recent; by name within each.
    private static func order(_ a: MixerRow, _ b: MixerRow) -> Bool {
        func rank(_ row: MixerRow) -> (Int, TimeInterval) {
            switch row.recency {
            case .playing: return (0, 0)
            case .recent(let seconds): return (1, seconds)
            case .idle: return (2, 0)
            }
        }
        let (ra, rb) = (rank(a), rank(b))
        if ra.0 != rb.0 { return ra.0 < rb.0 }
        if ra.0 == 1, ra.1 != rb.1 { return ra.1 < rb.1 }
        return a.name.localizedStandardCompare(b.name) == .orderedAscending
    }

    // MARK: - Storage

    private static func loadSettings() -> [String: AppSetting] {
        guard let data = UserDefaults.standard.data(forKey: settingsKey),
            let settings = try? JSONDecoder().decode([String: AppSetting].self, from: data)
        else { return [:] }
        return settings
    }

    /// Coalesces rapid slider updates into a single UserDefaults write.
    private func scheduleSaveSettings() {
        settingsDirty = true
        saveTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushSettings() }
        }
        timer.tolerance = 0.1
        saveTimer = timer
    }

    private func flushSettings() {
        saveTimer?.invalidate()
        saveTimer = nil
        guard settingsDirty else { return }
        settingsDirty = false
        guard let data = try? JSONEncoder().encode(settings) else { return }
        UserDefaults.standard.set(data, forKey: Self.settingsKey)
    }
}
