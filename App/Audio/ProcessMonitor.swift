import CoreAudio
import Darwin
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

    private struct Entry {
        let pid: pid_t
        let bundleID: String?
        var isRunningOutput: Bool
    }

    private let ownPID = getpid()
    private var listListener: PropertyListener?
    private var stateListeners: [AudioObjectID: PropertyListener] = [:]
    /// PID, bundle ID, and cached output state per Core Audio process object.
    private var entries: [AudioObjectID: Entry] = [:]
    /// Process objects whose properties changed since the last refresh (queried selectively).
    private var dirtyIDs: Set<AudioObjectID> = []
    private var listChanged = false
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
        entries = [:]
        dirtyIDs = []
        listChanged = false
        processes = []
    }

    private func reloadList() {
        let ids = AudioObjects.objectIDs(AudioObjects.system, kAudioHardwarePropertyProcessObjectList)
        let current = Set(ids)
        for id in Array(stateListeners.keys) where !current.contains(id) {
            stateListeners.removeValue(forKey: id)?.cancel()
        }
        for id in Array(entries.keys) where !current.contains(id) {
            entries[id] = nil
            dirtyIDs.remove(id)
        }
        for id in ids where entries[id] == nil {
            let pid = AudioObjects.value(id, kAudioProcessPropertyPID, default: pid_t(-1))
            // Ignore Mixette's own audio client (aggregate devices) and invalid objects.
            guard pid > 0, pid != ownPID else { continue }
            let bundleID = AudioObjects.string(id, kAudioProcessPropertyBundleID)
            let running = AudioObjects.value(id, kAudioProcessPropertyIsRunningOutput, default: UInt32(0)) != 0
            entries[id] = Entry(pid: pid, bundleID: bundleID, isRunningOutput: running)
            // IsRunningOutput changes without notifying (macOS 26 and later): IsRunning and Devices do
            // notify on every start and stop, so any change of the process queries that object's state.
            stateListeners[id] = PropertyListener(
                id, kAudioObjectPropertySelectorWildcard,
                scope: kAudioObjectPropertyScopeWildcard, element: kAudioObjectPropertyElementWildcard
            ) { [weak self] in
                self?.scheduleRefresh(for: id)
            }
        }
        listChanged = true
        scheduleRefresh()
    }

    private func scheduleRefresh(for id: AudioObjectID) {
        dirtyIDs.insert(id)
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
        let idsToCheck = dirtyIDs
        dirtyIDs.removeAll(keepingCapacity: true)
        var changed = listChanged
        listChanged = false

        for id in idsToCheck {
            guard var entry = entries[id] else { continue }
            let running = AudioObjects.value(id, kAudioProcessPropertyIsRunningOutput, default: UInt32(0)) != 0
            if running != entry.isRunningOutput {
                entry.isRunningOutput = running
                entries[id] = entry
                changed = true
            }
        }

        guard changed else { return }
        let updated = entries.keys.sorted().compactMap { id -> AudioProcess? in
            guard let entry = entries[id] else { return nil }
            return AudioProcess(
                objectID: id, pid: entry.pid, bundleID: entry.bundleID, isRunningOutput: entry.isRunningOutput)
        }
        guard updated != processes else { return }
        processes = updated
        onChange?()
    }
}
