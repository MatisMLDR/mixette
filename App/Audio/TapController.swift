import CoreAudio
import Foundation
import os

/// Keeps one `AppTap` per playing app whose volume is below 100 % or muted, on the current default output.
///
/// When an app stops playing, its IOProc stays running briefly (to cover track changes and seeks),
/// is stopped after `suspendDelay` (zero audio CPU, instant resume), and is destroyed after `evictDelay`.
@MainActor final class TapController {
    struct Request: Equatable {
        let name: String
        let processes: [AudioObjectID]
        let gain: Float
        let isPlaying: Bool
    }

    private struct Entry {
        let tap: AppTap
        var name: String
        var idleSince: Date?
    }

    /// Grace window before stopping a silent app's IOProc.
    private static let suspendDelay: TimeInterval = 3
    /// Silence duration after which a stopped tap is destroyed completely.
    private static let evictDelay: TimeInterval = 60

    /// Called when the default output device changes: every tap must be rebuilt on the new device.
    var onOutputChange: (() -> Void)?
    /// Apps whose tap could not be created, with the reason.
    private(set) var failures: [String: String] = [:]

    private var entries: [String: Entry] = [:]
    /// A request that failed is not retried until its processes, output device, or request presence change.
    private var failedRequests: [String: (processes: [AudioObjectID], outputUID: String)] = [:]
    private var outputListener: PropertyListener?
    private var levelTimer: Timer?
    private var idleTimer: Timer?
    private let log = Logger(subsystem: "app.matis.mixette", category: "tap")

    init() {
        outputListener = PropertyListener(AudioObjects.system, kAudioHardwarePropertyDefaultOutputDevice) {
            [weak self] in
            self?.log.info("default output changed")
            self?.onOutputChange?()
        }
    }

    var activeKeys: Set<String> { Set(entries.keys) }

    func apply(_ requests: [String: Request]) {
        let now = Date()
        let needsOutput = !entries.isEmpty || requests.values.contains(where: \.isPlaying)
        let output = needsOutput ? AudioObjects.defaultOutputDevice() : nil
        let outputUID = output.flatMap(AudioObjects.deviceUID)

        for key in Array(entries.keys) {
            guard var entry = entries[key] else { continue }
            guard let request = requests[key], request.processes == entry.tap.processes,
                entry.tap.outputUID == outputUID
            else {
                removeEntry(for: key, reason: "removed")
                continue
            }
            entry.name = request.name
            entry.tap.renderer.setGain(request.gain)
            if request.isPlaying {
                entry.idleSince = nil
                if !entry.tap.isRunning {
                    do {
                        try entry.tap.start()
                        log.info("tap \(request.name, privacy: .public) resumed")
                    } catch {
                        // The suspended aggregate went stale: destroy so the loop below rebuilds it.
                        removeEntry(for: key, reason: "rebuilding after resume error")
                        continue
                    }
                }
            } else if entry.idleSince == nil {
                entry.idleSince = now
            }
            entries[key] = entry
        }

        // Clear failure records when a request disappears (e.g. app reset to 100 % or quit),
        // so lowering the volume again retries cleanly.
        failures = failures.filter { requests[$0.key] != nil }
        failedRequests = failedRequests.filter { requests[$0.key] != nil }

        if let output, let outputUID {
            for (key, request) in requests where entries[key] == nil && request.isPlaying {
                if let failed = failedRequests[key], failed.processes == request.processes,
                    failed.outputUID == outputUID
                {
                    continue
                }
                do {
                    let tap = try AppTap(
                        name: request.name, processes: request.processes, output: output, outputUID: outputUID,
                        gain: request.gain)
                    entries[key] = Entry(tap: tap, name: request.name, idleSince: nil)
                    failures[key] = nil
                    failedRequests[key] = nil
                    log.info(
                        "tap \(request.name, privacy: .public): \(request.processes.count) process(es), gain \(request.gain), \(tap.layout, privacy: .public)"
                    )
                } catch {
                    failures[key] = "\(error)"
                    failedRequests[key] = (request.processes, outputUID)
                    log.error(
                        "tap \(request.name, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                }
            }
        }

        syncTimers(now: now)
    }

    /// Fast path while a slider moves: no rebuild, only the atomic gain. False if the app has no tap yet.
    func setGain(_ gain: Float, for key: String) -> Bool {
        guard let entry = entries[key] else { return false }
        entry.tap.renderer.setGain(gain)
        return true
    }

    func removeAll() {
        for entry in entries.values { entry.tap.invalidate() }
        entries = [:]
        failures = [:]
        failedRequests = [:]
        levelTimer?.invalidate()
        levelTimer = nil
        idleTimer?.invalidate()
        idleTimer = nil
    }

    private func removeEntry(for key: String, reason: String) {
        guard let entry = entries.removeValue(forKey: key) else { return }
        log.info("tap \(entry.name, privacy: .public) \(reason, privacy: .public)")
        entry.tap.invalidate()
    }

    private func processIdleTaps() {
        let now = Date()
        for key in Array(entries.keys) {
            guard let entry = entries[key], let idleSince = entry.idleSince else { continue }
            let elapsed = now.timeIntervalSince(idleSince)
            if elapsed >= Self.evictDelay {
                removeEntry(for: key, reason: "evicted after silence")
            } else if elapsed >= Self.suspendDelay, entry.tap.isRunning {
                entry.tap.stop()
                log.info("tap \(entry.name, privacy: .public) suspended")
            }
        }
        syncTimers(now: now)
    }

    /// Keeps both timers off while idle: zero wakeups when no tap is running or pending idle transition.
    private func syncTimers(now: Date) {
        let hasRunning = entries.values.contains { $0.tap.isRunning }
        if hasRunning {
            if levelTimer == nil {
                // Levels in the log prove the gain is applied: `log stream --predicate 'subsystem == "app.matis.mixette"'`.
                let timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.logLevels() }
                }
                timer.tolerance = 1
                levelTimer = timer
            }
        } else {
            levelTimer?.invalidate()
            levelTimer = nil
        }

        var nextDelay: TimeInterval?
        for entry in entries.values {
            guard let idleSince = entry.idleSince else { continue }
            let target = entry.tap.isRunning ? Self.suspendDelay : Self.evictDelay
            let remaining = max(0.05, target - now.timeIntervalSince(idleSince))
            nextDelay = nextDelay.map { min($0, remaining) } ?? remaining
        }
        idleTimer?.invalidate()
        idleTimer = nil
        if let nextDelay {
            let timer = Timer.scheduledTimer(withTimeInterval: nextDelay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.processIdleTaps() }
            }
            timer.tolerance = min(0.5, nextDelay * 0.2)
            idleTimer = timer
        }
    }

    private func logLevels() {
        for entry in entries.values where entry.tap.isRunning {
            let levels = entry.tap.renderer.takeLevels()
            log.info(
                "tap \(entry.name, privacy: .public): gain \(entry.tap.renderer.gain), peak in \(levels.input), out \(levels.output), buffers \(levels.buffers)"
            )
        }
    }
}
