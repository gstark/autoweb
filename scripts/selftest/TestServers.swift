import Darwin
import Foundation
import Network

// A one-request-per-connection HTTP/1.1 server on 127.0.0.1. Every reply closes its connection, so stopping the
// server leaves Chrome no kept-alive socket to reuse.
final class TestHTTPServer: @unchecked Sendable {
    typealias Reply = (status: String, body: String, contentType: String)
    typealias Handler = (_ requestLine: String, _ headers: [String: String], _ body: Data) -> Reply

    /// A larger Content-Length is answered without its body instead of buffering it.
    private static let maxBody = 16 << 20

    private let queue: DispatchQueue
    private let listener: NWListener
    private let respond: Handler
    private let delay: (String) -> TimeInterval
    private let lock = NSLock()
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var recorded: [String] = []
    private(set) var port = 0
    /// Extra header lines for a request's reply, such as a 401's WWW-Authenticate or a 302's Location.
    var extraHeaders: (_ requestLine: String) -> [String] = { _ in [] }
    /// Every reply's Cache-Control. `no-store` keeps Chrome from reusing a page; nil leaves the header out, which a
    /// back-forward cache check needs, because Chrome may keep a `no-store` page out of that cache.
    var cacheControl: String? = "no-store"

    // respond gets the request line, such as "GET /?b=a1 HTTP/1.1".
    convenience init(name: String, respond: @escaping (String) -> Reply) throws {
        try self.init(name: name, respond: { line, _, _ in respond(line) })
    }

    // respondWithHeaders also gets the request headers, keyed by lowercased name.
    convenience init(name: String, delay: @escaping (String) -> TimeInterval,
                     respondWithHeaders: @escaping (_ requestLine: String, _ headers: [String: String]) -> Reply) throws {
        try self.init(name: name, delay: delay, respond: { line, headers, _ in respondWithHeaders(line, headers) })
    }

    // respond gets the request line, the headers keyed by lowercased name, and the body that Content-Length names.
    // delay holds a reply back for that many seconds without blocking other requests, so a slow page cannot stall
    // the server.
    init(name: String, delay: @escaping (String) -> TimeInterval = { _ in 0 }, respond: @escaping Handler) throws {
        queue = DispatchQueue(label: "autoweb.selftest.\(name)")
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
        self.respond = respond
        self.delay = delay
    }

    var requests: [String] {
        lock.withLock { recorded }
    }

    func record(_ entry: String) {
        lock.withLock { recorded.append(entry) }
    }

    func start() throws {
        let ready = DispatchSemaphore(value: 0)
        var failure: Error?
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                ready.signal()
            case .failed(let error):
                failure = error
                ready.signal()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)
        let timedOut = ready.wait(timeout: .now() + 5) == .timedOut
        // A later state change must not signal a semaphore nobody waits on, and the handler must not outlive start().
        queue.sync { listener.stateUpdateHandler = nil }
        if timedOut {
            throw CDPError.timeout("listener did not become ready")
        }
        if let failure {
            throw failure
        }
        port = Int(listener.port?.rawValue ?? 0)
    }

    // Cancels the listener and every open connection, then waits until the port refuses connections.
    func stop() -> Bool {
        listener.cancel()
        let open = lock.withLock {
            defer { connections.removeAll() }
            return Array(connections.values)
        }
        for connection in open {
            connection.cancel()
        }
        return waitUntil(timeout: 3.0, pollInterval: 0.05) { !portAcceptsConnections(port) }
    }

    private func accept(_ connection: NWConnection) {
        lock.withLock { connections[ObjectIdentifier(connection)] = connection }
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.forget(connection)
            default:
                break
            }
        }
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func forget(_ connection: NWConnection) {
        _ = lock.withLock { connections.removeValue(forKey: ObjectIdentifier(connection)) }
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data {
                buffer.append(data)
            }
            let ended = isComplete || error != nil
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if ended {
                    connection.cancel()
                } else {
                    self.receive(on: connection, buffer: buffer)
                }
                return
            }
            let head = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
            let lines = head.components(separatedBy: "\r\n")
            let requestLine = lines.first ?? ""
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            let body = Data(buffer[end.upperBound...])
            let length = min(Int(headers["content-length"] ?? "") ?? 0, Self.maxBody)
            // A POST body can come in later packets than its headers.
            if body.count < length, !ended {
                self.receive(on: connection, buffer: buffer)
                return
            }
            let reply = self.respond(requestLine, headers, body.prefix(max(length, 0)))
            let wait = self.delay(requestLine)
            let extra = self.extraHeaders(requestLine)
            if wait > 0 {
                self.queue.asyncAfter(deadline: .now() + wait) { self.reply(on: connection, reply, extra: extra) }
            } else {
                self.reply(on: connection, reply, extra: extra)
            }
        }
    }

    private func reply(on connection: NWConnection, _ reply: Reply, extra: [String]) {
        let body = Data(reply.body.utf8)
        var lines = ["HTTP/1.1 \(reply.status)"]
        lines.append(contentsOf: extra)
        lines.append(contentsOf: [
            "Content-Type: \(reply.contentType)",
            "Content-Length: \(body.count)",
        ])
        if let cacheControl { lines.append("Cache-Control: \(cacheControl)") }
        lines.append(contentsOf: [
            "Connection: close",
            "",
            "",
        ])
        let head = lines.joined(separator: "\r\n")
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

/// The path and query items of a request line such as "GET /page?b=a1 HTTP/1.1".
func requestTarget(_ requestLine: String) -> (path: String, query: [String: String]) {
    let parts = requestLine.split(separator: " ")
    let target = parts.count == 3 ? URLComponents(string: String(parts[1])) : nil
    let query = (target?.queryItems ?? []).reduce(into: [String: String]()) { $0[$1.name] = $1.value ?? "" }
    return (target?.path ?? "", query)
}

func portAcceptsConnections(_ port: Int) -> Bool {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(UInt16(port).bigEndian)
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let res = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    return res == 0
}

let htmlType = "text/html; charset=utf-8"

// Serves a small page for every GET, plus the extension test page and optionally testpage.html. Cookie and storage
// checks run on this origin; Chrome sends loopback requests direct even when a proxy is set, so it also works for
// the proxied profile.
//   /ext?b=<id>                  loads /autoweb-blocked.js?b=<id>, which the test extension's rule must block
//   /autoweb-blocked.js?b=<id>   sets window.blockedScriptRan and is recorded as "blocked-js <id>"
//   /testpage?b=<id>             serves testpage.html when testPagePath was given
//   anything else                titled "origin"
func makeOriginServer(testPagePath: String? = nil) throws -> TestHTTPServer {
    let testPageHTML = try testPagePath.map { try String(contentsOfFile: $0, encoding: .utf8) }
    // Weak, because the server holds this handler: a strong capture would keep every server alive for the whole run.
    weak var weakServer: TestHTTPServer?
    let server = try TestHTTPServer(name: "origin") { requestLine in
        let (path, query) = requestTarget(requestLine)
        let id = query["b"] ?? ""
        switch path {
        case "/ext":
            return ("200 OK", """
                <!doctype html><title>ext</title><p>ext</p>
                <script src="/autoweb-blocked.js?b=\(id)"></script>
                """, htmlType)
        case "/autoweb-blocked.js":
            weakServer?.record("blocked-js \(id)")
            return ("200 OK", "window.blockedScriptRan = true;", "text/javascript; charset=utf-8")
        case "/testpage":
            if let testPageHTML {
                return ("200 OK", testPageHTML, htmlType)
            }
            return ("404 Not Found", "no testpage configured", htmlType)
        default:
            return ("200 OK", "<!doctype html><title>origin</title><p>origin</p>", htmlType)
        }
    }
    weakServer = server
    try server.start()
    return server
}

// A fake HTTP proxy. It answers every absolute-URI request itself with a via-proxy page and records it, so a page
// that shows via-proxy went through it. It never connects anywhere: a CONNECT gets 502.
func makeProxyServer() throws -> TestHTTPServer {
    weak var weakServer: TestHTTPServer?
    let server = try TestHTTPServer(name: "proxy") { requestLine in
        let parts = requestLine.split(separator: " ")
        guard parts.count == 3 else {
            return ("400 Bad Request", "bad request", htmlType)
        }
        weakServer?.record("proxy \(parts[0]) \(parts[1])")
        if parts[0] == "CONNECT" {
            return ("502 Bad Gateway", "", htmlType)
        }
        if parts[1].hasPrefix("http://") {
            return ("200 OK", "<!doctype html><title>via-proxy</title><p>via-proxy</p>", htmlType)
        }
        return ("400 Bad Request", "not a proxy request", htmlType)
    }
    weakServer = server
    try server.start()
    return server
}
