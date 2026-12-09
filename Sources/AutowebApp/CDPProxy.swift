import AutowebCore
import Darwin
import Foundation
import Network

/// One Autoweb tab as the proxy reports it next to its DevTools target.
struct CDPTabInfo: Sendable {
    let workspace: String
    let tabID: Int
}

/// The DevTools endpoint that agents and Playwright's `connectOverCDP` use. CEF's own debugging port listens on a
/// loopback port that only this proxy names; the proxy listens on another and stands between the two:
///
/// - `/json/version`, `/json/list` (`/json`) and `/json/protocol` come from CEF with every WebSocket URL pointing back
///   at the proxy. `/json/list` lists Autoweb's tabs with `autowebWorkspace` and `autowebTabId`; `?workspace=<name>`
///   keeps one workspace's tabs. Other `/json/*` endpoints (new, activate, close) are refused: they open, raise or
///   close tabs behind Autoweb's back.
/// - `/devtools/...` WebSockets relay both ways, one whole frame at a time. A client's `Page.bringToFront` or
///   `Target.activateTarget` gets `{}` at once and never reaches Chrome, so no client can raise the window or
///   activate the app. `Target.createTarget` and `Browser.close` are refused: Autoweb owns its tabs and its process.
///
/// It accepts only a loopback Host (no DNS rebinding) and no WebSocket with an Origin (no web page).
final class CDPProxy: @unchecked Sendable {
    typealias TabMap = @Sendable () async -> [String: CDPTabInfo]

    let upstreamPort: Int
    private(set) var port = 0
    private let listener: NWListener
    private let queue = DispatchQueue(label: "autoweb.cdp-proxy")
    private let tabs: TabMap
    private let stateFile: URL
    private let lock = NSLock()
    private var browserPathValue: String?
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        // CEF's port is loopback; a system proxy must never see it.
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 10
        return URLSession(configuration: configuration)
    }()

    /// Methods answered with `{}` without reaching Chrome.
    static let noOps: Set<String> = ["Page.bringToFront", "Target.activateTarget"]
    /// Methods answered with an error without reaching Chrome.
    static let refused: [String: String] = [
        "Target.createTarget": "Autoweb opens tabs itself: use autoweb tab new, then find the page in /json/list",
        "Browser.close": "Autoweb owns its browser: disconnect instead, or run autoweb quit",
    ]

    /// `/devtools/browser/<id>` once CEF has answered `/json/version`.
    var browserPath: String? {
        lock.lock()
        defer { lock.unlock() }
        return browserPathValue
    }

    var url: String { "http://127.0.0.1:\(port)" }
    var browserWebSocketURL: String? { browserPath.map { "ws://127.0.0.1:\(port)\($0)" } }
    func pageWebSocketURL(_ targetID: String) -> String { "ws://127.0.0.1:\(port)/devtools/page/\(targetID)" }

    private init(upstreamPort: Int, stateFile: URL, tabs: @escaping TabMap) throws {
        self.upstreamPort = upstreamPort
        self.stateFile = stateFile
        self.tabs = tabs
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    /// Listens on an ephemeral loopback port and writes `<root>/cdp.json` (0600).
    static func start(upstreamPort: Int, stateFile: URL, tabs: @escaping TabMap) throws -> CDPProxy {
        let proxy = try CDPProxy(upstreamPort: upstreamPort, stateFile: stateFile, tabs: tabs)
        try proxy.listen()
        try proxy.writeState()
        // CEF opens its port while it starts; the browser's WebSocket path is known only once it answers.
        Task.detached { await proxy.learnBrowserPath() }
        return proxy
    }

    /// A loopback port that nothing listens on right now, for CEF's own debugging server.
    static func freeLoopbackPort() -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { raw in
                bind(fd, raw, length) == 0 && getsockname(fd, raw, &length) == 0
            }
        }
        return bound ? Int(UInt16(bigEndian: address.sin_port)) : nil
    }

    func stop() {
        listener.cancel()
        lock.lock()
        let open = Array(connections.values)
        connections = [:]
        lock.unlock()
        open.forEach { $0.cancel() }
        unlink(stateFile.path)
    }

    // MARK: Startup

    private func listen() throws {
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
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success else { throw Failure("the CDP proxy did not start within 5 s") }
        if let failure { throw Failure("the CDP proxy could not listen: \(failure)") }
        guard let port = listener.port?.rawValue else { throw Failure("the CDP proxy has no port") }
        self.port = Int(port)
        listener.stateUpdateHandler = nil
    }

    private func writeState() throws {
        var state: [String: Any] = ["port": port, "url": url]
        if let ws = browserWebSocketURL { state["wsUrl"] = ws }
        let data = try JSONSerialization.data(withJSONObject: state, options: [.sortedKeys, .withoutEscapingSlashes])
        try PrivateFile.write(data, toPath: stateFile.path)
    }

    private func learnBrowserPath() async {
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            if let version = try? await upstreamJSON("/json/version") as? [String: Any],
               let ws = version["webSocketDebuggerUrl"] as? String, let path = URLComponents(string: ws)?.path {
                setBrowserPath(path)
                try? writeState()
                return
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    private func setBrowserPath(_ path: String) {
        lock.lock()
        browserPathValue = path
        lock.unlock()
    }

    // MARK: Connections

    private func track(_ connection: NWConnection) {
        lock.lock()
        connections[ObjectIdentifier(connection)] = connection
        lock.unlock()
    }

    private func forget(_ connection: NWConnection) {
        lock.lock()
        connections[ObjectIdentifier(connection)] = nil
        lock.unlock()
    }

    private func accept(_ connection: NWConnection) {
        track(connection)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.forget(connection)
            default: break
            }
        }
        connection.start(queue: queue)
        readHead(connection, buffer: Data()) { [weak self] head, rest in
            guard let self else { return connection.cancel() }
            guard let head else { return connection.cancel() }
            self.route(head, rest: rest, on: connection)
        }
    }

    /// Reads up to the blank line that ends an HTTP head, 64 KB at most.
    private func readHead(_ connection: NWConnection, buffer: Data, _ done: @escaping (HTTPHead?, Data) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = HTTPHead(String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self))
                return done(head, Data(buffer[end.upperBound...]))
            }
            if error != nil || isComplete || buffer.count > 65536 { return done(nil, Data()) }
            self?.readHead(connection, buffer: buffer, done)
        }
    }

    private func route(_ head: HTTPHead, rest: Data, on connection: NWConnection) {
        guard isLoopbackHost(head.headers["host"]) else {
            return respond(connection, status: "403 Forbidden", body: "Host must be 127.0.0.1 or localhost\n")
        }
        guard head.method == "GET" || head.method == "PUT" else {
            return respond(connection, status: "405 Method Not Allowed", body: "\n")
        }
        let components = URLComponents(string: head.target)
        let path = components?.path ?? head.target
        if path.hasPrefix("/devtools/") {
            guard head.headers["upgrade"]?.lowercased() == "websocket", let key = head.headers["sec-websocket-key"] else {
                return respond(connection, status: "400 Bad Request", body: "expected a WebSocket upgrade\n")
            }
            // A web page always sends Origin; CDP clients do not. Chrome refuses such pages as well.
            guard head.headers["origin"] == nil else {
                return respond(connection, status: "403 Forbidden", body: "WebSocket connections with an Origin are refused\n")
            }
            return relay(connection, path: path, key: key, rest: rest)
        }
        let trimmed = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        let workspace = components?.queryItems?.first { $0.name == "workspace" }?.value
        Task.detached { [self] in
            do {
                let body: Any
                switch trimmed {
                case "/json/version":
                    body = try await version()
                case "/json/list", "/json":
                    body = try await list(workspace: workspace)
                case "/json/protocol":
                    body = try await upstreamJSON("/json/protocol")
                default:
                    let message = trimmed.hasPrefix("/json/")
                        ? "Autoweb's CDP proxy does not open, raise or close tabs; use the autoweb CLI\n" : "not found\n"
                    return respond(connection, status: "404 Not Found", body: message)
                }
                let data = try JSONSerialization.data(withJSONObject: body, options: [.prettyPrinted, .withoutEscapingSlashes])
                respond(connection, status: "200 OK", body: String(decoding: data, as: UTF8.self), type: "application/json; charset=UTF-8")
            } catch {
                respond(connection, status: "502 Bad Gateway", body: "CEF's DevTools server did not answer: \(error)\n")
            }
        }
    }

    private func isLoopbackHost(_ host: String?) -> Bool {
        guard let host else { return false }
        let name: Substring
        if host.hasPrefix("[") {
            name = host.split(separator: "]").first.map { $0.dropFirst() } ?? ""
        } else {
            name = host.split(separator: ":").first ?? ""
        }
        return ["127.0.0.1", "localhost", "::1"].contains(name.lowercased())
    }

    private func respond(_ connection: NWConnection, status: String, body: String, type: String = "text/plain; charset=UTF-8") {
        let bytes = Data(body.utf8)
        let head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(bytes.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + bytes, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: JSON endpoints

    private func upstreamJSON(_ path: String) async throws -> Any {
        let url = URL(string: "http://127.0.0.1:\(upstreamPort)\(path)")!
        let (data, _) = try await Self.session.data(from: url)
        return try JSONSerialization.jsonObject(with: data)
    }

    private func version() async throws -> [String: Any] {
        guard var version = try await upstreamJSON("/json/version") as? [String: Any] else { throw Failure("unexpected /json/version") }
        if let ws = version["webSocketDebuggerUrl"] as? String, let path = URLComponents(string: ws)?.path {
            version["webSocketDebuggerUrl"] = "ws://127.0.0.1:\(port)\(path)"
        }
        return version
    }

    /// Autoweb's tabs and every non-page target (workers, extension service workers); pages that are not tabs stay out.
    private func list(workspace: String?) async throws -> [[String: Any]] {
        guard let targets = try await upstreamJSON("/json/list") as? [[String: Any]] else { throw Failure("unexpected /json/list") }
        let known = await tabs()
        return targets.compactMap { target -> [String: Any]? in
            guard let id = target["id"] as? String else { return nil }
            var target = target
            let info = known[id]
            if let info {
                target["autowebWorkspace"] = info.workspace
                target["autowebTabId"] = info.tabID
            }
            if let workspace, info?.workspace != workspace { return nil }
            if info == nil, target["type"] as? String == "page" { return nil }
            target["webSocketDebuggerUrl"] = pageWebSocketURL(id)
            // It points at CEF's own port.
            target["devtoolsFrontendUrl"] = nil
            return target
        }
    }

    // MARK: WebSocket relay

    private func relay(_ client: NWConnection, path: String, key: String, rest: Data) {
        let upstream = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(upstreamPort))!, using: .tcp)
        track(upstream)
        let pair = RelayPair(client: client, upstream: upstream)
        upstream.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                // The client's key, so CEF's Sec-WebSocket-Accept is the one the client expects. No extensions:
                // compressed frames could not be read.
                let handshake = "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(self?.upstreamPort ?? 0)\r\nUpgrade: websocket\r\n"
                    + "Connection: Upgrade\r\nSec-WebSocket-Key: \(key)\r\nSec-WebSocket-Version: 13\r\n\r\n"
                upstream.send(content: Data(handshake.utf8), completion: .contentProcessed { _ in })
                self?.readHead(upstream, buffer: Data()) { head, upstreamRest in
                    guard let head, head.statusCode == 101 else {
                        self?.respond(client, status: "502 Bad Gateway", body: "CEF refused the WebSocket for \(path)\n")
                        return upstream.cancel()
                    }
                    client.send(content: Data((head.raw + "\r\n\r\n").utf8), completion: .contentProcessed { _ in })
                    pair.start(clientRest: rest, upstreamRest: upstreamRest)
                }
            case .failed, .cancelled:
                self?.forget(upstream)
                pair.close()
            default:
                break
            }
        }
        upstream.start(queue: queue)
    }
}

/// One request or response head.
struct HTTPHead {
    let raw: String
    let method: String
    let target: String
    let statusCode: Int?
    /// Lowercased names.
    let headers: [String: String]

    init?(_ raw: String) {
        let lines = raw.components(separatedBy: "\r\n")
        let first = lines.first?.split(separator: " ", maxSplits: 2).map(String.init) ?? []
        guard first.count >= 2 else { return nil }
        self.raw = raw
        method = first[0]
        target = first[1]
        statusCode = first[0].hasPrefix("HTTP/") ? Int(first[1]) : nil
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        self.headers = headers
    }
}

/// A client's WebSocket and CEF's, relayed one whole frame at a time on the proxy's queue. Whole frames keep a reply
/// the proxy writes itself from landing inside a frame from CEF.
private final class RelayPair: @unchecked Sendable {
    private let client: NWConnection
    private let upstream: NWConnection
    private var fromClient = FrameBuffer()
    private var fromUpstream = FrameBuffer()
    private var closed = false

    init(client: NWConnection, upstream: NWConnection) {
        self.client = client
        self.upstream = upstream
        let tracking = client.stateUpdateHandler
        client.stateUpdateHandler = { [weak self] state in
            tracking?(state)
            switch state {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
    }

    func start(clientRest: Data, upstreamRest: Data) {
        fromClient.append(clientRest)
        fromUpstream.append(upstreamRest)
        drainClient()
        drainUpstream()
        pump(client) { [weak self] data in
            self?.fromClient.append(data)
            self?.drainClient()
        }
        pump(upstream) { [weak self] data in
            self?.fromUpstream.append(data)
            self?.drainUpstream()
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        client.cancel()
        upstream.cancel()
    }

    private func pump(_ connection: NWConnection, _ received: @escaping (Data) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty { received(data) }
            if isComplete || error != nil { return self.close() }
            self.pump(connection, received)
        }
    }

    private func drainUpstream() {
        while let frame = fromUpstream.next(decode: false) {
            client.send(content: frame.raw, completion: .contentProcessed { _ in })
        }
    }

    private func drainClient() {
        while let frame = fromClient.next() {
            if let reply = Self.answer(frame) {
                client.send(content: WebSocketFrame.text(reply), completion: .contentProcessed { _ in })
            } else {
                upstream.send(content: frame.raw, completion: .contentProcessed { _ in })
            }
        }
    }

    /// The reply the proxy gives itself, or nil to pass the message on.
    private static func answer(_ frame: WebSocketFrame) -> Data? {
        guard frame.isFinalText, let message = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
              let method = message["method"] as? String, let id = message["id"] else { return nil }
        var reply: [String: Any] = ["id": id]
        if CDPProxy.noOps.contains(method) {
            reply["result"] = [String: Any]()
        } else if let reason = CDPProxy.refused[method] {
            reply["error"] = ["code": -32000, "message": reason]
        } else {
            return nil
        }
        if let session = message["sessionId"] { reply["sessionId"] = session }
        return try? JSONSerialization.data(withJSONObject: reply)
    }
}

/// One WebSocket frame (RFC 6455) with its bytes as they came.
struct WebSocketFrame {
    let raw: Data
    let fin: Bool
    let opcode: UInt8
    /// Unmasked.
    let payload: Data

    var isFinalText: Bool { fin && opcode == 1 }

    /// An unmasked, unfragmented text frame, as a server sends one.
    static func text(_ payload: Data) -> Data {
        var frame = Data([0x81])
        switch payload.count {
        case ..<126:
            frame.append(UInt8(payload.count))
        case ..<65536:
            frame.append(126)
            frame.append(UInt8(payload.count >> 8))
            frame.append(UInt8(payload.count & 0xff))
        default:
            frame.append(127)
            for shift in stride(from: 56, through: 0, by: -8) { frame.append(UInt8((UInt64(payload.count) >> UInt64(shift)) & 0xff)) }
        }
        return frame + payload
    }
}

/// Bytes from one side of a WebSocket, cut into whole frames.
struct FrameBuffer {
    private var data = Data()

    mutating func append(_ bytes: Data) { data.append(bytes) }

    /// The next whole frame, or nil until more bytes arrive. With `decode`, a final text frame comes with its unmasked
    /// payload; no other frame does, because the relay reads nothing else.
    mutating func next(decode: Bool = true) -> WebSocketFrame? {
        let bytes = [UInt8](data.prefix(14))
        guard bytes.count >= 2 else { return nil }
        let masked = bytes[1] & 0x80 != 0
        var length = UInt64(bytes[1] & 0x7f)
        var offset = 2
        if length == 126 {
            guard bytes.count >= 4 else { return nil }
            length = UInt64(bytes[2]) << 8 | UInt64(bytes[3])
            offset = 4
        } else if length == 127 {
            guard bytes.count >= 10 else { return nil }
            length = bytes[2..<10].reduce(0) { $0 << 8 | UInt64($1) }
            offset = 10
        }
        let maskOffset = offset
        if masked { offset += 4 }
        guard UInt64(data.count) >= UInt64(offset) + length else { return nil }
        let start = data.startIndex
        let total = offset + Int(length)
        let raw = Data(data[start..<(start + total)])
        data = Data(data[(start + total)...])
        let fin = bytes[0] & 0x80 != 0, opcode = bytes[0] & 0x0f
        guard decode, fin, opcode == 1 else {
            return WebSocketFrame(raw: raw, fin: fin, opcode: opcode, payload: Data())
        }
        var payload = [UInt8](raw[(raw.startIndex + offset)...])
        if masked {
            let mask = [UInt8](raw[maskOffset..<(maskOffset + 4)])
            for index in payload.indices { payload[index] ^= mask[index & 3] }
        }
        return WebSocketFrame(raw: raw, fin: fin, opcode: opcode, payload: Data(payload))
    }
}
