import CoreGraphics
import Foundation

/// DDC/CI messages, as sent through `IOAVServiceWriteI2C(service, 0x37, 0x51, …)`.
/// The display listens at 0x6E (0x37 << 1); 0x51 is the host's address, sent by IOAVService.
nonisolated enum DDCPacket {
    static let brightness: UInt8 = 0x10

    /// Set VCP feature: length (0x80 | 4), opcode 0x03, code, value high, value low, checksum.
    static func set(_ code: UInt8, value: UInt16) -> [UInt8] {
        let body: [UInt8] = [0x84, 0x03, code, UInt8(value >> 8), UInt8(value & 0xFF)]
        return body + [checksum(body)]
    }

    private static func checksum(_ body: [UInt8]) -> UInt8 {
        body.reduce(0x6E ^ 0x51) { $0 ^ $1 }
    }

    /// `…/dispext1@90000000/IOMobileFramebufferShim` and `…/dispext1:dcpav-service-epic:0/DCPAVServiceProxy`
    /// → `dispext1`: pairs a display's framebuffer with its DDC service.
    static func framebufferToken(in path: String) -> String? {
        guard let start = path.range(of: "dispext") else { return nil }
        let digits = path[start.upperBound...].prefix { $0.isNumber }
        return digits.isEmpty ? nil : "dispext" + digits
    }
}

/// Brightness keys move by 5 %, or 1 % with Option+Shift. A level off that grid (set with the slider)
/// goes to the next multiple in the key's direction: 53 % goes to 55 % up, 50 % down.
nonisolated enum BrightnessStep {
    static func next(_ value: Double, up: Bool, fine: Bool) -> Double {
        let steps: Double = fine ? 100 : 20
        let position = value * steps
        let target = up ? (position + 0.001).rounded(.down) + 1 : (position - 0.001).rounded(.up) - 1
        return min(max(target / steps, 0), 1)
    }
}

/// A brightness key press fades to its level instead of jumping: ease-out over `duration`. Each press
/// starts a new fade from the level on screen, so taps in a row or a held key make one smooth slope.
nonisolated enum BrightnessFade {
    static let duration = 0.3

    /// The level `elapsed` seconds into a fade from `from` to `to`, and whether the fade is over.
    static func level(from: Double, to: Double, elapsed: Double) -> (value: Double, done: Bool) {
        let progress = min(max(elapsed / duration, 0), 1)
        let remaining = 1 - progress
        return (from + (to - from) * (1 - remaining * remaining * remaining), progress >= 1)
    }
}

/// Finds which screen contains a pointer, including exact top/right screen edges where half-open
/// `NSMouseInRect` returns false.
nonisolated enum ScreenLocator {
    static func index(of point: CGPoint, in frames: [CGRect]) -> Int? {
        if let exact = frames.firstIndex(where: {
            point.x >= $0.minX && point.x < $0.maxX && point.y >= $0.minY && point.y < $0.maxY
        }) {
            return exact
        }
        return frames.firstIndex(where: {
            point.x >= $0.minX && point.x <= $0.maxX && point.y >= $0.minY && point.y <= $0.maxY
        })
    }
}
