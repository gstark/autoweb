import Foundation

/// Display groups for Autoweb's process tree, in UI display order.
public enum UsageProcessGroup: String, CaseIterable, Sendable {
    case app = "App"
    case renderer = "Renderer"
    case gpu = "GPU"
    case network = "Network"
    case other = "Other"
}

/// Classifies child processes in Autoweb's process tree and parses macOS `KERN_PROCARGS2` buffers.
public enum ProcessUsageClassifier {
    /// Returns the usage group for a child executable, or `nil` if the process is a transient non-CEF child
    /// (such as `/opt/homebrew/bin/op`, `/usr/bin/open`, or a shell) that should not be counted.
    public static func classify(
        executablePath: String,
        arguments: [String] = [],
        appFrameworksPath: String?
    ) -> UsageProcessGroup? {
        let name = (executablePath as NSString).lastPathComponent
        if let frameworks = appFrameworksPath, !frameworks.isEmpty {
            let prefix = frameworks.hasSuffix("/") ? frameworks : frameworks + "/"
            guard executablePath.hasPrefix(prefix) else { return nil }
        } else {
            guard name.hasPrefix("Autoweb Helper") || name == "chrome_crashpad_handler" else { return nil }
        }

        if name.contains("(Renderer)") { return .renderer }
        if name.contains("(GPU)") { return .gpu }
        if name.contains("(Plugin)") { return .other }
        if name == "Autoweb Helper" {
            let isNetwork = arguments.contains {
                $0.contains("network.mojom.NetworkService") || $0 == "--utility-sub-type=network"
            }
            return isNetwork ? .network : .other
        }
        return .other
    }

    /// Parses a macOS `KERN_PROCARGS2` buffer: 4-byte little-endian `argc`, NUL-terminated `exec_path`,
    /// 1+ NUL alignment bytes, and `argc` NUL-terminated argument strings. Never traps on malformed buffers.
    public static func parseProcArgs(_ data: Data) -> [String] {
        guard data.count >= MemoryLayout<Int32>.size else { return [] }
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return [] }
            var rawArgc: Int32 = 0
            memcpy(&rawArgc, base, MemoryLayout<Int32>.size)
            let argc = Int32(littleEndian: rawArgc)
            guard argc > 0 else { return [] }

            let bytes = raw.bindMemory(to: UInt8.self)
            var index = MemoryLayout<Int32>.size

            // Skip NUL-terminated exec_path.
            while index < bytes.count, bytes[index] != 0 { index += 1 }
            guard index < bytes.count else { return [] }

            // Skip 1+ NUL padding bytes between exec_path and argv[0].
            while index < bytes.count, bytes[index] == 0 { index += 1 }

            var args: [String] = []
            args.reserveCapacity(min(Int(argc), 64))
            for _ in 0..<Int(argc) {
                guard index < bytes.count else { break }
                let start = index
                while index < bytes.count, bytes[index] != 0 { index += 1 }
                let slice = UnsafeBufferPointer(rebasing: bytes[start..<index])
                args.append(String(decoding: slice, as: UTF8.self))
                if index < bytes.count { index += 1 }
            }
            return args
        }
    }
}
