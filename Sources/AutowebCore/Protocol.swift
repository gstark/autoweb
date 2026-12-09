import Darwin
import Foundation

/// One CLI invocation as the app receives it. `command` is the canonical command name: a flat verb (`goto`) or the
/// words of a noun-verb command joined by single spaces (`tab new`, `profile proxy set`); see `CommandRegistry`.
public struct Request: Codable, Sendable, Equatable {
    public var workspace: String
    /// Only set when the caller passed `-p`; nil lets the app keep the workspace's own profile.
    public var profile: String?
    public var command: String
    public var args: [String]
    public var options: [String: String]
    /// Seconds the CLI waits for the answer, so the app can give up in time to say why.
    public var timeout: Int?

    public init(workspace: String, profile: String? = nil, command: String, args: [String], options: [String: String], timeout: Int? = nil) {
        self.workspace = workspace
        self.profile = profile
        self.command = command
        self.args = args
        self.options = options
        self.timeout = timeout
    }
}

public struct Response: Codable, Sendable, Equatable {
    public var ok: Bool
    /// The reply's parts (Output.swift). On a failure, the context that the command changed.
    public var sections: [Section]
    /// Why it failed, without an "Error: " prefix.
    public var error: String?

    public init(ok: Bool, sections: [Section], error: String? = nil) {
        self.ok = ok
        self.sections = sections
        self.error = error
    }

    public static func failure(_ error: String, sections: [Section] = []) -> Response { Response(ok: false, sections: sections, error: error) }
}

public struct Failure: Error, CustomStringConvertible, Equatable {
    public let description: String
    public init(_ description: String) { self.description = description }
}

public enum Autoweb {
    /// A test build carries its own identifier, so macOS keeps its settings and privacy grants apart from the real app.
    public static let bundleIdentifier = Bundle.main.bundleIdentifier ?? "com.gstark.autoweb"
    public static let rootEnvironmentVariable = "AUTOWEB_ROOT"

    /// Everything one instance keeps lives under its root. AUTOWEB_ROOT=/tmp/x runs a second instance that shares
    /// nothing with the person's.
    public static func resolveRoot(_ value: String?, home: URL) -> (root: URL, isDefault: Bool) {
        let defaultRoot = home.appendingPathComponent("Library/Application Support/autoweb").standardizedFileURL
        guard let value, !value.isEmpty else { return (defaultRoot, true) }
        // Kept as given so the CLI, the app and scripts name it alike; symlinks matter only for spotting the default.
        let root = URL(fileURLWithPath: value).standardizedFileURL
        return (root, root.resolvingSymlinksInPath().path == defaultRoot.resolvingSymlinksInPath().path)
    }

    /// A `.test` build must run on a root of its own, so a forgotten AUTOWEB_ROOT cannot drive the person's browser.
    public static func isTestBuild(_ bundleIdentifier: String) -> Bool { bundleIdentifier.hasSuffix(".test") }

    /// Upper bound on one request line: large enough for a `state load` payload, small enough to bound app memory.
    public static let maxRequestBytes = 16 << 20
    /// Total time a client gets to finish its request line, so a slow drip cannot hold a worker forever.
    public static let requestReadTimeout: Duration = .seconds(10)

    /// The files and folders of one root.
    public struct Paths: Sendable, Equatable {
        public let root: URL
        public init(root: URL) { self.root = root }

        public var socket: String { root.appendingPathComponent("autoweb.sock").path }
        public var profilesFolder: URL { root.appendingPathComponent("profiles") }
        /// CEF's root_cache_path. CEF accepts a persistent profile only as a direct child: `cef/profile-<name>`.
        public var cefFolder: URL { root.appendingPathComponent("cef") }
        public var logsFolder: URL { root.appendingPathComponent("logs") }
        public var configFile: URL { root.appendingPathComponent("config.json") }
    }

    private static let resolved = resolveRoot(ProcessInfo.processInfo.environment[rootEnvironmentVariable], home: FileManager.default.homeDirectoryForCurrentUser)
    public static var root: URL { resolved.root }
    public static var isDefaultRoot: Bool { resolved.isDefault }
    public static var paths: Paths { Paths(root: root) }

    /// Held by the instance that owns a socket for as long as it runs. A free lock means nobody serves or starts up
    /// there; a held one means wait. This gives one launch per socket, and test roots never block the default one.
    public static func lockOwnership(of socket: String) -> Int32? {
        try? FileManager.default.createDirectory(atPath: (socket as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let fd = open(socket + ".lock", O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return nil }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { return fd }
        close(fd)
        return nil
    }
}

// Plain AF_UNIX stream sockets: one JSON request line in, one JSON response out, then close.

private func unixAddress(_ path: String) throws -> sockaddr_un {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    let capacity = MemoryLayout.size(ofValue: addr.sun_path)
    // A silently truncated path would bind one file and unlink another.
    guard bytes.count < capacity else {
        throw Failure("socket path is longer than \(capacity - 1) bytes: \(path); choose a shorter \(Autoweb.rootEnvironmentVariable)")
    }
    withUnsafeMutableBytes(of: &addr.sun_path) { buf in
        buf.copyBytes(from: bytes)
        buf[bytes.count] = 0
    }
    return addr
}

private func withSockaddr<T>(_ addr: inout sockaddr_un, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
    withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
}

@discardableResult
private func setOption<T>(_ fd: Int32, _ name: Int32, _ value: T) -> Bool {
    withUnsafeBytes(of: value) { setsockopt(fd, SOL_SOCKET, name, $0.baseAddress, socklen_t($0.count)) } == 0
}

private func setTimeouts(_ fd: Int32, seconds: Int) {
    let tv = timeval(tv_sec: seconds, tv_usec: 0)
    setOption(fd, SO_RCVTIMEO, tv)
    setOption(fd, SO_SNDTIMEO, tv)
}

public enum SocketReadResult: Equatable, Sendable {
    case ok(Data)
    case tooLarge
    case timedOut
}

public enum SocketClient {
    public static func connect(_ path: String) -> Int32? {
        guard var addr = try? unixAddress(path) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        setOption(fd, SO_NOSIGPIPE, Int32(1))
        if withSockaddr(&addr, { Darwin.connect(fd, $0, $1) }) != 0 {
            close(fd)
            return nil
        }
        return fd
    }

    public static func isServing(_ path: String) -> Bool {
        guard let fd = connect(path) else { return false }
        close(fd)
        return true
    }

    /// Returns nil when nobody serves `path` or the answer did not come within `timeout` seconds.
    public static func send(_ request: Request, path: String, timeout: Int) -> Response? {
        guard let fd = connect(path) else { return nil }
        defer { close(fd) }
        setTimeouts(fd, seconds: timeout)
        guard var line = try? JSONEncoder().encode(request) else { return nil }
        line.append(10)
        writeAll(fd, line)
        guard case .ok(let data) = readAll(fd, untilNewline: false, timeout: timeout > 0 ? .seconds(timeout) : nil) else { return nil }
        return try? JSONDecoder().decode(Response.self, from: data)
    }

    public static func writeAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = write(fd, base + offset, raw.count - offset)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { return }
                offset += n
            }
        }
    }

    /// Reads until EOF, or through the first newline with `untilNewline`. `maxBytes` refuses a longer stream without
    /// buffering it; `timeout` is a total deadline, not a per-read one, so a slow drip cannot extend it.
    public static func readAll(_ fd: Int32, untilNewline: Bool, maxBytes: Int? = nil, timeout: Duration? = nil) -> SocketReadResult {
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
                    return .ok(data)
                }
            }
            let toRead = cap.map { min(buf.count, $0 - data.count + 1) } ?? buf.count
            let n = read(fd, &buf, toRead)
            if n < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { return .timedOut }
                return .ok(data)
            }
            if n == 0 { return .ok(data) }
            var take = n
            if untilNewline, let nl = buf[..<n].firstIndex(of: 10) { take = nl + 1 }
            if let cap, data.count + take > cap { return .tooLarge }
            data.append(buf, count: take)
            if take < n || (untilNewline && buf[take - 1] == 10) { return .ok(data) }
        }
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

public enum SocketServer {
    private static let bindUmaskLock = NSLock()

    /// Answers each connection on `path` with `handler` on background threads for the life of the process.
    public static func serve(
        path: String,
        maxRequestBytes: Int = Autoweb.maxRequestBytes,
        readTimeout: Duration = Autoweb.requestReadTimeout,
        handler: @escaping @Sendable (Request) async -> Response
    ) throws {
        var addr = try unixAddress(path)
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var bindErrno: Int32 = 0
        // bind creates the socket file. umask 077 keeps group and other out from the first instant; chmod alone
        // would leave a window where another user could connect.
        let bound: Bool = bindUmaskLock.withLock {
            let previousMask = umask(0o077)
            defer { umask(previousMask) }
            guard fd >= 0, withSockaddr(&addr, { bind(fd, $0, $1) }) == 0 else {
                bindErrno = errno
                return false
            }
            chmod(path, 0o600)
            return true
        }
        // Accepted sockets inherit this. Setting it only after accept is not enough: when the client has already gone,
        // Darwin refuses the option with EINVAL and the reply write would raise SIGPIPE and kill the app.
        setOption(fd, SO_NOSIGPIPE, Int32(1))
        guard bound, listen(fd, 64) == 0 else {
            let code = bound ? errno : bindErrno
            if fd >= 0 { close(fd) }
            throw Failure("cannot listen on \(path): \(String(cString: strerror(code)))")
        }
        let socketTimeout = max(1, Int((Double(readTimeout.components.seconds) + Double(readTimeout.components.attoseconds) / 1e18).rounded(.up)))
        Thread.detachNewThread {
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 {
                    usleep(10_000)  // EMFILE and friends: back off instead of spinning.
                    continue
                }
                guard setOption(client, SO_NOSIGPIPE, Int32(1)) else {
                    // The client already hung up; nobody is left to answer.
                    close(client)
                    continue
                }
                // A safety net on the fd itself; readAll enforces the total deadline with poll.
                setTimeouts(client, seconds: socketTimeout)
                DispatchQueue.global().async {
                    switch SocketClient.readAll(client, untilNewline: true, maxBytes: maxRequestBytes, timeout: readTimeout) {
                    case .tooLarge:
                        finish(client, .failure("request too large"))
                    case .timedOut:
                        finish(client, .failure("request timed out"))
                    case .ok(let data):
                        guard let request = try? JSONDecoder().decode(Request.self, from: data) else {
                            finish(client, .failure("malformed request"))
                            return
                        }
                        Task { finish(client, await handler(request), timeout: 30) }
                    }
                }
            }
        }
    }

    private static func finish(_ fd: Int32, _ response: Response, timeout: Int = 5) {
        setTimeouts(fd, seconds: timeout)
        SocketClient.writeAll(fd, (try? JSONEncoder().encode(response)) ?? Data())
        close(fd)
    }
}
