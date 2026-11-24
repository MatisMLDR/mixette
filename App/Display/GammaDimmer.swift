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

    func setBrightness(_ value: Double, for id: CGDirectDisplayID) {
        factors[id] = Self.floor + (1 - Self.floor) * min(max(value, 0), 1)
        apply(id)
    }

    func clear(_ id: CGDirectDisplayID) {
        guard factors.removeValue(forKey: id) != nil, let original = originals[id] else { return }
        set(original, for: id)
    }

    func reapplyAll() {
        guard !factors.isEmpty else { return }
        CGDisplayRestoreColorSyncSettings()
        originals = [:]
        for id in factors.keys { apply(id) }
    }

    func restoreAll() {
        factors = [:]
        originals = [:]
        CGDisplayRestoreColorSyncSettings()
    }

    private func apply(_ id: CGDirectDisplayID) {
        guard let factor = factors[id], let original = original(id) else { return }
        let scale = CGGammaValue(factor)
        set(
            Table(
                red: original.red.map { $0 * scale }, green: original.green.map { $0 * scale },
                blue: original.blue.map { $0 * scale }),
            for: id)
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
