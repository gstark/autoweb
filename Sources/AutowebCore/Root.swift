import Darwin
import Foundation

/// Root ownership checks, kept here so refusing a foreign AUTOWEB_ROOT has host-free unit tests.
extension Autoweb {
    /// Written into a root once an instance owns it, so later launches recognize it even when unrelated files appear.
    public static let rootMarkerName = ".autoweb-root"

    /// Names autoweb creates directly in a root that are distinctive enough to recognize a root made before the marker
    /// existed. A generic name such as `logs` never proves ownership by itself.
    private static let distinctiveRootEntries: Set<String> = [
        "autoweb.sock", "autoweb.sock.lock", "autoweb.sock.launch", "cef", "profiles", "config.json", "Autoweb.app",
    ]
    private static let genericRootEntries: Set<String> = ["logs", "tmp", ".DS_Store"]

    /// nil when `root` may be used as an autoweb root, else a message for the person. This stops
    /// `AUTOWEB_ROOT=<some project>` from filling an unrelated folder with sockets and browser profiles.
    public static func validateRoot(_ root: URL, isDefault: Bool = false) -> String? {
        let name = rootEnvironmentVariable
        var lst = stat()
        if lstat(root.path, &lst) != 0 {
            if errno == ENOENT { return nil }
            return "cannot inspect \(name) (\(root.path)): \(String(cString: strerror(errno)))"
        }
        var st = stat()
        guard stat(root.path, &st) == 0 else { return "\(name) (\(root.path)) is not an accessible directory" }
        guard (st.st_mode & S_IFMT) == S_IFDIR else { return "\(name) (\(root.path)) is not a directory" }
        // The default root belongs to autoweb even when the person keeps an extra file in it.
        if isDefault { return nil }

        let entries: [String]
        do {
            entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        } catch {
            return "cannot read \(name) (\(root.path)): \(error.localizedDescription)"
        }
        if entries.contains(rootMarkerName), isRegularFile(root.appendingPathComponent(rootMarkerName).path) { return nil }
        let meaningful = entries.filter { $0 != ".DS_Store" }
        if meaningful.isEmpty { return nil }
        if meaningful.allSatisfy({ distinctiveRootEntries.contains($0) || genericRootEntries.contains($0) }),
           meaningful.contains(where: distinctiveRootEntries.contains) {
            return nil
        }
        return "\(name) (\(root.path)) is not empty and is not an autoweb root (missing \(rootMarkerName)); use an empty or new folder"
    }

    /// Creates `<root>/.autoweb-root` (0600) when missing. Never follows a symlink planted in its place.
    @discardableResult
    public static func markRoot(_ root: URL) -> Bool {
        try? PrivateFile.createDirectory(root)
        let marker = root.appendingPathComponent(rootMarkerName).path
        let fd = open(marker, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return errno == EEXIST && isRegularFile(marker) }
        defer { close(fd) }
        guard (try? POSIXIO.writeAll(fd: fd, data: Data("autoweb\n".utf8))) != nil else { return false }
        return true
    }

    private static func isRegularFile(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }
}
