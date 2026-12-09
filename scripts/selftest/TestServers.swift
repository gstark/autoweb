import Darwin
import Foundation
import Network

// A one-request-per-connection HTTP/1.1 server on 127.0.0.1. Every reply closes its connection, so stopping the
// server leaves Chrome no kept-alive socket to reuse.
final class TestHTTPServer: @unchecked Sendable {
    typealias Reply = (status: String, body: String)

    private let queue: DispatchQueue
    private let listener: NWListener
    private let respond: (String) -> Reply
    private let lock = NSLock()
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var recorded: [String] = []
    private(set) var port = 0

    // respond gets the request line, such as "GET /?b=a1 HTTP/1.1".
    init(name: String, respond: @escaping (String) -> Reply) throws {
        queue = DispatchQueue(label: "autoweb.selftest.\(name)")
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
        self.respond = respond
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
                let requestLine = head.components(separatedBy: "\r\n").first ?? ""
                self.reply(on: connection, self.respond(requestLine))
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                self.receive(on: connection, buffer: buffer)
            }
        }
    }

    private func reply(on connection: NWConnection, _ reply: Reply) {
        let body = Data(reply.body.utf8)
        let head = "HTTP/1.1 \(reply.status)\r\n"
            + "Content-Type: text/html; charset=utf-8\r\n"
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

// Serves the same small page for every GET. Cookie and storage checks run on this origin; Chrome sends loopback
// requests direct even when a proxy is set, so it also works for the proxied profile.
func makeOriginServer() throws -> TestHTTPServer {
    let server = try TestHTTPServer(name: "origin") { _ in
        ("200 OK", "<!doctype html><title>origin</title><p>origin</p>")
    }
    try server.start()
    return server
}

// A fake HTTP proxy. It answers every absolute-URI request itself with a via-proxy page and records it, so a page
// that shows via-proxy went through it. It never connects anywhere: a CONNECT gets 502.
func makeProxyServer() throws -> TestHTTPServer {
    var server: TestHTTPServer?
    server = try TestHTTPServer(name: "proxy") { requestLine in
        let parts = requestLine.split(separator: " ")
        guard parts.count == 3 else {
            return ("400 Bad Request", "bad request")
        }
        server?.record("proxy \(parts[0]) \(parts[1])")
        if parts[0] == "CONNECT" {
            return ("502 Bad Gateway", "")
        }
        if parts[1].hasPrefix("http://") {
            return ("200 OK", "<!doctype html><title>via-proxy</title><p>via-proxy</p>")
        }
        return ("400 Bad Request", "not a proxy request")
    }
    try server!.start()
    return server!
}
