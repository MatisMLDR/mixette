import CoreAudio
import Foundation

/// Run with `Tests/run.sh`. A failed `precondition` stops with its message.
@main
struct MixerChecks {
    static func main() {
        checkPaths()
        checkRecency()
        checkRenderer()
        checkDDC()
        checkSteps()
        checkFade()
        checkScreenLocator()
        print("MixerChecks: OK")
    }

    static func checkPaths() {
        let helper = "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/142/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"
        precondition(ProcessPaths.outermostApp(in: helper) == "/Applications/Google Chrome.app",
                     "A helper belongs to the app that ships it")
        precondition(ProcessPaths.outermostApp(in: "/usr/libexec/audiomxd") == nil, "A daemon has no app")
        precondition(ProcessPaths.outermostApp(in: "") == nil)
        precondition(ProcessPaths.outermostApp(in: "/System/Applications/Music.app/Contents/MacOS/Music")
                     == "/System/Applications/Music.app")

        let devices = "/Users/me/Library/Developer/CoreSimulator/Devices"
        let udid = "9CB711B1-A50F-49E0-919E-F775BB38A923"
        precondition(ProcessPaths.simulatorDeviceDirectory(arguments: [
            "launchd_sim", "\(devices)/\(udid)/data/var/run/launchd_bootstrap.plist",
        ]) == "\(devices)/\(udid)", "Simulator folder read from launchd_sim's arguments")
        precondition(ProcessPaths.simulatorDeviceDirectory(arguments: ["launchd_sim", "/tmp/data/var/run/x.plist"]) == nil,
                     "A folder without a UDID is not a simulator")

        precondition(ProcessPaths.simulatorAppName(
            path: "\(devices)/\(udid)/data/Containers/Bundle/Application/D03F2573-8A6B-44CB-AF5A-6BDEA66F81FA/Tone.app/Tone")
            == "Tone", "Installed simulator app named from its bundle")
        precondition(ProcessPaths.simulatorAppName(path: "/Library/Developer/CoreSimulator/…/SpringBoard.app/SpringBoard") == nil,
                     "iOS's own processes have no app name")
    }

    static func checkRecency() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let window: TimeInterval = 600
        precondition(Recency.of(isPlaying: true, lastOutput: nil, now: now, window: window) == .playing)
        precondition(Recency.of(isPlaying: false, lastOutput: nil, now: now, window: window) == .idle,
                     "Never played since launch: not listed")
        precondition(Recency.of(isPlaying: false, lastOutput: now.addingTimeInterval(-30), now: now, window: window) == .recent(30))
        precondition(Recency.of(isPlaying: false, lastOutput: now.addingTimeInterval(-601), now: now, window: window) == .idle,
                     "Past the window: hidden")
        precondition(Recency.recent(30).label == "Just now")
        precondition(Recency.recent(185).label == "3 min ago")
        precondition(Recency.recent(10).displaysSame(as: .recent(59)), "Same minute bucket renders identically")
        precondition(!Recency.recent(59).displaysSame(as: .recent(60)), "Crossing a minute boundary changes the label")
        precondition(!Recency.playing.displaysSame(as: .recent(0)))
        precondition(Recency.playing.nextTransitionDelay(window: window) == nil)
        precondition(Recency.idle.nextTransitionDelay(window: window) == nil)
        precondition(abs((Recency.recent(30).nextTransitionDelay(window: window) ?? 0) - 30) < 1e-9,
                     "Next label change is at the 1-minute mark")
        precondition(abs((Recency.recent(595).nextTransitionDelay(window: window) ?? 0) - 5) < 1e-9,
                     "Near expiry: timer fires at window end")
    }

    /// Builds interleaved Float32 buffers, renders, and returns the output samples per buffer.
    static func render(
        _ renderer: TapRenderer, inputs: [(channels: Int, samples: [Float])], outputs: [Int], frames: Int
    ) -> [[Float]] {
        let input = AudioBufferList.allocate(maximumBuffers: max(1, inputs.count))
        input.count = inputs.count
        let output = AudioBufferList.allocate(maximumBuffers: outputs.count)
        defer {
            for buffer in input { buffer.mData?.deallocate() }
            for buffer in output { buffer.mData?.deallocate() }
            free(input.unsafeMutablePointer)
            free(output.unsafeMutablePointer)
        }
        for (index, source) in inputs.enumerated() {
            let data = UnsafeMutablePointer<Float>.allocate(capacity: source.samples.count)
            data.initialize(from: source.samples, count: source.samples.count)
            input[index] = AudioBuffer(mNumberChannels: UInt32(source.channels),
                                       mDataByteSize: UInt32(source.samples.count * 4), mData: data)
        }
        for (index, channels) in outputs.enumerated() {
            let data = UnsafeMutablePointer<Float>.allocate(capacity: channels * frames)
            data.initialize(repeating: 9, count: channels * frames)
            output[index] = AudioBuffer(mNumberChannels: UInt32(channels), mDataByteSize: UInt32(channels * frames * 4), mData: data)
        }
        renderer.render(input: input.unsafePointer, output: output.unsafeMutablePointer)
        return output.map { buffer in
            Array(UnsafeBufferPointer(start: buffer.mData!.assumingMemoryBound(to: Float.self),
                                      count: Int(buffer.mDataByteSize) / 4))
        }
    }

    static func close(_ a: Float, _ b: Float) -> Bool { abs(a - b) < 1e-5 }

    static func checkRenderer() {
        let frames = 4
        // Stereo tap, L = 1, R = -1.
        let stereo = (channels: 2, samples: (0..<8).map { Float($0 % 2 == 0 ? 1 : -1) })

        let half = TapRenderer(gain: 0.5)
        var out = render(half, inputs: [stereo], outputs: [2], frames: frames)
        precondition(out[0].enumerated().allSatisfy { close($0.element, $0.offset % 2 == 0 ? 0.5 : -0.5) },
                     "Steady gain scales every sample")

        half.setGain(1)
        out = render(half, inputs: [stereo], outputs: [2], frames: frames)
        let left = stride(from: 0, to: 8, by: 2).map { out[0][$0] }
        precondition(zip(left, left.dropFirst()).allSatisfy { $0 < $1 } && close(left.last!, 1),
                     "A gain change ramps over the buffer and ends on the new gain")
        out = render(half, inputs: [stereo], outputs: [2], frames: frames)
        precondition(out[0].allSatisfy { abs($0) == 1 }, "The next buffer stays on the new gain")

        let muted = TapRenderer(gain: 0)
        out = render(muted, inputs: [stereo], outputs: [2], frames: frames)
        precondition(out[0].allSatisfy { $0 == 0 }, "Gain 0 writes silence over whatever was in the buffer")

        // The output device's own microphone comes first in the aggregate: the tap is the last input buffer.
        let microphone = (channels: 1, samples: [Float](repeating: 0.7, count: 4))
        let unity = TapRenderer(gain: 1)
        out = render(unity, inputs: [microphone, stereo], outputs: [4], frames: frames)
        for frame in 0..<frames {
            precondition(out[0][frame * 4] == 1 && out[0][frame * 4 + 1] == -1, "Tap channels go to the first two outputs")
            precondition(out[0][frame * 4 + 2] == 0 && out[0][frame * 4 + 3] == 0, "Extra output channels stay silent")
        }

        // Output split over two stereo streams: the second one gets silence.
        out = render(unity, inputs: [stereo], outputs: [2, 2], frames: frames)
        precondition(out[0].allSatisfy { abs($0) == 1 } && out[1].allSatisfy { $0 == 0 })

        // A mono tap feeds both channels of a stereo output.
        out = render(unity, inputs: [(channels: 1, samples: [0.25, 0.25, 0.25, 0.25])], outputs: [2], frames: frames)
        precondition(out[0].allSatisfy { $0 == 0.25 })

        // No input yet (the tap has not started): silence, no crash.
        out = render(unity, inputs: [], outputs: [2], frames: frames)
        precondition(out[0].allSatisfy { $0 == 0 })

        let levels = unity.takeLevels()
        precondition(levels.input == 1 && levels.output == 1 && levels.buffers == 3,
                     "Peaks and buffer count for the log (an empty input renders nothing)")
        precondition(unity.takeLevels().input == 0, "Peaks reset once read")

        // SIMD4 fast path with odd sample count (not a multiple of 4) and scalar tail.
        let oddFrames = 5
        let oddMono = (channels: 1, samples: [Float](repeating: 0.8, count: oddFrames))
        let quarter = TapRenderer(gain: 0.25)
        out = render(quarter, inputs: [oddMono], outputs: [1], frames: oddFrames)
        precondition(out[0].allSatisfy { close($0, 0.2) }, "Odd-length contiguous SIMD + tail matches exact gain")
        let oddLevels = quarter.takeLevels()
        precondition(close(oddLevels.input, 0.8) && close(oddLevels.output, 0.2) && oddLevels.buffers == 1)

        // Muted steady fast path still tracks input peak while zeroing output.
        let mutedSteady = TapRenderer(gain: 0)
        out = render(mutedSteady, inputs: [stereo], outputs: [2], frames: frames)
        precondition(out[0].allSatisfy { $0 == 0 })
        let mutedLevels = mutedSteady.takeLevels()
        precondition(close(mutedLevels.input, 1) && mutedLevels.output == 0 && mutedLevels.buffers == 1)

        // Split-mono output streams: a mono tap feeds both output streams.
        let splitMono = TapRenderer(gain: 0.5)
        out = render(splitMono, inputs: [(channels: 1, samples: [1, 1, 1, 1])], outputs: [1, 1], frames: frames)
        precondition(out[0].allSatisfy { close($0, 0.5) } && out[1].allSatisfy { close($0, 0.5) },
                     "Mono tap feeds both split-mono output streams")

        // Tail frames beyond input frame count are zeroed in the fast path.
        let shortStereo = (channels: 2, samples: [Float](repeating: 1, count: 4))  // 2 stereo frames
        let tailCheck = TapRenderer(gain: 0.5)
        out = render(tailCheck, inputs: [shortStereo], outputs: [2], frames: 4)  // 4 stereo output frames
        precondition(out[0][0..<4].allSatisfy { close($0, 0.5) } && out[0][4..<8].allSatisfy { $0 == 0 },
                     "Output frames past input frame count are zeroed")

        // Large-buffer gain ramp has zero floating-point drift at the end of the buffer.
        let bigFrames = 512
        let bigStereo = (channels: 2, samples: [Float](repeating: 1, count: bigFrames * 2))
        let ramper = TapRenderer(gain: 0.1)
        ramper.setGain(0.9)
        out = render(ramper, inputs: [bigStereo], outputs: [2], frames: bigFrames)
        precondition(close(out[0].last!, 0.9), "512-frame ramp lands cleanly on target gain")
    }

    static func checkDDC() {
        // Bytes the AOC 24G1WG4 and MSI G255F accepted on 2026-11-24 (brightness 20).
        precondition(DDCPacket.set(0x10, value: 20) == [0x84, 0x03, 0x10, 0x00, 0x14, 0x6E ^ 0x51 ^ 0x84 ^ 0x03 ^ 0x10 ^ 0x14],
                     "Set VCP: length, opcode, code, value, checksum over 0x6E and 0x51")
        precondition(DDCPacket.set(0x10, value: 300)[3...4] == [0x01, 0x2C], "Value is big-endian")
        precondition(DDCPacket.framebufferToken(in: "IOService:/AppleARMPE/arm-io@10F00000/AppleSoCIO/dispext1@90000000/IOMobileFramebufferShim") == "dispext1")
        precondition(DDCPacket.framebufferToken(in: "/EXT1Endpoint11/AFKEPInterfaceServiceKextV2/dispext1:dcpav-service-epic:0/DCPAVServiceProxy") == "dispext1",
                     "Framebuffer and DDC service pair on the same token")
        precondition(DDCPacket.framebufferToken(in: "IOService:/AppleARMPE/arm-io@10F00000/AppleSoCIO/disp0@88000000/IOMobileFramebufferShim") == nil,
                     "The built-in display has no DDC")
    }

    static func checkSteps() {
        precondition(BrightnessStep.next(0.5, up: true, fine: false) == 0.55, "5 % steps")
        precondition(BrightnessStep.next(0.53, up: true, fine: false) == 0.55, "Off-grid value snaps up to the next multiple of 5")
        precondition(BrightnessStep.next(0.53, up: false, fine: false) == 0.5, "...and down to the previous one")
        precondition(BrightnessStep.next(0.55, up: false, fine: false) == 0.5, "On the grid: a full step, despite 0.55 * 20 not being exact")
        precondition(BrightnessStep.next(0.5, up: false, fine: true) == 0.49, "Option+Shift: 1 % steps")
        var level = 1.0
        for _ in 0..<20 { level = BrightnessStep.next(level, up: false, fine: false) }
        precondition(level == 0, "20 presses from 100 % reach 0 %, every one on a multiple of 5")
        precondition(BrightnessStep.next(1, up: true, fine: false) == 1 && BrightnessStep.next(0, up: false, fine: false) == 0,
                     "Clamped to 0...100 %")
    }

    static func checkFade() {
        let d = BrightnessFade.duration
        precondition(BrightnessFade.level(from: 0.5, to: 0.25, elapsed: 0) == (0.5, false), "A fade starts at the level on screen")
        let half = BrightnessFade.level(from: 0.5, to: 0.25, elapsed: d / 2)
        precondition(abs(half.value - (0.5 - 0.25 * 0.875)) < 1e-9 && !half.done, "Ease-out: most of the way at half time")
        precondition(BrightnessFade.level(from: 0.5, to: 0.25, elapsed: d) == (0.25, true), "Lands exactly on the target")
        precondition(BrightnessFade.level(from: 0.5, to: 0.25, elapsed: d * 3) == (0.25, true), "Stays on the target after")
    }

    static func checkScreenLocator() {
        let frames = [
            CGRect(x: 0, y: 0, width: 1440, height: 900),
            CGRect(x: 1440, y: 0, width: 1920, height: 1080),
        ]
        precondition(ScreenLocator.index(of: CGPoint(x: 100, y: 100), in: frames) == 0)
        precondition(ScreenLocator.index(of: CGPoint(x: 1440, y: 500), in: frames) == 1,
                     "Shared vertical edge belongs to the right screen")
        precondition(ScreenLocator.index(of: CGPoint(x: 3360, y: 1080), in: frames) == 1,
                     "Top-right corner still matches the rightmost screen")
        precondition(ScreenLocator.index(of: CGPoint(x: 500, y: 900), in: frames) == 0,
                     "Top edge still matches the screen below it")
        precondition(ScreenLocator.index(of: CGPoint(x: -10, y: 500), in: frames) == nil)
    }
}
