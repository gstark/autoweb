import Foundation

/// A fresh folder under /tmp/aw-core-test-*, removed automatically on deinit (and idempotently via `cleanup()`).
/// Tests never touch the person's real root.
final class TempDir: Sendable {
    let url: URL
    var path: String { url.path }

    init(_ label: String = "dir") {
        url = URL(fileURLWithPath: "/tmp/aw-core-test-\(label)-\(UUID().uuidString.prefix(8))")
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { cleanup() }

    func file(_ name: String) -> URL { url.appendingPathComponent(name) }

    func cleanup() { try? FileManager.default.removeItem(at: url) }
}

func mode(_ path: String) -> UInt16? {
    var st = stat()
    guard lstat(path, &st) == 0 else { return nil }
    return st.st_mode & 0o777
}
