import CoreAudio
import Darwin
import Synchronization

/// The IOProc's work: copy the tap's stream to the output device at a gain.
///
/// Runs on Core Audio's real-time thread: no locks, no allocation. The gain is shared through
/// atomics, and each buffer ramps from the previous gain to the new one so a slider move never clicks.
nonisolated final class TapRenderer: Sendable {
    private let target: Atomic<UInt32>
    /// Written only by the IO thread; atomic so the class stays Sendable.
    private let current: Atomic<UInt32>
    private let inputPeak = Atomic<UInt32>(0)
    private let outputPeak = Atomic<UInt32>(0)
    private let renderedBuffers = Atomic<Int>(0)

    init(gain: Float) {
        target = Atomic(gain.bitPattern)
        current = Atomic(gain.bitPattern)
    }

    var gain: Float { Float(bitPattern: target.load(ordering: .relaxed)) }

    func setGain(_ gain: Float) {
        target.store(min(max(gain, 0), 1).bitPattern, ordering: .relaxed)
    }

    /// Highest sample levels since the last call, and how many buffers were rendered in total (for the log).
    func takeLevels() -> (input: Float, output: Float, buffers: Int) {
        (
            Float(bitPattern: inputPeak.exchange(0, ordering: .relaxed)),
            Float(bitPattern: outputPeak.exchange(0, ordering: .relaxed)),
            renderedBuffers.load(ordering: .relaxed)
        )
    }

    /// The aggregate device lists the output device's own input streams first and the tap's stream
    /// last, so the tap is the last input buffer. Output channels beyond the tap's are left silent;
    /// a mono tap feeds both channels of a stereo output.
    func render(input: UnsafePointer<AudioBufferList>, output: UnsafeMutablePointer<AudioBufferList>) {
        let outputs = UnsafeMutableAudioBufferListPointer(output)
        for buffer in outputs {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
        let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let tap = inputs.last, let source = tap.mData?.assumingMemoryBound(to: Float.self),
            tap.mNumberChannels > 0
        else { return }
        let sourceChannels = Int(tap.mNumberChannels)
        let frames = Int(tap.mDataByteSize) / (MemoryLayout<Float>.size * sourceChannels)
        guard frames > 0 else { return }

        let start = Float(bitPattern: current.load(ordering: .relaxed))
        let end = Float(bitPattern: target.load(ordering: .relaxed))
        current.store(end.bitPattern, ordering: .relaxed)
        let step = (end - start) / Float(frames)

        var peakIn: Float = 0
        var peakOut: Float = 0
        var firstChannel = 0
        for buffer in outputs {
            let channels = Int(buffer.mNumberChannels)
            defer { firstChannel += channels }
            guard channels > 0, let destination = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let count = min(frames, Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels))
            for channel in 0..<channels {
                let outputChannel = firstChannel + channel
                let sourceChannel: Int
                if outputChannel < sourceChannels {
                    sourceChannel = outputChannel
                } else if sourceChannels == 1, outputChannel < 2 {
                    sourceChannel = 0
                } else {
                    continue
                }
                var gain = start
                for frame in 0..<count {
                    gain += step
                    let sample = source[frame * sourceChannels + sourceChannel]
                    let rendered = sample * gain
                    destination[frame * channels + channel] = rendered
                    peakIn = max(peakIn, abs(sample))
                    peakOut = max(peakOut, abs(rendered))
                }
            }
        }
        Self.raise(inputPeak, to: peakIn)
        Self.raise(outputPeak, to: peakOut)
        renderedBuffers.add(1, ordering: .relaxed)
    }

    private static func raise(_ peak: borrowing Atomic<UInt32>, to value: Float) {
        var stored = peak.load(ordering: .relaxed)
        while value > Float(bitPattern: stored) {
            let (exchanged, original) = peak.weakCompareExchange(
                expected: stored, desired: value.bitPattern, ordering: .relaxed)
            if exchanged { return }
            stored = original
        }
    }
}
