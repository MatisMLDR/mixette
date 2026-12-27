import CoreGraphics

/// Software brightness: scales a display's gamma table, so macOS darkens the picture itself.
/// Works on any display, DDC or not, but leaves the backlight as it is.
///
/// macOS puts the ColorSync tables back when Mixette quits (or crashes), and after a display
/// change or wake: `reapplyAll()` then dims again from the fresh tables.
@MainActor final class GammaDimmer {
    private struct Table {
        var red: [CGGammaValue]
        var green: [CGGammaValue]
        var blue: [CGGammaValue]
    }

    /// The darkest the picture gets at 0 %: a black screen could not be read to bring it back.
    static let floor = 0.1

    private var originals: [CGDirectDisplayID: Table] = [:]
    private var factors: [CGDirectDisplayID: Double] = [:]
    /// Reused across slider drags and 60 Hz fade frames to avoid allocating 3 tables per frame.
    private var scratchRed: [CGGammaValue] = []
    private var scratchGreen: [CGGammaValue] = []
    private var scratchBlue: [CGGammaValue] = []

    func setBrightness(_ value: Double, for id: CGDirectDisplayID, apply immediate: Bool = true) {
        let clamped = min(max(value, 0), 1)
        if clamped >= 0.9999 {
            clear(id)
            return
        }
        factors[id] = Self.floor + (1 - Self.floor) * clamped
        if immediate { apply(id) }
    }

    func clear(_ id: CGDirectDisplayID) {
        let hadFactor = factors.removeValue(forKey: id) != nil
        let original = originals.removeValue(forKey: id)
        if hadFactor, let original { set(original, for: id) }
    }

    /// Drops disconnected displays or displays no longer controlled in software.
    func prune(keeping activeIDs: Set<CGDirectDisplayID>) {
        factors = factors.filter { activeIDs.contains($0.key) }
        originals = originals.filter { activeIDs.contains($0.key) }
    }

    func reapplyAll() {
        guard !factors.isEmpty else { return }
        CGDisplayRestoreColorSyncSettings()
        originals = [:]
        for id in factors.keys { apply(id) }
    }

    func restoreAll() {
        let hadAny = !factors.isEmpty || !originals.isEmpty
        factors = [:]
        originals = [:]
        if hadAny { CGDisplayRestoreColorSyncSettings() }
    }

    private func apply(_ id: CGDirectDisplayID) {
        guard let factor = factors[id], let original = original(id) else { return }
        let count = original.red.count
        if scratchRed.count != count {
            scratchRed = [CGGammaValue](repeating: 0, count: count)
            scratchGreen = [CGGammaValue](repeating: 0, count: count)
            scratchBlue = [CGGammaValue](repeating: 0, count: count)
        }
        let scale = CGGammaValue(factor)
        for index in 0..<count {
            scratchRed[index] = original.red[index] * scale
            scratchGreen[index] = original.green[index] * scale
            scratchBlue[index] = original.blue[index] * scale
        }
        _ = CGSetDisplayTransferByTable(id, UInt32(count), scratchRed, scratchGreen, scratchBlue)
    }

    /// Read before Mixette changes the display, so it holds the ColorSync calibration.
    private func original(_ id: CGDirectDisplayID) -> Table? {
        if let table = originals[id] { return table }
        let capacity = Int(CGDisplayGammaTableCapacity(id))
        guard capacity > 0 else { return nil }
        var table = Table(
            red: .init(repeating: 0, count: capacity), green: .init(repeating: 0, count: capacity),
            blue: .init(repeating: 0, count: capacity))
        var count: UInt32 = 0
        guard CGGetDisplayTransferByTable(id, UInt32(capacity), &table.red, &table.green, &table.blue, &count)
            == .success, count > 0
        else { return nil }
        table.red.removeLast(capacity - Int(count))
        table.green.removeLast(capacity - Int(count))
        table.blue.removeLast(capacity - Int(count))
        originals[id] = table
        return table
    }

    private func set(_ table: Table, for id: CGDirectDisplayID) {
        _ = CGSetDisplayTransferByTable(id, UInt32(table.red.count), table.red, table.green, table.blue)
    }
}
