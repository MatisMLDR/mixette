import Darwin
import Foundation

/// Minimal libproc wrappers for resolving audio process paths, parents, and simulator launch arguments.
/// Processes owned by other users (e.g. root) refuse `proc_pidinfo` and `KERN_PROCARGS2`; their path remains readable.
nonisolated enum LibProc {
    struct BSDInfo {
        let parent: pid_t
        /// Short kernel process name, truncated to 32 bytes (e.g. "launchd_sim").
        let name: String
    }

    static func bsdInfo(of pid: pid_t) -> BSDInfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        let name = withUnsafeBytes(of: info.pbi_name) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        return BSDInfo(parent: pid_t(info.pbi_ppid), name: name)
    }

    static func path(of pid: pid_t) -> String {
        withUnsafeTemporaryAllocation(of: CChar.self, capacity: 4096) { buffer in
            let length = proc_pidpath(pid, buffer.baseAddress!, UInt32(buffer.count))
            guard length > 0 else { return "" }
            return String(cString: buffer.baseAddress!)
        }
    }

    /// Process command-line arguments (`KERN_PROCARGS2`), without environment variables.
    /// Returns empty for processes owned by another user.
    static func arguments(of pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return [] }
        return parseArguments(buffer.prefix(size))
    }

    /// Layout: argc (`Int32`), executable path, NUL padding, then `argc` NUL-terminated arguments.
    static func parseArguments(_ bytes: ArraySlice<UInt8>) -> [String] {
        let header = MemoryLayout<Int32>.size
        guard bytes.count > header else { return [] }
        let argc = Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        guard argc > 0 else { return [] }
        var index = bytes.startIndex + header
        while index < bytes.endIndex, bytes[index] != 0 { index += 1 }
        while index < bytes.endIndex, bytes[index] == 0 { index += 1 }
        var arguments: [String] = []
        arguments.reserveCapacity(min(argc, 16))
        while arguments.count < argc, index < bytes.endIndex {
            let end = bytes[index...].firstIndex(of: 0) ?? bytes.endIndex
            arguments.append(String(decoding: bytes[index..<end], as: UTF8.self))
            index = end + 1
        }
        return arguments
    }
}
