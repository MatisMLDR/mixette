import Foundation

/// The « System Audio Recording » grant that process taps need.
///
/// macOS has no public call to read or request it, so this goes through TCC.framework (private).
/// A tap created without the grant reads silence while still muting the app, so Mixette only
/// creates taps once the grant is known.
nonisolated enum AudioCapturePermission {
    enum Status: Sendable, Equatable {
        case authorized, denied, unknown
    }

    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias Request = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void

    private static var service: CFString { "kTCCServiceAudioCapture" as CFString }
    nonisolated(unsafe) private static let framework = dlopen(
        "/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)

    static func status() -> Status {
        // TCC moved or renamed: let Core Audio ask by itself on the first tap.
        guard let symbol = dlsym(framework, "TCCAccessPreflight") else { return .authorized }
        switch unsafeBitCast(symbol, to: Preflight.self)(service, nil) {
        case 0: return .authorized
        case 1: return .denied
        default: return .unknown
        }
    }

    /// Shows the system prompt (only while the status is unknown) and returns the answer.
    static func request() async -> Bool {
        guard let symbol = dlsym(framework, "TCCAccessRequest") else { return true }
        let request = unsafeBitCast(symbol, to: Request.self)
        return await withCheckedContinuation { continuation in
            request(service, nil) { granted in continuation.resume(returning: granted) }
        }
    }

    static let settingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!
}
