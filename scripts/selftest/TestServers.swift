import Darwin
import Foundation
import Network

// A one-request-per-connection HTTP/1.1 server on 127.0.0.1. Every reply closes its connection, so stopping the
// server leaves Chrome no kept-alive socket to reuse.
final class TestHTTPServer: @unchecked Sendable {
    typealias Reply = (status: String, body: String, contentType: String)

    private let queue: DispatchQueue
    private let listener: NWListener
    private let respond: (_ requestLine: String, _ headers: [String: String]) -> Reply
    private let delay: (String) -> TimeInterval
    private let lock = NSLock()
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var recorded: [String] = []
    private(set) var port = 0
    /// Extra header lines for a request's reply, such as a 401's WWW-Authenticate or a 302's Location.
    var extraHeaders: (_ requestLine: String) -> [String] = { _ in [] }

    // respond gets the request line, such as "GET /?b=a1 HTTP/1.1".
    convenience init(name: String, respond: @escaping (String) -> Reply) throws {
        try self.init(name: name, delay: { _ in 0 }, respondWithHeaders: { line, _ in respond(line) })
    }

    // respondWithHeaders also gets the request headers, keyed by lowercased name. delay holds a reply back for that
    // many seconds without blocking other requests, so a slow page cannot stall the server.
    init(name: String, delay: @escaping (String) -> TimeInterval,
         respondWithHeaders: @escaping (_ requestLine: String, _ headers: [String: String]) -> Reply) throws {
        queue = DispatchQueue(label: "autoweb.selftest.\(name)")
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
        self.respond = respondWithHeaders
        self.delay = delay
    }

    var requests: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func record(_ entry: String) {
        lock.lock()
        recorded.append(entry)
        lock.unlock()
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
        if ready.wait(timeout: .now() + 5) == .timedOut {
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
        lock.lock()
        let open = Array(connections.values)
        connections.removeAll()
        lock.unlock()
        for connection in open {
            connection.cancel()
        }
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if !portAcceptsConnections(port) {
                return true
            }
            usleep(50_000)
        }
        return false
    }

    private func accept(_ connection: NWConnection) {
        lock.lock()
        connections[ObjectIdentifier(connection)] = connection
        lock.unlock()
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
        lock.lock()
        connections.removeValue(forKey: ObjectIdentifier(connection))
        lock.unlock()
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data {
                buffer.append(data)
            }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
                let lines = head.components(separatedBy: "\r\n")
                let requestLine = lines.first ?? ""
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { continue }
                    headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                }
                let reply = self.respond(requestLine, headers)
                let wait = self.delay(requestLine)
                let extra = self.extraHeaders(requestLine)
                if wait > 0 {
                    self.queue.asyncAfter(deadline: .now() + wait) { self.reply(on: connection, reply, extra: extra) }
                } else {
                    self.reply(on: connection, reply, extra: extra)
                }
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                self.receive(on: connection, buffer: buffer)
            }
        }
    }

    private func reply(on connection: NWConnection, _ reply: Reply, extra: [String]) {
        let body = Data(reply.body.utf8)
        let head = "HTTP/1.1 \(reply.status)\r\n"
            + extra.map { $0 + "\r\n" }.joined()
            + "Content-Type: \(reply.contentType)\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Cache-Control: no-store\r\n"
            + "Connection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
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
func makeOriginServer(testPagePath: String? = nil) throws -> TestHTTPServer {
    let testPageHTML = try testPagePath.map { try String(contentsOfFile: $0, encoding: .utf8) }
    var server: TestHTTPServer?
    server = try TestHTTPServer(name: "origin") { requestLine in
        let parts = requestLine.split(separator: " ")
        let target = parts.count == 3 ? URLComponents(string: String(parts[1])) : nil
        let id = target?.queryItems?.first(where: { $0.name == "b" })?.value ?? ""
        switch target?.path {
        case "/ext":
            return ("200 OK", """
                <!doctype html><title>ext</title><p>ext</p>
                <script src="/autoweb-blocked.js?b=\(id)"></script>
                """, htmlType)
        case "/autoweb-blocked.js":
            server?.record("blocked-js \(id)")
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
    try server!.start()
    return server!
}

// A fake HTTP proxy. It answers every absolute-URI request itself with a via-proxy page and records it, so a page
// that shows via-proxy went through it. It never connects anywhere: a CONNECT gets 502.
func makeProxyServer() throws -> TestHTTPServer {
    var server: TestHTTPServer?
    server = try TestHTTPServer(name: "proxy") { requestLine in
        let parts = requestLine.split(separator: " ")
        guard parts.count == 3 else {
            return ("400 Bad Request", "bad request", htmlType)
        }
        server?.record("proxy \(parts[0]) \(parts[1])")
        if parts[0] == "CONNECT" {
            return ("502 Bad Gateway", "", htmlType)
        }
        if parts[1].hasPrefix("http://") {
            return ("200 OK", "<!doctype html><title>via-proxy</title><p>via-proxy</p>", htmlType)
        }
        return ("400 Bad Request", "not a proxy request", htmlType)
    }
    try server!.start()
    return server!
}
