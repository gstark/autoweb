import Darwin
import Foundation

/// Files the CLI writes for `-o` and the app writes into its root: never readable by others, not even for a moment,
/// and never written through a symlink someone planted at the target.
public enum PrivateFile {
    /// `raw` resolved against `cwd` with `~` expanded. A trailing `/` (or `.`/`..`) is kept, so `write` can refuse a
    /// path that names a directory before that directory exists.
    public static func resolve(_ raw: String, relativeTo cwd: URL) -> String {
        guard !raw.isEmpty else { return "" }
        // Checked before expandingTildeInPath, which drops trailing slashes.
        let directoryIntent = hasDirectorySuffix(raw)
        let expanded = (raw as NSString).expandingTildeInPath
        let resolved = URL(fileURLWithPath: expanded, relativeTo: URL(fileURLWithPath: cwd.path, isDirectory: true)).standardizedFileURL.path
        return directoryIntent && !resolved.hasSuffix("/") ? resolved + "/" : resolved
    }

    /// Writes `data` to a new 0600 sibling temp file, then renames it over `path`, so a reader sees the old or the new
    /// file and never a partial one. Refuses directories, symlinks and other non-regular targets.
    public static func write(_ data: Data, toPath path: String) throws {
        let target = try validateTarget(path)
        let parent = target.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        } catch {
            throw Failure("could not create \(parent.path): \(error.localizedDescription)")
        }
        let temporary = parent.appendingPathComponent(".autoweb-tmp-\(UUID().uuidString)").path
        let fd = open(temporary, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY, 0o600)
        guard fd >= 0 else { throw Failure("could not create a temporary file in \(parent.path): \(String(cString: strerror(errno)))") }
        var moved = false
        defer { if !moved { unlink(temporary) } }
        // open's mode passes through the umask; fchmod makes 0600 exact whatever the umask is.
        let failed = fchmod(fd, 0o600) != 0 ? errno : writeAll(data, to: fd)
        let closed = close(fd) == 0
        if let failed { throw Failure("could not write \(target.path): \(String(cString: strerror(failed)))") }
        guard closed else { throw Failure("could not write \(target.path): \(String(cString: strerror(errno)))") }
        // Checked again right before rename, so a symlink planted after the first check is still refused.
        _ = try validateTarget(target.path)
        guard rename(temporary, target.path) == 0 else { throw Failure("could not save \(target.path): \(String(cString: strerror(errno)))") }
        moved = true
    }

    /// Creates `url` and any missing parents as 0700 directories. An existing directory keeps its mode, so this never
    /// changes the person's own folders; it refuses a symlink or a file in the way.
    public static func createDirectory(_ url: URL) throws {
        var current = URL(fileURLWithPath: "/")
        for component in url.standardizedFileURL.pathComponents.dropFirst() {
            current.appendPathComponent(component)
            var st = stat()
            if lstat(current.path, &st) == 0 {
                guard (st.st_mode & S_IFMT) == S_IFDIR else {
                    // /tmp is a symlink on macOS; anything a person or the system put above the root is trusted.
                    if (st.st_mode & S_IFMT) == S_IFLNK, current.path != url.standardizedFileURL.path { continue }
                    throw Failure("\(current.path) is not a directory")
                }
                continue
            }
            guard errno == ENOENT else { throw Failure("cannot inspect \(current.path): \(String(cString: strerror(errno)))") }
            if mkdir(current.path, 0o700) != 0, errno != EEXIST {
                throw Failure("could not create \(current.path): \(String(cString: strerror(errno)))")
            }
            // mkdir's mode passes through the umask.
            chmod(current.path, 0o700)
        }
    }

    /// Refuses an empty path, a path naming a directory, and an existing symlink or special file.
    public static func validateTarget(_ path: String) throws -> URL {
        guard !path.isEmpty else { throw Failure("missing file path") }
        if hasDirectorySuffix(path) { throw Failure("\(path) is a directory") }
        var st = stat()
        if lstat(path, &st) == 0 {
            switch st.st_mode & S_IFMT {
            case S_IFREG: break
            case S_IFDIR: throw Failure("\(path) is a directory")
            case S_IFLNK: throw Failure("\(path) is a symbolic link")
            default: throw Failure("\(path) is not a regular file")
            }
        } else if errno != ENOENT {
            throw Failure("\(path): \(String(cString: strerror(errno)))")
        }
        return URL(fileURLWithPath: path)
    }

    private static func writeAll(_ data: Data, to fd: Int32) -> Int32? {
        data.withUnsafeBytes { raw -> Int32? in
            guard let base = raw.baseAddress else { return nil }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return errno
                }
                offset += n
            }
            return nil
        }
    }

    private static func hasDirectorySuffix(_ path: String) -> Bool {
        path.hasSuffix("/") || path == "." || path == ".." || path.hasSuffix("/.") || path.hasSuffix("/..")
    }
}
