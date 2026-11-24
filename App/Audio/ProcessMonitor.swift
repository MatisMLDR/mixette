import CoreAudio
import Foundation

/// One Core Audio process object: a process that has opened audio at some point.
nonisolated struct AudioProcess: Hashable, Sendable {
    let objectID: AudioObjectID
    let pid: pid_t
    let bundleID: String?
    let isRunningOutput: Bool
}

/// Follows Core Audio's process objects and whether each one is playing right now.
@MainActor final class ProcessMonitor {
    var onChange: (() -> Void)?
    private(set) var processes: [AudioProcess] = []

    private var listListener: PropertyListener?
    private var stateListeners: [AudioObjectID: PropertyListener] = [:]
    /// PID and bundle ID never change for a process object: read once.
    private var identities: [AudioObjectID: (pid: pid_t, bundleID: String?)] = [:]
    private var refreshPending = false

    func start() {
        listListener = PropertyListener(AudioObjects.system, kAudioHardwarePropertyProcessObjectList) { [weak self] in
            self?.reloadList()
        }
        reloadList()
    }

    func stop() {
        listListener?.cancel()
        listListener = nil
        stateListeners.values.forEach { $0.cancel() }
        stateListeners = [:]
    }

    private func reloadList() {
        let ids = AudioObjects.objectIDs(AudioObjects.system, kAudioHardwarePropertyProcessObjectList)
        let current = Set(ids)
        for (id, listener) in stateListeners where !current.contains(id) {
            listener.cancel()
            stateListeners[id] = nil
            identities[id] = nil
        }
        for id in ids where stateListeners[id] == nil {
            // IsRunningOutput changes without notifying (macOS 26 and later): IsRunning and Devices do
            // notify on every start and stop, so any change of the process refreshes, which reads it.
            stateListeners[id] = PropertyListener(
                id, kAudioObjectPropertySelectorWildcard,
                scope: kAudioObjectPropertyScopeWildcard, element: kAudioObjectPropertyElementWildcard
            ) { [weak self] in
                self?.scheduleRefresh()
            }
            identities[id] = (
                AudioObjects.value(id, kAudioProcessPropertyPID, default: pid_t(-1)),
                AudioObjects.string(id, kAudioProcessPropertyBundleID)
            )
        }
        scheduleRefresh()
    }

    /// Several processes often start or stop together (a browser and its helpers): one refresh for all.
    private func scheduleRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            refreshPending = false
            refresh()
        }
    }

    private func refresh() {
        processes = identities.keys.sorted().compactMap { id in
            guard let identity = identities[id], identity.pid > 0 else { return nil }
            let running = AudioObjects.value(id, kAudioProcessPropertyIsRunningOutput, default: UInt32(0))
            return AudioProcess(
                objectID: id, pid: identity.pid, bundleID: identity.bundleID, isRunningOutput: running != 0)
        }
        onChange?()
    }
}
