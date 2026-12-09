import Darwin
import Foundation

/// Minimal loopback-only HTTP/1.1 server for `autoweb serve`. One request per connection. Each request has a total
/// read deadline (a slow drip cannot hold a worker), workers are bounded, and headers that decide security (Host,
/// Authorization, Tailscale-User-Login, Content-Length) may appear only once.
public final class RemoteBridgeServer: @unchecked Sendable {
    public struct Config: Sendable {
        public var port: UInt16
        public var token: String?
        public var allowedUsers: Set<String>
        public var hostName: String
        public var downloadsRoot: URL
        public var stagingFolder: URL
        public var host: CLIHost
        /// Time to receive the headers, and the base allowance for the body.
        public var readTimeout: Duration
        public var maxConnections: Int

        public init(
            port: UInt16 = RemoteBridge.defaultPort,
            token: String? = nil,
            allowedUsers: Set<String> = [],
            hostName: String = ProcessInfo.processInfo.hostName,
            downloadsRoot: URL = Autoweb.paths.downloadsFolder,
            stagingFolder: URL = Autoweb.paths.stagingFolder,
            readTimeout: Duration = .seconds(15),
            maxConnections: Int = 16,
            host: CLIHost
        ) {
            self.port = port
            self.token = token
            self.allowedUsers = allowedUsers
            self.hostName = hostName
            self.downloadsRoot = downloadsRoot
            self.stagingFolder = stagingFolder
            self.readTimeout = readTimeout
            self.maxConnections = maxConnections
            self.host = host
        }

        public init(
            port: UInt16 = RemoteBridge.defaultPort,
            token: String? = nil,
            allowedUsers: Set<String> = [],
            hostName: String = ProcessInfo.processInfo.hostName,
            downloadsRoot: URL = Autoweb.paths.downloadsFolder,
            stagingFolder: URL = Autoweb.paths.stagingFolder,
            readTimeout: Duration = .seconds(15),
            maxConnections: Int = 16,
            isRunning: @escaping RemoteBridge.Availability = { true },
            backend: @escaping RemoteBridge.Backend
        ) {
            self.init(port: port, token: token, allowedUsers: allowedUsers, hostName: hostName, downloadsRoot: downloadsRoot,
                      stagingFolder: stagingFolder, readTimeout: readTimeout, maxConnections: maxConnections,
                      host: CLIHost(isRunning: isRunning, send: backend))
        }
    }

    /// The slowest body upload accepted: a 36 MB body gets about two and a half minutes beyond `readTimeout`.
    static let minBodyBytesPerSecond = 256 << 10
    /// Headers that decide routing or security; a second copy is a smuggling attempt, not a list.
    static let singletonHeaders: Set<String> = ["host", "content-length", "authorization", "tailscale-user-login", "origin"]

    private enum State { case idle, running, stopped }

    public let port: UInt16
    private let listenFD: Int32
    private let wakeRead: Int32
    private let wakeWrite: Int32
    private let config: Config
    private let lock = NSLock()
    private var state = State.idle
    private let acceptExited = DispatchGroup()
    private let slots: DispatchSemaphore

    public init(config: Config) throws {
        self.config = config
        self.slots = DispatchSemaphore(value: max(1, config.maxConnections))
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw Failure("cannot create TCP socket: \(String(cString: strerror(errno)))")
        }
        POSIXIO.setSocketOption(fd, SO_REUSEADDR, Int32(1))
        POSIXIO.setSocketOption(fd, SO_NOSIGPIPE, Int32(1))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = config.port.bigEndian
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard bound, listen(fd, 64) == 0 else {
            let code = errno
            close(fd)
            throw Failure("cannot listen on 127.0.0.1:\(config.port): \(String(cString: strerror(code)))")
        }
        var wake: [Int32] = [-1, -1]
        guard pipe(&wake) == 0 else {
            let code = errno
            close(fd)
            throw Failure("cannot create the bridge's wake pipe: \(String(cString: strerror(code)))")
        }

        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        self.port = UInt16(bigEndian: actual.sin_port)
        self.listenFD = fd
        (self.wakeRead, self.wakeWrite) = (wake[0], wake[1])
    }

    public func start() {
        let starting: Bool = lock.withLock {
            guard state == .idle else { return false }
            state = .running
            return true
        }
        guard starting else { return }
        acceptExited.enter()
        // The accept thread owns the listening socket and closes it on exit, so its descriptor number cannot be reused
        // by another file while accept() still uses it.
        Thread.detachNewThread { [self] in
            defer {
                close(listenFD)
                close(wakeRead)
                acceptExited.leave()
            }
            acceptLoop()
        }
    }

    /// Stops accepting and waits for the accept thread to exit. Requests already running finish on their own.
    public func stop() {
        let previous: State = lock.withLock {
            let was = state
            state = .stopped
            return was
        }
        switch previous {
        case .stopped: return
        case .idle:
            close(listenFD)
            close(wakeRead)
        case .running:
            var byte: UInt8 = 1
            _ = Darwin.write(wakeWrite, &byte, 1)
            acceptExited.wait()
        }
        close(wakeWrite)
    }

    deinit {
        stop()
    }

    private func acceptLoop() {
        while true {
            var pfds = [pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0), pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0)]
            let ready = poll(&pfds, 2, -1)
            if ready < 0 {
                if errno == EINTR { continue }
                usleep(10_000)
                continue
            }
            if pfds[1].revents != 0 { return }
            guard (pfds[0].revents & Int16(POLLIN)) != 0 else { continue }
            let client = accept(listenFD, nil, nil)
            if client < 0 {
                if errno != EINTR { usleep(10_000) }  // EMFILE and friends: back off instead of spinning.
                continue
            }
            guard POSIXIO.setSocketOption(client, SO_NOSIGPIPE, Int32(1)) else {
                close(client)
                continue
            }
            guard slots.wait(timeout: .now()) == .success else {
                POSIXIO.setTimeouts(client, seconds: 1)
                Self.sendJSONError(client, status: 503, message: "too many connections; try again")
                close(client)
                continue
            }
            // A thread of its own: a request blocks in reads and in the app's reply (up to ten minutes for `ask`), which
            // must not tie up the shared dispatch pool. `slots` bounds how many run.
            Thread.detachNewThread { [config, slots] in
                defer {
                    close(client)
                    slots.signal()
                }
                Self.handleConnection(client, config: config)
            }
        }
    }

    struct HTTPRequest {
        var method: String
        var path: String
        var headers: [String: String]
        var body: Data
    }

    enum ReadResult {
        case ok(HTTPRequest)
        case error(Int, String)
        /// The client went away; nobody is left to answer.
        case closed
    }

    private static func handleConnection(_ fd: Int32, config: Config) {
        let req: HTTPRequest
        switch readRequest(fd, readTimeout: config.readTimeout) {
        case .closed: return
        case .error(let status, let message):
            sendJSONError(fd, status: status, message: message)
            return
        case .ok(let parsed): req = parsed
        }
        if let problem = RemotePolicy.validateHeaders(req.headers) {
            sendJSONError(fd, status: 403, message: problem)
            return
        }
        let path = req.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? req.path
        switch (req.method, path) {
        case ("GET", "/v1/health"):
            let data = (try? JSONEncoder().encode(RemoteHealth(host: config.hostName))) ?? Data()
            sendResponse(fd, status: 200, contentType: "application/json; charset=utf-8", body: data)
        case ("GET", "/v1/cli"):
            sendResponse(fd, status: 200, contentType: "text/x-python; charset=utf-8", body: Data(RemoteCLI.script.utf8))
        case ("GET", "/v1/skill"):
            sendResponse(fd, status: 200, contentType: "text/markdown; charset=utf-8", body: Data(SkillContent.markdown.utf8))
        case ("POST", "/v1/exec"):
            if let token = config.token, !token.isEmpty {
                guard RemotePolicy.constantTimeEqual(req.headers["authorization"] ?? "", "Bearer \(token)") else {
                    sendJSONError(fd, status: 401, message: "missing or invalid bearer token")
                    return
                }
            }
            if !config.allowedUsers.isEmpty {
                let user = (req.headers["tailscale-user-login"] ?? "").lowercased()
                guard !user.isEmpty, config.allowedUsers.contains(user) else {
                    sendJSONError(fd, status: 403, message: "Tailscale user is not authorized")
                    return
                }
            }
            guard let exec = try? JSONDecoder().decode(RemoteExecRequest.self, from: req.body) else {
                sendJSONError(fd, status: 400, message: "malformed JSON request")
                return
            }
            let result = RemoteBridge.execute(exec, downloadsRoot: config.downloadsRoot, stagingFolder: config.stagingFolder, host: config.host)
            let data = (try? JSONEncoder().encode(result)) ?? Data()
            sendResponse(fd, status: 200, contentType: "application/json; charset=utf-8", body: data)
        default:
            sendJSONError(fd, status: 404, message: "not found")
        }
    }

    /// Reads one request: headers within `readTimeout` of the first byte wait, the body within a further allowance
    /// that grows with its declared length.
    static func readRequest(_ fd: Int32, readTimeout: Duration) -> ReadResult {
        let started = ContinuousClock.now
        let separator = Data([13, 10, 13, 10])
        var buffer = Data()
        var headerEnd: Range<Data.Index>?
        while headerEnd == nil {
            switch POSIXIO.readChunk(fd: fd, maxBytes: 65536, deadline: started + readTimeout) {
            case .ok(let chunk):
                guard !chunk.isEmpty else { return buffer.isEmpty ? .closed : .error(400, "unexpected end of request") }
                buffer.append(chunk)
            case .timedOut: return .error(408, "request timed out")
            case .failed, .tooLarge: return .closed
            }
            headerEnd = buffer.range(of: separator)
            if (headerEnd?.lowerBound ?? buffer.count) > RemoteBridge.maxHeaderBytes {
                return .error(431, "request headers too large")
            }
        }
        guard let range = headerEnd else { return .error(400, "malformed HTTP headers") }

        let head: (method: String, path: String, headers: [String: String])
        switch parseHead(String(decoding: buffer[..<range.lowerBound], as: UTF8.self)) {
        case .success(let parsed): head = parsed
        case .failure(let problem): return .error(problem.status, problem.message)
        }

        let contentLength: Int
        if let raw = head.headers["content-length"] {
            guard !raw.isEmpty, raw.utf8.count <= 12, raw.allSatisfy({ $0.isASCII && $0.isNumber }), let parsed = Int(raw) else {
                return .error(400, "invalid Content-Length")
            }
            guard parsed <= RemoteBridge.maxHTTPBodyBytes else { return .error(413, "request body too large") }
            contentLength = parsed
        } else if head.method == "POST" {
            return .error(411, "POST needs a Content-Length")
        } else {
            contentLength = 0
        }

        let allowance = readTimeout + .seconds(contentLength / minBodyBytesPerSecond)
        var body = Data(buffer[range.upperBound...])
        while body.count < contentLength {
            switch POSIXIO.readChunk(fd: fd, maxBytes: min(65536, contentLength - body.count), deadline: started + allowance) {
            case .ok(let chunk):
                guard !chunk.isEmpty else { return .error(400, "truncated request body") }
                body.append(chunk)
            case .timedOut: return .error(408, "request body timed out")
            case .failed, .tooLarge: return .closed
            }
        }
        if body.count > contentLength { body = body.prefix(contentLength) }
        return .ok(HTTPRequest(method: head.method, path: head.path, headers: head.headers, body: body))
    }

    struct HeadProblem: Error {
        let status: Int
        let message: String
    }

    /// The request line and headers, with header names lowercased. Refuses folded lines, names with spaces,
    /// duplicate security headers and any Transfer-Encoding, which could make a proxy and this server read the body
    /// differently.
    static func parseHead(_ text: String) -> Result<(method: String, path: String, headers: [String: String]), HeadProblem> {
        let lines = text.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, parts[1].hasPrefix("/"), parts[2].hasPrefix("HTTP/1.") else {
            return .failure(HeadProblem(status: 400, message: "malformed request line"))
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), line.first.map({ !$0.isWhitespace }) == true else {
                return .failure(HeadProblem(status: 400, message: "malformed header line"))
            }
            let name = line[..<colon].lowercased()
            guard !name.contains(where: \.isWhitespace) else {
                return .failure(HeadProblem(status: 400, message: "malformed header name"))
            }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if name == "transfer-encoding" {
                return .failure(HeadProblem(status: 400, message: "Transfer-Encoding is not supported; send Content-Length"))
            }
            if let existing = headers[name] {
                guard !singletonHeaders.contains(name) else {
                    return .failure(HeadProblem(status: 400, message: "duplicate \(name) header"))
                }
                headers[name] = existing + ", " + value
            } else {
                headers[name] = value
            }
        }
        return .success((String(parts[0]), String(parts[1]), headers))
    }

    private static func sendJSONError(_ fd: Int32, status: Int, message: String) {
        let body = (try? JSONSerialization.data(withJSONObject: ["ok": false, "error": message])) ?? Data()
        sendResponse(fd, status: status, contentType: "application/json; charset=utf-8", body: body)
    }

    private static let reasons = [
        200: "OK", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found", 408: "Request Timeout",
        411: "Length Required", 413: "Payload Too Large", 431: "Request Header Fields Too Large", 503: "Service Unavailable",
    ]

    private static func sendResponse(_ fd: Int32, status: Int, contentType: String, body: Data) {
        let header = "HTTP/1.1 \(status) \(reasons[status] ?? "Error")\r\n"
            + "Content-Type: \(contentType)\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Connection: close\r\n"
            + "X-Content-Type-Options: nosniff\r\n"
            + "\r\n"
        if status != 503 { POSIXIO.setTimeouts(fd, seconds: 30) }
        _ = try? POSIXIO.writeAll(fd: fd, data: Data(header.utf8))
        _ = try? POSIXIO.writeAll(fd: fd, data: body)
    }
}
