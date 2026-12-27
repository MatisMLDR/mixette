import AppKit
import Darwin

/// The app a sound belongs to: what one row of the mixer shows and what its setting is saved under.
struct AppIdentity: Hashable, Sendable {
    enum Kind: Sendable {
        case app, simulator, system
    }

    /// Saved-setting key: the app's bundle ID, `sim:<UDID>`, or `proc:<path>` for a daemon.
    let key: String
    let name: String
    let kind: Kind
    /// Bundle whose icon the row shows.
    let iconPath: String?
    /// Simulator only: the iOS app making the sound.
    let detail: String?
}

/// Finds the app behind a Core Audio process.
///
/// - A simulator's processes descend from its `launchd_sim`: grouped by simulator, named from `device.plist`.
/// - Others go to the first `.app` in their path (Chrome for its Helpers), else to the app of their
///   responsible process (Safari for `com.apple.WebKit.GPU`).
@MainActor final class IdentityResolver {
    private struct BundleMetadata {
        let key: String
        let name: String
    }

    private var cache: [pid_t: AppIdentity] = [:]
    /// Cached `launchd_sim` PID → simulator identity so sibling simulator processes avoid `KERN_PROCARGS2`.
    private var launchdSims: [pid_t: (udid: String, name: String)] = [:]
    /// Cached `.app` bundle metadata so helper processes (Chrome, Safari, Electron) skip repeated Info.plist reads.
    private var appMetadata: [String: BundleMetadata] = [:]
    private var simulatorNames: [String: String] = [:]
    private let ownPID = getpid()
    private var foundSimulatorAppPath: String?

    /// For the simulators' icon: Simulator.app up to Xcode 26, DeviceHub from Xcode 27. Both live
    /// inside Xcode, where Launch Services has often not registered them: the running app is asked
    /// first, then Launch Services, then the usual place in Xcode.
    private var simulatorAppPath: String? {
        if let foundSimulatorAppPath { return foundSimulatorAppPath }
        let bundleIDs = ["com.apple.iphonesimulator", "com.apple.dt.Devices"]
        let inXcode = ["Contents/Developer/Applications/Simulator.app", "Contents/Applications/DeviceHub.app"]
            .map { "/Applications/Xcode.app/" + $0 }
        let path = bundleIDs.lazy.compactMap { bundleID in
            NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.bundleURL?.path
                ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)?.path
        }.first ?? inXcode.first { FileManager.default.fileExists(atPath: $0) }
        foundSimulatorAppPath = path
        return path
    }

    private static let systemNames = [
        "systemsoundserverd": String(localized: "System Sounds"),
        "com.apple.CoreSimulator.SimAudioProcessorServices.SimAudioProcessorService": String(localized: "iOS Simulators"),
    ]

    /// Nil for Mixette itself: its own output is the re-rendered audio of the apps it controls.
    func identity(pid: pid_t, bundleID: String?) -> AppIdentity? {
        guard pid != ownPID else { return nil }
        if let cached = cache[pid] { return cached }
        let identity = resolve(pid: pid, bundleID: bundleID)
        cache[pid] = identity
        return identity
    }

    /// Forgets dead processes, so a reused PID is resolved again.
    func prune(alive: Set<pid_t>) {
        cache = cache.filter { alive.contains($0.key) }
        if !launchdSims.isEmpty {
            launchdSims = launchdSims.filter { pid, _ in
                LibProc.bsdInfo(of: pid)?.name == "launchd_sim"
            }
        }
    }

    private func resolve(pid: pid_t, bundleID: String?) -> AppIdentity {
        let path = LibProc.path(of: pid)
        if let simulator = simulator(of: pid) {
            return AppIdentity(
                key: "sim:\(simulator.udid)", name: simulator.name, kind: .simulator,
                iconPath: simulatorAppPath, detail: ProcessPaths.simulatorAppName(path: path))
        }
        // Own path first: a program run from a terminal is "responsible" to the terminal.
        if let app = ProcessPaths.outermostApp(in: path) {
            return appIdentity(for: app)
        }
        if let responsible = Responsibility.pid(for: pid),
            let app = ProcessPaths.outermostApp(in: LibProc.path(of: responsible))
        {
            return appIdentity(for: app)
        }
        let executable = (path as NSString).lastPathComponent
        let name = Self.systemNames[bundleID ?? ""] ?? Self.systemNames[executable] ?? (executable.isEmpty ? "PID \(pid)" : executable)
        return AppIdentity(
            key: bundleID ?? "proc:\(path.isEmpty ? String(pid) : path)", name: name, kind: .system,
            iconPath: nil, detail: nil)
    }

    private func appIdentity(for app: String) -> AppIdentity {
        let metadata: BundleMetadata
        if let cached = appMetadata[app] {
            metadata = cached
        } else {
            let bundle = Bundle(path: app)
            metadata = BundleMetadata(key: bundle?.bundleIdentifier ?? app, name: Self.displayName(app: app))
            appMetadata[app] = metadata
        }
        return AppIdentity(key: metadata.key, name: metadata.name, kind: .app, iconPath: app, detail: nil)
    }

    private static func displayName(app: String) -> String {
        let name = FileManager.default.displayName(atPath: app)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }

    private func simulator(of pid: pid_t) -> (udid: String, name: String)? {
        var current = pid
        for _ in 0..<8 {
            if let cached = launchdSims[current] { return cached }
            guard let info = LibProc.bsdInfo(of: current) else { return nil }
            if info.name == "launchd_sim" {
                guard let directory = ProcessPaths.simulatorDeviceDirectory(arguments: LibProc.arguments(of: current))
                else { return nil }
                let udid = (directory as NSString).lastPathComponent
                let result = (udid, simulatorName(udid: udid, directory: directory))
                launchdSims[current] = result
                return result
            }
            guard info.parent > 1 else { return nil }
            current = info.parent
        }
        return nil
    }

    private func simulatorName(udid: String, directory: String) -> String {
        if let cached = simulatorNames[udid] { return cached }
        let plist = NSDictionary(contentsOfFile: (directory as NSString).appendingPathComponent("device.plist"))
        guard let name = plist?["name"] as? String else { return String(localized: "Simulator \(String(udid.prefix(8)))") }
        simulatorNames[udid] = name
        return name
    }
}

/// `responsibility_get_pid_responsible_for_pid` (libsystem, not in the SDK headers): the process
/// macOS holds responsible for another one, e.g. Safari for its WebKit GPU process.
nonisolated enum Responsibility {
    private typealias Function = @convention(c) (pid_t) -> pid_t

    private static let function: Function? = {
        guard let symbol = dlsym(dlopen(nil, RTLD_NOW), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: Function.self)
    }()

    static func pid(for pid: pid_t) -> pid_t? {
        guard let function else { return nil }
        let responsible = function(pid)
        return responsible > 0 && responsible != pid ? responsible : nil
    }
}

/// App icons rendered once at row size (22 pt @ 2x) and bounded in memory, instead of retaining
/// multi-megabyte 1024×1024 `.icns` bitmap sets for every app ever seen.
@MainActor enum IconCache {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 64
        return cache
    }()

    private static let pointSize = NSSize(width: 22, height: 22)

    static func icon(for path: String) -> NSImage {
        let key = path as NSString
        if let icon = cache.object(forKey: key) { return icon }
        let raw = NSWorkspace.shared.icon(forFile: path)
        let small = downsample(raw)
        cache.setObject(small, forKey: key)
        return small
    }

    private static func downsample(_ source: NSImage) -> NSImage {
        let pixels = 44  // 22 pt @ 2x Retina
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else {
            source.size = pointSize
            return source
        }
        rep.size = pointSize
        NSGraphicsContext.saveGraphicsState()
        if let context = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = context
            context.imageInterpolation = .high
            source.draw(
                in: NSRect(origin: .zero, size: pointSize), from: .zero, operation: .copy, fraction: 1)
        }
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: pointSize)
        image.addRepresentation(rep)
        return image
    }
}
