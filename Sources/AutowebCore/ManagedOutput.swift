import Foundation

/// Generates collision-free paths inside `<root>/<folder>` for screenshots, PDFs, and recordings.
public enum ManagedOutput {
    private struct Key: Hashable {
        let dir: String
        let prefix: String
        let ext: String
        let stamp: String
    }

    // DateFormatter is not thread-safe; one cached instance + sequence map behind NSLock avoids
    // per-call formatter setup and guarantees distinct paths for concurrent calls in the same millisecond.
    private static let lock = NSLock()
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return formatter
    }()
    private static var counters: [Key: Int] = [:]

    /// Creates `<root>/<folder>` as 0700 and returns a path `<prefix>-<stamp>[-N].<ext>` not yet issued or on disk.
    public static func path(in root: URL, folder: String, prefix: String, ext: String, now: Date = Date()) throws -> String {
        let dir = root.appendingPathComponent(folder).standardizedFileURL
        try PrivateFile.createDirectory(dir)

        lock.lock()
        defer { lock.unlock() }

        let stamp = formatter.string(from: now)
        if counters.count > 128 {
            counters = counters.filter { $0.key.stamp == stamp }
        }
        let key = Key(dir: dir.path, prefix: prefix, ext: ext, stamp: stamp)
        var seq = (counters[key] ?? 0) + 1
        while true {
            let name = seq == 1 ? "\(prefix)-\(stamp).\(ext)" : "\(prefix)-\(stamp)-\(seq).\(ext)"
            let candidate = dir.appendingPathComponent(name).path
            if !FileManager.default.fileExists(atPath: candidate) {
                counters[key] = seq
                return candidate
            }
            seq += 1
        }
    }
}
