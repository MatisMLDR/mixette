import CoreAudio
import Foundation
import os

/// Keeps one `AppTap` per app whose volume is below 100 % or muted, on the current default output.
@MainActor final class TapController {
    struct Request: Equatable {
        let name: String
        let processes: [AudioObjectID]
        let gain: Float
    }

    /// Called when the default output device changes: every tap must be rebuilt on the new device.
    var onOutputChange: (() -> Void)?
    /// Apps whose tap could not be created, with the reason.
    private(set) var failures: [String: String] = [:]

    private var taps: [String: AppTap] = [:]
    private var names: [String: String] = [:]
    /// A request that failed is not retried until its processes or the output device change.
    private var failedRequests: [String: (processes: [AudioObjectID], outputUID: String)] = [:]
    private var outputListener: PropertyListener?
    private var levelTimer: Timer?
    private let log = Logger(subsystem: "app.matis.mixette", category: "tap")

    init() {
        outputListener = PropertyListener(AudioObjects.system, kAudioHardwarePropertyDefaultOutputDevice) {
            [weak self] in
            self?.log.info("default output changed")
            self?.onOutputChange?()
        }
        // Levels in the log prove the gain is applied: `log stream --predicate 'subsystem == "app.matis.mixette"'`.
        levelTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.logLevels() }
        }
    }

    var activeKeys: Set<String> { Set(taps.keys) }

    func apply(_ requests: [String: Request]) {
        let output = AudioObjects.defaultOutputDevice()
        let outputUID = output.flatMap(AudioObjects.deviceUID)
        for (key, tap) in taps {
            guard let request = requests[key], request.processes == tap.processes, tap.outputUID == outputUID else {
                log.info("tap \(self.names[key] ?? key, privacy: .public) removed")
                taps[key] = nil
                continue
            }
            tap.renderer.setGain(request.gain)
        }
        failures = failures.filter { requests[$0.key] != nil }
        guard let output, let outputUID else { return }

        for (key, request) in requests where taps[key] == nil {
            if let failed = failedRequests[key], failed.processes == request.processes, failed.outputUID == outputUID {
                continue
            }
            do {
                let tap = try AppTap(
                    name: request.name, processes: request.processes, output: output, outputUID: outputUID,
                    gain: request.gain)
                taps[key] = tap
                names[key] = request.name
                failures[key] = nil
                failedRequests[key] = nil
                log.info(
                    "tap \(request.name, privacy: .public): \(request.processes.count) process(es), gain \(request.gain), \(tap.layout, privacy: .public)"
                )
            } catch {
                failures[key] = "\(error)"
                failedRequests[key] = (request.processes, outputUID)
                log.error("tap \(request.name, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// Fast path while a slider moves: no rebuild, only the atomic gain. False if the app has no tap yet.
    func setGain(_ gain: Float, for key: String) -> Bool {
        guard let tap = taps[key] else { return false }
        tap.renderer.setGain(gain)
        return true
    }

    func removeAll() {
        taps = [:]
    }

    private func logLevels() {
        for (key, tap) in taps {
            let levels = tap.renderer.takeLevels()
            log.info(
                "tap \(self.names[key] ?? key, privacy: .public): gain \(tap.renderer.gain), peak in \(levels.input), out \(levels.output), buffers \(levels.buffers)"
            )
        }
    }
}
