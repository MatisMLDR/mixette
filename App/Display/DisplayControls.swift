import CoreGraphics
import Foundation
import IOKit
import Synchronization

// IOAVService: the DDC/CI channel of an external display on Apple silicon (IOKit, not in the SDK headers).
@_silgen_name("IOAVServiceCreateWithService")
nonisolated private func IOAVServiceCreateWithService(_ allocator: CFAllocator?, _ service: io_service_t)
    -> Unmanaged<CFTypeRef>?
@_silgen_name("IOAVServiceWriteI2C")
nonisolated private func IOAVServiceWriteI2C(
    _ service: CFTypeRef, _ chip: UInt32, _ offset: UInt32, _ buffer: UnsafeMutableRawPointer, _ size: UInt32
) -> IOReturn

/// One external display driven over DDC/CI: only when chosen from the display's menu, since many
/// displays ignore DDC without saying so.
///
/// I2C calls block, so each display has its own serial queue. While a slider moves, only the latest
/// value is written: older ones are dropped. Messages are 50 ms apart, the DDC/CI minimum: some
/// displays stop answering DDC when commands come faster. Mixette never reads: most displays do not
/// answer reads, and a read takes about 6 s to fail.
nonisolated final class DDCDisplay: @unchecked Sendable {
    let token: String
    private let service: CFTypeRef
    private let pending = Mutex<(value: UInt16?, writing: Bool)>((nil, false))
    private let queue: DispatchQueue

    fileprivate init(token: String, service: CFTypeRef) {
        self.token = token
        self.service = service
        queue = DispatchQueue(label: "app.matis.mixette.ddc.\(token)", qos: .userInitiated)
    }

    func setBrightness(_ fraction: Double) {
        // 0–100 is the range nearly every display uses for VCP 0x10.
        let value = UInt16((min(max(fraction, 0), 1) * 100).rounded())
        let start = pending.withLock { state -> Bool in
            state.value = value
            guard !state.writing else { return false }
            state.writing = true
            return true
        }
        if start { queue.async { self.drain() } }
    }

    private func drain() {
        var last: UInt16?
        while true {
            let value = pending.withLock { state -> UInt16? in
                let value = state.value
                state.value = nil
                return value
            }
            if let value {
                write(value)
                last = value
                continue
            }
            // Some displays miss a command now and then: the final value is sent a second time.
            if let repeated = last {
                last = nil
                write(repeated)
                continue
            }
            let done = pending.withLock { state -> Bool in
                guard state.value == nil else { return false }
                state.writing = false
                return true
            }
            if done { return }
        }
    }

    private func write(_ value: UInt16) {
        var packet = DDCPacket.set(DDCPacket.brightness, value: value)
        _ = IOAVServiceWriteI2C(service, 0x37, 0x51, &packet, UInt32(packet.count))
        usleep(50_000)
    }
}

/// Finds the DDC service of each external display.
///
/// Each external display has a framebuffer (`dispextN/IOMobileFramebufferShim`, with the EDID's
/// vendor, product and serial) and a `dispextN:…/DCPAVServiceProxy`. CoreDisplay names the framebuffer
/// that drives each display (`IODisplayLocation`), which pairs them exactly, even two displays of one
/// model that report the same serial (two LG FULL HD, tested 2026-12-03). Without it, the EDID's vendor,
/// product and serial are matched, and only when a single framebuffer fits: DDC sent to the wrong
/// display is worse than none.
nonisolated enum DDCDiscovery {
    private struct Framebuffer {
        let token: String
        let vendor: Int
        let product: Int
        let serial: Int

        func fits(_ id: CGDirectDisplayID) -> Bool {
            let serial = Int(CGDisplaySerialNumber(id))
            return vendor == Int(CGDisplayVendorNumber(id)) && product == Int(CGDisplayModelNumber(id))
                && (self.serial == serial || self.serial == 0 || serial == 0)
        }
    }

    static func displays(for ids: [CGDirectDisplayID]) -> [CGDirectDisplayID: DDCDisplay] {
        guard !ids.isEmpty else { return [:] }
        var services: [String: CFTypeRef] = [:]
        forEach("DCPAVServiceProxy") { entry, path in
            guard property(entry, "Location") as? String == "External", let token = DDCPacket.framebufferToken(in: path),
                let service = IOAVServiceCreateWithService(kCFAllocatorDefault, entry)?.takeRetainedValue()
            else { return }
            services[token] = service
        }

        var result: [CGDirectDisplayID: DDCDisplay] = [:]
        var unmatched: [CGDirectDisplayID] = []
        for id in ids {
            if let token = CoreDisplayInfo.framebufferPath(id).flatMap({ DDCPacket.framebufferToken(in: $0) }),
                let service = services.removeValue(forKey: token)
            {
                result[id] = DDCDisplay(token: token, service: service)
            } else {
                unmatched.append(id)
            }
        }
        guard !unmatched.isEmpty else { return result }

        var framebuffers: [Framebuffer] = []
        forEach("IOMobileFramebufferShim") { entry, path in
            guard let token = DDCPacket.framebufferToken(in: path), services[token] != nil,
                let attributes = (property(entry, "DisplayAttributes") as? [String: Any])?["ProductAttributes"]
                    as? [String: Any]
            else { return }
            framebuffers.append(Framebuffer(
                token: token,
                vendor: attributes["LegacyManufacturerID"] as? Int ?? -1,
                product: attributes["ProductID"] as? Int ?? -1,
                serial: attributes["SerialNumber"] as? Int ?? 0))
        }
        for id in unmatched {
            let candidates = framebuffers.filter { $0.fits(id) }
            // Another display it could be: the pairing would be a guess.
            guard candidates.count == 1, let match = candidates.first,
                unmatched.filter({ match.fits($0) }).count == 1, let service = services[match.token]
            else { continue }
            result[id] = DDCDisplay(token: match.token, service: service)
        }
        return result
    }

    private static func forEach(_ className: String, _ body: (io_registry_entry_t, String) -> Void) {
        var iterator = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iterator)
            == kIOReturnSuccess
        else { return }
        defer { IOObjectRelease(iterator) }
        withUnsafeTemporaryAllocation(of: CChar.self, capacity: 1024) { buffer in
            while case let entry = IOIteratorNext(iterator), entry != 0 {
                defer { IOObjectRelease(entry) }
                guard IORegistryEntryGetPath(entry, kIOServicePlane, buffer.baseAddress!) == kIOReturnSuccess else {
                    continue
                }
                body(entry, String(cString: buffer.baseAddress!))
            }
        }
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}

/// CoreDisplay's description of a display (private): `IODisplayLocation` is the IORegistry path of the
/// framebuffer that drives it, `…/dispext0@B0000000/IOMobileFramebufferShim`.
nonisolated enum CoreDisplayInfo {
    private typealias CreateInfo = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?

    nonisolated(unsafe) private static let framework = dlopen(
        "/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_NOW)
    private static let createInfoFunction = dlsym(framework, "CoreDisplay_DisplayCreateInfoDictionary")
        .map { unsafeBitCast($0, to: CreateInfo.self) }

    static func framebufferPath(_ id: CGDirectDisplayID) -> String? {
        guard let info = createInfoFunction?(id)?.takeRetainedValue() as? [String: Any] else { return nil }
        return info["IODisplayLocation"] as? String
    }
}

/// DisplayServices (private): the built-in display and Apple's own external displays
/// (Studio Display, Pro Display XDR), the way the system's brightness keys set them.
nonisolated enum NativeBrightness {
    private typealias CanChange = @convention(c) (CGDirectDisplayID) -> Bool
    private typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetFunction = @convention(c) (CGDirectDisplayID, Float) -> Int32

    nonisolated(unsafe) private static let framework = dlopen(
        "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)
    private static let canChangeFunction = dlsym(framework, "DisplayServicesCanChangeBrightness")
        .map { unsafeBitCast($0, to: CanChange.self) }
    private static let getFunction = dlsym(framework, "DisplayServicesGetBrightness")
        .map { unsafeBitCast($0, to: Get.self) }
    private static let setFunction = dlsym(framework, "DisplayServicesSetBrightness")
        .map { unsafeBitCast($0, to: SetFunction.self) }

    static func canChange(_ id: CGDirectDisplayID) -> Bool {
        canChangeFunction?(id) ?? false
    }

    static func brightness(_ id: CGDirectDisplayID) -> Double? {
        var value: Float = 0
        guard let getFunction, getFunction(id, &value) == 0 else { return nil }
        return Double(value)
    }

    static func setBrightness(_ value: Double, for id: CGDirectDisplayID) {
        _ = setFunction?(id, Float(min(max(value, 0), 1)))
    }
}
