import Darwin
import Foundation

/// Low-level POSIX I/O, socket option, broken-symlink-safe file reading, private log appending, and advisory file
/// locking primitives shared across `AutowebCore` and `AutowebApp`.
public enum POSIXIO {
    /// Writes all bytes of `data` to `fd`, retrying on `EINTR` and continuing across short writes.
    /// Returns `nil` on success, `EIO` if `write` returns 0 (preventing an infinite loop), or the failing `errno`.
    public static func writeAllReturningErrno(fd: Int32, data: Data) -> Int32? {
        data.withUnsafeBytes { raw -> Int32? in
            guard let base = raw.baseAddress else { return nil }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return errno
                }
                if n == 0 {
                    // A zero-byte write on a non-empty buffer makes no progress; surface EIO instead of spinning.
                    return EIO
                }
                offset += n
            }
            return nil
        }
    }

    /// Writes all bytes of `data` to `fd`, throwing `Failure` on `write` error or zero-byte short write.
    public static func writeAll(fd: Int32, data: Data) throws {
        if let code = writeAllReturningErrno(fd: fd, data: data) {
            throw Failure("short write: \(String(cString: strerror(code)))")
        }
    }

    /// Reads until EOF, or through the first newline when `untilNewline` is true. `maxBytes` refuses a longer stream
    /// without buffering it; `timeout` is a total deadline rather than per-read so a slow drip cannot extend it.
    /// Surface `poll`/`read` errors as `.failed(errno)` so broken connections are never mistaken for `.ok(partial)`.
    public static func readWithDeadline(
        fd: Int32,
        untilNewline: Bool,
        maxBytes: Int? = nil,
        timeout: Duration? = nil
    ) -> SocketReadResult {
        // POSIX poll ignores negative fds and sleeps until timeout instead of failing; fail immediately with EBADF.
        guard fd >= 0 else { return .failed(EBADF) }
        let cap = maxBytes.map { max(0, $0) }
        let deadline = timeout.map { ContinuousClock.now + $0 }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            if let deadline {
                guard let ms = pollMilliseconds(until: deadline) else { return .timedOut }
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pfd, 1, ms)
                if ready == 0 { continue }
                if ready < 0 {
                    if errno == EINTR { continue }
                    return .failed(errno)
                }
                if (pfd.revents & Int16(POLLNVAL)) != 0 {
                    return .failed(EBADF)
                }
                if (pfd.revents & Int16(POLLERR)) != 0, (pfd.revents & Int16(POLLIN)) == 0 {
                    var sockErr: Int32 = 0
                    var len = socklen_t(MemoryLayout<Int32>.size)
                    if getsockopt(fd, SOL_SOCKET, SO_ERROR, &sockErr, &len) == 0, sockErr != 0 {
                        return .failed(sockErr)
                    }
                    return .failed(EIO)
                }
            }
            let toRead = cap.map { min(buf.count, $0 - data.count + 1) } ?? buf.count
            let n = Darwin.read(fd, &buf, toRead)
            if n < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { return .timedOut }
                return .failed(errno)
            }
            if n == 0 { return .ok(data) }
            var take = n
            if untilNewline, let nl = buf[..<n].firstIndex(of: 10) { take = nl + 1 }
            if let cap, data.count + take > cap { return .tooLarge }
            data.append(buf, count: take)
            if take < n || (untilNewline && buf[take - 1] == 10) { return .ok(data) }
        }
    }

    /// One read of up to `maxBytes`, waiting no later than `deadline`. Empty data means the peer closed. A caller that
    /// frames its own stream (HTTP headers, then a body) keeps every byte this returns, unlike `readWithDeadline`.
    public static func readChunk(fd: Int32, maxBytes: Int, deadline: ContinuousClock.Instant) -> SocketReadResult {
        guard fd >= 0 else { return .failed(EBADF) }
        var buf = [UInt8](repeating: 0, count: max(1, maxBytes))
        while true {
            guard let ms = pollMilliseconds(until: deadline) else { return .timedOut }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, ms)
            if ready == 0 { continue }
            if ready < 0 {
                if errno == EINTR { continue }
                return .failed(errno)
            }
            if (pfd.revents & Int16(POLLNVAL)) != 0 { return .failed(EBADF) }
            let n = Darwin.read(fd, &buf, buf.count)
            if n < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                return .failed(errno)
            }
            return .ok(Data(buf[..<n]))
        }
    }

    /// Sets a `SOL_SOCKET` option on `fd`.
    @discardableResult
    public static func setSocketOption<T>(_ fd: Int32, _ option: Int32, _ value: T) -> Bool {
        withUnsafeBytes(of: value) { setsockopt(fd, SOL_SOCKET, option, $0.baseAddress, socklen_t($0.count)) } == 0
    }

    /// Sets both `SO_RCVTIMEO` and `SO_SNDTIMEO` on `fd` to `seconds`.
    public static func setTimeouts(_ fd: Int32, seconds: Int) {
        let tv = timeval(tv_sec: seconds, tv_usec: 0)
        setSocketOption(fd, SO_RCVTIMEO, tv)
        setSocketOption(fd, SO_SNDTIMEO, tv)
    }

    /// Reads the file at `url`, returning `nil` only when `lstat` reports `ENOENT`.
    /// A broken symlink, directory, or unreadable file throws `Failure` instead of looking missing.
    public static func readDataOrMissing(at url: URL) throws -> Data? {
        var st = stat()
        if lstat(url.path, &st) != 0 {
            if errno == ENOENT { return nil }
            throw Failure("could not read \(url.path): \(String(cString: strerror(errno)))")
        }
        if (st.st_mode & S_IFMT) == S_IFDIR {
            throw Failure("could not read \(url.path): is a directory")
        }
        do {
            return try Data(contentsOf: url)
        } catch {
            throw Failure("could not read \(url.path): \(error.localizedDescription)")
        }
    }

    /// Appends `line` (adding a trailing `\n` if `line` does not already end with one) to `<folder>/<fileName>`.
    /// Creates `folder` as 0700 and the log file as 0600, refuses symlinks and non-regular files, and writes all bytes.
    public static func appendPrivateLine(_ line: String, to fileName: String, in folder: URL) throws {
        try PrivateFile.createDirectory(folder)
        let path = folder.appendingPathComponent(fileName).path
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw Failure("could not open \(path): \(String(cString: strerror(errno)))")
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw Failure("\(path) is not a regular file")
        }
        guard fchmod(fd, 0o600) == 0 else {
            throw Failure("could not set permissions on \(path): \(String(cString: strerror(errno)))")
        }
        let payload = line.hasSuffix("\n") ? Data(line.utf8) : Data((line + "\n").utf8)
        try writeAll(fd: fd, data: payload)
    }

    /// Acquires an exclusive advisory `flock` on `lockURL` (creating its parent as 0700 and lock file as 0600 without
    /// following symlinks), runs `body`, and releases the lock before returning.
    public static func withFileLock<T>(at lockURL: URL, _ body: () throws -> T) throws -> T {
        let parent = lockURL.deletingLastPathComponent()
        try PrivateFile.createDirectory(parent)
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw Failure("could not open lock \(lockURL.path): \(String(cString: strerror(errno)))")
        }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            throw Failure("lock \(lockURL.path) is not a regular file")
        }
        _ = fchmod(fd, 0o600)
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            let code = errno
            close(fd)
            throw Failure("could not lock \(lockURL.path): \(String(cString: strerror(code)))")
        }
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
        return try body()
    }

    private static func pollMilliseconds(until deadline: ContinuousClock.Instant) -> Int32? {
        let remaining = deadline - ContinuousClock.now
        guard remaining > .zero else { return nil }
        let (seconds, attoseconds) = remaining.components
        if seconds >= Int64(Int32.max / 1000) { return Int32.max }
        let ms = seconds * 1000 + (attoseconds + 999_999_999_999_999) / 1_000_000_000_000_000
        return Int32(clamping: max(1, ms))
    }
}
