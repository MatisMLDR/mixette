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
        let clamped = min(max(gain, 0), 1)
        target = Atomic(clamped.bitPattern)
        current = Atomic(clamped.bitPattern)
    }

    var gain: Float { Float(bitPattern: target.load(ordering: .relaxed)) }

    func setGain(_ gain: Float) {
        target.store(min(max(gain, 0), 1).bitPattern, ordering: .relaxed)
    }

    /// Snaps the internal ramp state to the current target while the IOProc is stopped.
    func syncCurrentGain() {
        current.store(target.load(ordering: .relaxed), ordering: .relaxed)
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
        let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let tap = inputs.last, let source = tap.mData?.assumingMemoryBound(to: Float.self),
            tap.mNumberChannels > 0
        else {
            Self.zeroAll(outputs)
            return
        }
        let sourceChannels = Int(tap.mNumberChannels)
        let frames = Int(tap.mDataByteSize) / (MemoryLayout<Float>.size * sourceChannels)
        guard frames > 0 else {
            Self.zeroAll(outputs)
            return
        }

        let start = Float(bitPattern: current.load(ordering: .relaxed))
        let end = Float(bitPattern: target.load(ordering: .relaxed))
        if start != end { current.store(end.bitPattern, ordering: .relaxed) }

        var peakIn: Float = 0
        var peakOut: Float = 0

        // Fast path: muted with no active ramp — output is pure silence, only scan input peak.
        if start == 0, end == 0 {
            Self.zeroAll(outputs)
            peakIn = Self.maxMagnitude(source, count: frames * sourceChannels)
            Self.raise(inputPeak, to: peakIn)
            renderedBuffers.add(1, ordering: .relaxed)
            return
        }

        // Fast path for the common case: first output buffer matches the tap's channel count
        // (e.g. stereo tap -> stereo output), avoiding redundant memset and strided loops.
        // Skip for mono tap feeding multiple mono output streams, where the second stream also gets channel 0.
        if let first = outputs.first,
            Int(first.mNumberChannels) == sourceChannels,
            sourceChannels > 1 || outputs.count == 1,
            let destination = first.mData?.assumingMemoryBound(to: Float.self)
        {
            let outputFrames = Int(first.mDataByteSize) / (MemoryLayout<Float>.size * sourceChannels)
            let count = min(frames, outputFrames)
            let sampleCount = count * sourceChannels
            if start == end {
                peakIn = Self.scaleContiguous(source: source, destination: destination, count: sampleCount, gain: start)
                peakOut = peakIn * start
            } else {
                let step = (end - start) / Float(frames)
                let peaks = Self.rampContiguous(
                    source: source, destination: destination, frames: count, channels: sourceChannels,
                    start: start, step: step)
                peakIn = peaks.input
                peakOut = peaks.output
            }
            if count < outputFrames {
                let tailBytes = (outputFrames - count) * sourceChannels * MemoryLayout<Float>.size
                memset(destination.advanced(by: sampleCount), 0, tailBytes)
            }
            for index in 1..<outputs.count {
                if let data = outputs[index].mData { memset(data, 0, Int(outputs[index].mDataByteSize)) }
            }
            Self.raise(inputPeak, to: peakIn)
            Self.raise(outputPeak, to: peakOut)
            renderedBuffers.add(1, ordering: .relaxed)
            return
        }

        // General path: channel-count mismatch (mono -> stereo, stereo -> 4ch, multi-stream outputs).
        Self.zeroAll(outputs)
        let step = (end - start) / Float(frames)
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
                if start == end {
                    var channelPeak: Float = 0
                    for frame in 0..<count {
                        let sample = source[frame * sourceChannels + sourceChannel]
                        destination[frame * channels + channel] = sample * start
                        channelPeak = max(channelPeak, abs(sample))
                    }
                    peakIn = max(peakIn, channelPeak)
                    peakOut = max(peakOut, channelPeak * start)
                } else {
                    for frame in 0..<count {
                        let gain = start + step * Float(frame + 1)
                        let sample = source[frame * sourceChannels + sourceChannel]
                        let rendered = sample * gain
                        destination[frame * channels + channel] = rendered
                        peakIn = max(peakIn, abs(sample))
                        peakOut = max(peakOut, abs(rendered))
                    }
                }
            }
        }
        Self.raise(inputPeak, to: peakIn)
        Self.raise(outputPeak, to: peakOut)
        renderedBuffers.add(1, ordering: .relaxed)
    }

    private static func zeroAll(_ outputs: UnsafeMutableAudioBufferListPointer) {
        for buffer in outputs {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
    }

    /// Single-pass SIMD4 gain multiply + peak scan for contiguous interleaved floats.
    private static func scaleContiguous(
        source: UnsafePointer<Float>, destination: UnsafeMutablePointer<Float>, count: Int, gain: Float
    ) -> Float {
        let vGain = SIMD4<Float>(repeating: gain)
        var vPeak = SIMD4<Float>.zero
        var index = 0
        let simdEnd = count & ~3
        while index < simdEnd {
            let samples = SIMD4<Float>(
                source[index], source[index + 1], source[index + 2], source[index + 3])
            let scaled = samples * vGain
            destination[index] = scaled[0]
            destination[index + 1] = scaled[1]
            destination[index + 2] = scaled[2]
            destination[index + 3] = scaled[3]
            let absSamples = SIMD4<Float>(
                abs(samples[0]), abs(samples[1]), abs(samples[2]), abs(samples[3]))
            vPeak = pointwiseMax(vPeak, absSamples)
            index += 4
        }
        var peak = vPeak.max()
        while index < count {
            let sample = source[index]
            destination[index] = sample * gain
            peak = max(peak, abs(sample))
            index += 1
        }
        return peak
    }

    /// Single-pass SIMD4 peak magnitude scan (used while muted).
    private static func maxMagnitude(_ source: UnsafePointer<Float>, count: Int) -> Float {
        var vPeak = SIMD4<Float>.zero
        var index = 0
        let simdEnd = count & ~3
        while index < simdEnd {
            let absSamples = SIMD4<Float>(
                abs(source[index]), abs(source[index + 1]), abs(source[index + 2]), abs(source[index + 3]))
            vPeak = pointwiseMax(vPeak, absSamples)
            index += 4
        }
        var peak = vPeak.max()
        while index < count {
            peak = max(peak, abs(source[index]))
            index += 1
        }
        return peak
    }

    /// Drift-free per-frame gain ramp over contiguous interleaved frames.
    private static func rampContiguous(
        source: UnsafePointer<Float>, destination: UnsafeMutablePointer<Float>,
        frames: Int, channels: Int, start: Float, step: Float
    ) -> (input: Float, output: Float) {
        var peakIn: Float = 0
        var peakOut: Float = 0
        for frame in 0..<frames {
            let gain = start + step * Float(frame + 1)
            let base = frame * channels
            for channel in 0..<channels {
                let sample = source[base + channel]
                let rendered = sample * gain
                destination[base + channel] = rendered
                peakIn = max(peakIn, abs(sample))
                peakOut = max(peakOut, abs(rendered))
            }
        }
        return (peakIn, peakOut)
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
