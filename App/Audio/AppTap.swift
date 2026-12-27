import CoreAudio
import Foundation

nonisolated struct TapError: Error, CustomStringConvertible {
    let step: String
    let status: OSStatus

    var description: String { "\(step) (\(status))" }
}

/// Plays one app's audio at a gain instead of letting it reach the speakers directly.
///
/// A private process tap mutes the app while it is read; a private aggregate device made of the
/// output device plus that tap runs an IOProc that copies the tap to the output at the gain.
/// Private taps and aggregates belong to this process: if Mixette quits or crashes, macOS
/// destroys them and the app plays normally again.
nonisolated final class AppTap {
    let processes: [AudioObjectID]
    let outputUID: String
    let renderer: TapRenderer
    /// Logged once so a wrong stream layout shows up in Console.
    private(set) var layout = ""
    private(set) var isRunning = false

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?

    init(name: String, processes: [AudioObjectID], output: AudioObjectID, outputUID: String, gain: Float) throws {
        self.processes = processes
        self.outputUID = outputUID
        renderer = TapRenderer(gain: gain)
        do {
            try build(name: name, output: output)
        } catch {
            invalidate()
            throw error
        }
    }

    deinit { invalidate() }

    private func build(name: String, output: AudioObjectID) throws {
        let description = CATapDescription(stereoMixdownOfProcesses: processes)
        description.uuid = UUID()
        description.name = "Mixette \(name)"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        try check(AudioHardwareCreateProcessTap(description, &tapID), "AudioHardwareCreateProcessTap")

        let tapFormat = AudioObjects.value(tapID, kAudioTapPropertyFormat, default: AudioStreamBasicDescription())
        guard tapFormat.isFloat32Interleaved else { throw TapError(step: "tap format", status: OSStatus(tapFormat.mFormatID)) }

        let settings: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Mixette \(name)",
            kAudioAggregateDeviceUIDKey: "app.matis.mixette." + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]
            ],
        ]
        try check(
            AudioHardwareCreateAggregateDevice(settings as CFDictionary, &aggregateID), "AudioHardwareCreateAggregateDevice")

        // The renderer reads the tap as the last input buffer and writes Float32 to every output buffer.
        let inputs = AudioObjects.streams(aggregateID, scope: kAudioObjectPropertyScopeInput)
        let outputs = AudioObjects.streams(aggregateID, scope: kAudioObjectPropertyScopeOutput)
        let deviceInputs = AudioObjects.streams(output, scope: kAudioObjectPropertyScopeInput).count
        guard !outputs.isEmpty, outputs.allSatisfy({ AudioObjects.virtualFormat($0)?.isFloat32Interleaved == true })
        else { throw TapError(step: "output format", status: 0) }
        layout = "inputs \(inputs.count) (device \(deviceInputs)), outputs \(outputs.count), "
            + "tap \(tapFormat.mChannelsPerFrame) ch @ \(Int(tapFormat.mSampleRate)) Hz"

        let renderer = renderer
        try check(
            AudioDeviceCreateIOProcIDWithBlock(&ioProc, aggregateID, nil) { _, input, _, output, _ in
                renderer.render(input: input, output: output)
            }, "AudioDeviceCreateIOProcIDWithBlock")
        if inputs.count > 1, let ioProc {
            disableDeviceInputStreams(streamCount: inputs.count, ioProc: ioProc)
        }
        try start()
    }

    /// Starts the aggregate device's IOProc so the tap actively renders audio.
    func start() throws {
        guard !isRunning, aggregateID != kAudioObjectUnknown, let ioProc else { return }
        renderer.syncCurrentGain()
        try check(AudioDeviceStart(aggregateID, ioProc), "AudioDeviceStart")
        isRunning = true
    }

    /// Stops the aggregate device's IOProc while the app is silent so it consumes zero audio CPU.
    func stop() {
        guard isRunning, aggregateID != kAudioObjectUnknown, let ioProc else { return }
        AudioDeviceStop(aggregateID, ioProc)
        isRunning = false
    }

    /// Disables the output device's own microphone streams on duplex hardware (AirPods, USB headsets)
    /// so only the process tap stream (the last input) is active. Best-effort: ignored if unsupported.
    private func disableDeviceInputStreams(streamCount: Int, ioProc: AudioDeviceIOProcID) {
        guard let flagsOffset = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn) else { return }
        let byteCount = flagsOffset + streamCount * MemoryLayout<UInt32>.stride
        let buffer = UnsafeMutableRawPointer.allocate(
            byteCount: byteCount, alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
        defer { buffer.deallocate() }
        buffer.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)
        let usage = buffer.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
        usage.pointee.mIOProc = unsafeBitCast(ioProc, to: UnsafeMutableRawPointer.self)
        usage.pointee.mNumberStreams = UInt32(streamCount)
        let flags = buffer.advanced(by: flagsOffset).assumingMemoryBound(to: UInt32.self)
        // Enable only the last input stream (the process tap).
        flags[streamCount - 1] = 1
        var address = AudioObjects.address(kAudioDevicePropertyIOProcStreamUsage, scope: kAudioObjectPropertyScopeInput)
        _ = AudioObjectSetPropertyData(aggregateID, &address, 0, nil, UInt32(byteCount), buffer)
    }

    func invalidate() {
        if aggregateID != kAudioObjectUnknown {
            if let ioProc {
                if isRunning { AudioDeviceStop(aggregateID, ioProc) }
                AudioDeviceDestroyIOProcID(aggregateID, ioProc)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
        }
        isRunning = false
        ioProc = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    private func check(_ status: OSStatus, _ step: String) throws {
        guard status == noErr else { throw TapError(step: step, status: status) }
    }
}
