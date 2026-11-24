import CoreAudio
import Foundation

/// Thin wrappers over the AudioObject property API.
nonisolated enum AudioObjects {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(
        _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    /// A fixed-size property (UInt32, pid_t, AudioObjectID…), or `fallback` when it cannot be read.
    static func value<T: BitwiseCopyable>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, default fallback: T
    ) -> T {
        var address = address(selector, scope: scope)
        var value = fallback
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutableBytes(of: &value) { bytes in
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, bytes.baseAddress!)
        }
        return status == noErr ? value : fallback
    }

    static func objectIDs(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> [AudioObjectID] {
        var address = address(selector, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        let string = value.takeRetainedValue() as String
        return string.isEmpty ? nil : string
    }

    static func defaultOutputDevice() -> AudioObjectID? {
        let id = value(system, kAudioHardwarePropertyDefaultOutputDevice, default: AudioObjectID(kAudioObjectUnknown))
        return id == kAudioObjectUnknown ? nil : id
    }

    static func deviceUID(_ device: AudioObjectID) -> String? {
        string(device, kAudioDevicePropertyDeviceUID)
    }

    static func streams(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> [AudioObjectID] {
        objectIDs(device, kAudioDevicePropertyStreams, scope: scope)
    }

    static func virtualFormat(_ stream: AudioObjectID) -> AudioStreamBasicDescription? {
        let format = value(stream, kAudioStreamPropertyVirtualFormat, default: AudioStreamBasicDescription())
        return format.mFormatID == 0 ? nil : format
    }
}

extension AudioStreamBasicDescription {
    /// The only sample layout the renderer writes: 32-bit float, one buffer per stream.
    nonisolated var isFloat32Interleaved: Bool {
        mFormatID == kAudioFormatLinearPCM
            && mFormatFlags & kAudioFormatFlagIsFloat != 0
            && mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
            && mBitsPerChannel == 32
    }
}

/// A Core Audio property listener delivered on the main queue; `cancel()` removes it.
nonisolated final class PropertyListener: @unchecked Sendable {
    private let object: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let block: AudioObjectPropertyListenerBlock

    init?(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
        handler: @escaping @MainActor @Sendable () -> Void
    ) {
        self.object = object
        address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        block = { _, _ in MainActor.assumeIsolated { handler() } }
        guard AudioObjectAddPropertyListenerBlock(object, &address, .main, block) == noErr else { return nil }
    }

    func cancel() {
        AudioObjectRemovePropertyListenerBlock(object, &address, .main, block)
    }
}
