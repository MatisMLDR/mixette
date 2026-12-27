import Foundation

/// Pure rules on process paths and timing, free of AppKit so `Tests/run.sh` can compile them alone.
nonisolated enum ProcessPaths {
    /// The first `.app` in a path: a helper belongs to the app that ships it.
    /// `/Applications/Google Chrome.app/Contents/Frameworks/…/Google Chrome Helper.app/Contents/MacOS/…`
    /// → `/Applications/Google Chrome.app`
    static func outermostApp(in path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        var prefix = ""
        for component in path.split(separator: "/") {
            prefix += "/" + component
            if component.hasSuffix(".app") { return prefix }
        }
        return nil
    }

    /// `launchd_sim …/Devices/<UDID>/data/var/run/launchd_bootstrap.plist` → `…/Devices/<UDID>`
    /// (from StatsApp's `SimulatorSampler`).
    static func simulatorDeviceDirectory(arguments: [String]) -> String? {
        for argument in arguments {
            guard let range = argument.range(of: "/data/var/run/") else { continue }
            let directory = String(argument[..<range.lowerBound])
            guard UUID(uuidString: (directory as NSString).lastPathComponent) != nil else { continue }
            return directory
        }
        return nil
    }

    /// An app installed in a simulator by Xcode or simctl; nil for iOS's own processes.
    static func simulatorAppName(path: String) -> String? {
        guard let range = path.range(of: "/data/Containers/Bundle/Application/") else { return nil }
        let component = path[range.upperBound...].split(separator: "/").first { $0.hasSuffix(".app") }
        return component.map { String($0.dropLast(4)) }
    }
}

/// Whether a row is shown, and how its status line reads.
nonisolated enum Recency: Equatable, Sendable {
    case playing
    /// Stopped playing this many seconds ago, within the recent window.
    case recent(TimeInterval)
    /// Silent for longer than the window.
    case idle

    static func of(isPlaying: Bool, lastOutput: Date?, now: Date, window: TimeInterval) -> Recency {
        if isPlaying { return .playing }
        guard let lastOutput else { return .idle }
        let elapsed = max(0, now.timeIntervalSince(lastOutput))
        return elapsed <= window ? .recent(elapsed) : .idle
    }

    var label: String {
        switch self {
        case .playing: return String(localized: "Playing")
        case .idle: return String(localized: "Silent")
        case .recent(let seconds):
            let minutes = Int(seconds / 60)
            return minutes < 1 ? String(localized: "Just now") : String(localized: "\(minutes) min ago")
        }
    }

    /// Whether two recency states render the exact same badge and status text in the UI.
    func displaysSame(as other: Recency) -> Bool {
        switch (self, other) {
        case (.playing, .playing), (.idle, .idle): return true
        case (.recent(let a), .recent(let b)): return Int(a / 60) == Int(b / 60)
        default: return false
        }
    }

    /// Seconds until this row's displayed label changes (next minute mark) or it expires past `window`.
    func nextTransitionDelay(window: TimeInterval) -> TimeInterval? {
        guard case .recent(let seconds) = self else { return nil }
        let nextMinute = Double(Int(seconds / 60) + 1) * 60
        let nextEvent = min(nextMinute, window)
        return max(0.05, nextEvent - seconds)
    }
}
