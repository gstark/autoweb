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
    /// The file the command wrote (a screenshot, a PDF, a download, a Dashboard picture), so a client can find it
    /// without parsing the answer's text.
    public var artifactPath: String?

    public init(ok: Bool, sections: [Section], error: String? = nil, artifactPath: String? = nil) {
        self.ok = ok
        self.sections = sections
        self.error = error
        self.artifactPath = artifactPath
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
        /// Where a download goes when the caller gave no -o.
        public var downloadsFolder: URL { root.appendingPathComponent("downloads") }
        /// Files the CLI hands the app by path (a `media set` file), so large bytes never travel through the socket.
        public var stagingFolder: URL { root.appendingPathComponent("tmp") }
        /// Held while a CLI launches the app for this root, so parallel agents start one copy.
        public var launchLock: URL { root.appendingPathComponent("autoweb.sock.launch") }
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

public enum SocketReadResult: Equatable, Sendable {
    case ok(Data)
    case tooLarge
    case timedOut
    case failed(Int32)
}

public enum SocketClient {
    public static func connect(_ path: String) -> Int32? {
        guard var addr = try? unixAddress(path) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        POSIXIO.setSocketOption(fd, SO_NOSIGPIPE, Int32(1))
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

    /// Returns nil when nobody serves `path`, the answer exceeds `maxResponseBytes`, or it did not arrive within
    /// `timeout` seconds.
    public static func send(
        _ request: Request,
        path: String,
        timeout: Int,
        maxResponseBytes: Int = Autoweb.maxRequestBytes
    ) -> Response? {
        guard let fd = connect(path) else { return nil }
        defer { close(fd) }
        POSIXIO.setTimeouts(fd, seconds: timeout)
        guard var line = try? JSONEncoder().encode(request) else { return nil }
        line.append(10)
        guard (try? POSIXIO.writeAll(fd: fd, data: line)) != nil else { return nil }
        guard case .ok(let data) = POSIXIO.readWithDeadline(
            fd: fd,
            untilNewline: false,
            maxBytes: maxResponseBytes,
            timeout: timeout > 0 ? .seconds(timeout) : nil
        ) else { return nil }
        return try? JSONDecoder().decode(Response.self, from: data)
    }

    /// Compatibility wrapper forwarding to `POSIXIO.writeAll`.
    public static func writeAll(_ fd: Int32, _ data: Data) {
        _ = try? POSIXIO.writeAll(fd: fd, data: data)
    }

    /// Reads until EOF, or through the first newline with `untilNewline`. `maxBytes` refuses a longer stream without
    /// buffering it; `timeout` is a total deadline, not a per-read one, so a slow drip cannot extend it.
    public static func readAll(_ fd: Int32, untilNewline: Bool, maxBytes: Int? = nil, timeout: Duration? = nil) -> SocketReadResult {
        POSIXIO.readWithDeadline(fd: fd, untilNewline: untilNewline, maxBytes: maxBytes, timeout: timeout)
    }
}

/// Lifecycle handle for a running `SocketServer`. Dropping the handle leaves the server running; call `stop()` to
/// shut down the accept loop cleanly and unlink the socket file.
public final class SocketServerHandle: @unchecked Sendable {
    private let lock = NSLock()
    private let path: String
    private var wakeWriteFD: Int32
    private var stopped = false
    private let acceptGroup = DispatchGroup()

    init(path: String, wakeWriteFD: Int32) {
        self.path = path
        self.wakeWriteFD = wakeWriteFD
        acceptGroup.enter()
    }

    var isStopped: Bool {
        lock.withLock { stopped }
    }

    func acceptLoopDidExit() {
        acceptGroup.leave()
    }

    /// Stops accepting new connections, waits for the accept thread to exit, and unlinks the socket path. Idempotent.
    public func stop() {
        let writeFD: Int32 = lock.withLock {
            guard !stopped else { return -1 }
            stopped = true
            let fd = wakeWriteFD
            wakeWriteFD = -1
            return fd
        }
        guard writeFD >= 0 else { return }
        var byte: UInt8 = 1
        _ = Darwin.write(writeFD, &byte, 1)
        close(writeFD)
        acceptGroup.wait()
        unlink(path)
    }
}

public enum SocketServer {
    private static let connectionQueue = DispatchQueue(label: "com.gstark.autoweb.socket.connection", attributes: .concurrent)
    private static let ioQueue = DispatchQueue(label: "com.gstark.autoweb.socket.io", attributes: .concurrent)
    public static let defaultMaxConcurrentConnections = 64

    /// Answers each connection on `path` with `handler` on background threads until `stop()` is called on the returned
    /// handle (or the process exits).
    @discardableResult
    public static func serve(
        path: String,
        maxRequestBytes: Int = Autoweb.maxRequestBytes,
        readTimeout: Duration = Autoweb.requestReadTimeout,
        maxConcurrentConnections: Int = defaultMaxConcurrentConnections,
        handler: @escaping @Sendable (Request) async -> Response
    ) throws -> SocketServerHandle {
        var addr = try unixAddress(path)
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
        // /tmp is a macOS system symlink to /private/tmp (and standardizedFileURL collapses /private/tmp back to /tmp),
        // so skip creating /tmp itself; every real socket parent directory is created 0700 via PrivateFile.
        if parent.standardizedFileURL.path != "/tmp" {
            try PrivateFile.createDirectory(parent)
        }
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw Failure("cannot listen on \(path): \(String(cString: strerror(errno)))")
        }
        // Keep the listening socket inside a 0700 parent directory (created above) and immediately chmod 0600 after
        // bind, avoiding process-wide umask() mutation races.
        guard withSockaddr(&addr, { bind(fd, $0, $1) }) == 0 else {
            let code = errno
            close(fd)
            throw Failure("cannot listen on \(path): \(String(cString: strerror(code)))")
        }
        chmod(path, 0o600)
        // Accepted sockets inherit this. Setting it only after accept is not enough: when the client has already gone,
        // Darwin refuses the option with EINVAL and the reply write would raise SIGPIPE and kill the app.
        POSIXIO.setSocketOption(fd, SO_NOSIGPIPE, Int32(1))
        guard listen(fd, 64) == 0 else {
            let code = errno
            close(fd)
            unlink(path)
            throw Failure("cannot listen on \(path): \(String(cString: strerror(code)))")
        }
        var wakeFDs: [Int32] = [-1, -1]
        guard pipe(&wakeFDs) == 0 else {
            let code = errno
            close(fd)
            unlink(path)
            throw Failure("cannot create socket wake pipe: \(String(cString: strerror(code)))")
        }
        let wakeReadFD = wakeFDs[0]
        let wakeWriteFD = wakeFDs[1]
        let handle = SocketServerHandle(path: path, wakeWriteFD: wakeWriteFD)
        let semaphore = DispatchSemaphore(value: max(1, maxConcurrentConnections))
        let socketTimeout = max(1, Int((Double(readTimeout.components.seconds) + Double(readTimeout.components.attoseconds) / 1e18).rounded(.up)))
        Thread.detachNewThread {
            defer {
                close(fd)
                close(wakeReadFD)
                handle.acceptLoopDidExit()
            }
            while !handle.isStopped {
                var pfds = [
                    pollfd(fd: fd, events: Int16(POLLIN), revents: 0),
                    pollfd(fd: wakeReadFD, events: Int16(POLLIN), revents: 0),
                ]
                let ready = poll(&pfds, 2, -1)
                if ready < 0 {
                    if errno == EINTR { continue }
                    usleep(10_000)
                    continue
                }
                if (pfds[1].revents & Int16(POLLIN | POLLHUP | POLLNVAL)) != 0 || handle.isStopped {
                    break
                }
                guard (pfds[0].revents & Int16(POLLIN)) != 0 else { continue }
                let client = accept(fd, nil, nil)
                if client < 0 {
                    if errno == EINTR { continue }
                    if handle.isStopped { break }
                    usleep(10_000)  // EMFILE and friends: back off instead of spinning.
                    continue
                }
                guard POSIXIO.setSocketOption(client, SO_NOSIGPIPE, Int32(1)) else {
                    // The client already hung up; nobody is left to answer.
                    close(client)
                    continue
                }
                var acquired = false
                while !handle.isStopped {
                    if semaphore.wait(timeout: .now() + .milliseconds(50)) == .success {
                        acquired = true
                        break
                    }
                }
                guard acquired else {
                    close(client)
                    break
                }
                // A safety net on the fd itself; readWithDeadline enforces the total deadline with poll.
                POSIXIO.setTimeouts(client, seconds: socketTimeout)
                connectionQueue.async {
                    switch POSIXIO.readWithDeadline(fd: client, untilNewline: true, maxBytes: maxRequestBytes, timeout: readTimeout) {
                    case .tooLarge:
                        finish(client, .failure("request too large"))
                        semaphore.signal()
                    case .timedOut:
                        finish(client, .failure("request timed out"))
                        semaphore.signal()
                    case .failed:
                        close(client)
                        semaphore.signal()
                    case .ok(let data):
                        guard let request = try? JSONDecoder().decode(Request.self, from: data) else {
                            finish(client, .failure("malformed request"))
                            semaphore.signal()
                            return
                        }
                        Task {
                            let response = await handler(request)
                            // Never run blocking Darwin.write on Swift Concurrency's cooperative thread pool.
                            ioQueue.async {
                                finish(client, response, timeout: 30)
                                semaphore.signal()
                            }
                        }
                    }
                }
            }
        }
        return handle
    }

    private static func finish(_ fd: Int32, _ response: Response, timeout: Int = 5) {
        POSIXIO.setTimeouts(fd, seconds: timeout)
        _ = try? POSIXIO.writeAll(fd: fd, data: (try? JSONEncoder().encode(response)) ?? Data())
        close(fd)
    }
}
