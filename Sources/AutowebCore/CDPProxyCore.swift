import Foundation

/// Focus-safety and ownership policy for DevTools methods sent through Autoweb's CDP proxy or `autoweb cdp call`.
public enum CDPMethodPolicy: Sendable {
    /// Answered with `{}` without reaching Chrome so no client can raise the window or activate the app.
    public static let noOps: Set<String> = ["Page.bringToFront", "Target.activateTarget"]

    /// Answered with an error without reaching Chrome because Autoweb owns its tabs and its process.
    public static let refused: [String: String] = [
        "Target.createTarget": "Autoweb opens tabs itself: use autoweb tab new, then find the page in /json/list",
        "Browser.close": "Autoweb owns its browser: disconnect instead, or run autoweb quit",
    ]

    /// Returns a JSON-RPC reply to send directly back to the client if `payload` invokes a no-op or refused method,
    /// or `nil` if the message should be forwarded to Chrome unchanged.
    public static func intercept(payload: Data) -> Data? {
        guard let message = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              let method = message["method"] as? String,
              let id = message["id"], !(id is NSNull) else {
            return nil
        }
        var reply: [String: Any] = ["id": id]
        if noOps.contains(method) {
            reply["result"] = [String: Any]()
        } else if let reason = refused[method] {
            reply["error"] = ["code": -32000, "message": reason]
        } else {
            return nil
        }
        if let session = message["sessionId"] { reply["sessionId"] = session }
        return try? JSONSerialization.data(withJSONObject: reply)
    }
}

/// One HTTP/1.1 request or response head, parsed for loopback Host/Origin checks and WebSocket upgrades.
public struct CDPHTTPHead: Sendable, Equatable {
    public let raw: String
    public let method: String
    public let target: String
    public let statusCode: Int?
    /// Header names are lowercased so lookups are case-insensitive per RFC 9110.
    public let headers: [String: String]

    public init?(_ raw: String) {
        let lines = raw.components(separatedBy: "\r\n")
        let first = lines.first?.split(separator: " ", maxSplits: 2).map(String.init) ?? []
        guard first.count >= 2 else { return nil }
        self.raw = raw
        method = first[0]
        target = first[1]
        statusCode = first[0].hasPrefix("HTTP/") ? Int(first[1]) : nil
        var parsed: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            parsed[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        headers = parsed
    }

    /// Rejects non-loopback or malformed Host headers to prevent DNS rebinding attacks against the local proxy.
    public static func isLoopbackHost(_ host: String?) -> Bool {
        guard let host, !host.isEmpty else { return false }
        if host.hasPrefix("[") {
            guard let close = host.firstIndex(of: "]") else { return false }
            let inside = host[host.index(after: host.startIndex)..<close]
            guard inside == "::1" else { return false }
            let rest = host[host.index(after: close)...]
            if rest.isEmpty { return true }
            guard rest.hasPrefix(":") else { return false }
            return isValidPort(rest.dropFirst())
        }
        if host == "::1" { return true }
        let parts = host.split(separator: ":", omittingEmptySubsequences: false)
        switch parts.count {
        case 1:
            let name = parts[0].lowercased()
            return name == "127.0.0.1" || name == "localhost"
        case 2:
            let name = parts[0].lowercased()
            return (name == "127.0.0.1" || name == "localhost") && isValidPort(parts[1])
        default:
            return false
        }
    }

    /// A browser web page always sends an Origin header on WebSocket upgrades; native CDP clients do not.
    public static func isAllowedWebSocketOrigin(_ origin: String?) -> Bool {
        origin == nil
    }

    private static func isValidPort(_ port: Substring) -> Bool {
        guard !port.isEmpty, port.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = UInt16(port), value > 0 else {
            return false
        }
        return true
    }
}

/// Framing and protocol errors that require closing the WebSocket relay connection.
public enum CDPFrameError: Error, Equatable, Sendable {
    case frameTooLarge
    case messageTooLarge
    case unexpectedContinuation
    case fragmentedControlFrame
    case interleavedDataFrame
}

/// One WebSocket frame (RFC 6455) with its original wire bytes preserved for lossless forwarding.
public struct CDPWebSocketFrame: Sendable, Equatable {
    public let raw: Data
    public let fin: Bool
    public let opcode: UInt8
    /// Unmasked payload when decoded; empty when `decode` was false or for frames whose payload is not inspected.
    public let payload: Data

    public init(raw: Data, fin: Bool, opcode: UInt8, payload: Data) {
        self.raw = raw
        self.fin = fin
        self.opcode = opcode
        self.payload = payload
    }

    public var isFinalText: Bool { fin && opcode == 1 }
    public var isControl: Bool { opcode >= 8 }

    /// Encodes an unmasked, unfragmented server text frame (RFC 6455 §5.2).
    public static func text(_ payload: Data) -> Data {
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
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((UInt64(payload.count) >> UInt64(shift)) & 0xff))
            }
        }
        return frame + payload
    }
}

/// Streams raw TCP bytes from one side of a WebSocket into whole RFC 6455 frames with bounded memory and overflow-safe
/// length parsing.
public struct CDPFrameBuffer: Sendable {
    /// 64 MB: large enough for full-page CDP screenshots and DOM snapshots, small enough to prevent unbounded OOM.
    public static let defaultMaxFrameBytes = 64 << 20

    public let maxFrameBytes: Int
    private var data = Data()
    private var readOffset = 0

    public init(maxFrameBytes: Int = CDPFrameBuffer.defaultMaxFrameBytes) {
        self.maxFrameBytes = max(0, maxFrameBytes)
    }

    public var bufferedByteCount: Int {
        data.count - readOffset
    }

    public mutating func append(_ bytes: Data) {
        guard !bytes.isEmpty else { return }
        data.append(bytes)
    }

    /// Returns the next complete frame, `nil` if more bytes are needed, or throws `CDPFrameError.frameTooLarge` if the
    /// declared payload length exceeds `maxFrameBytes`.
    public mutating func next(decode: Bool = true) throws -> CDPWebSocketFrame? {
        let available = data.count - readOffset
        guard available >= 2 else { return nil }
        let base = data.startIndex + readOffset
        let b0 = data[base]
        let b1 = data[base + 1]
        let fin = (b0 & 0x80) != 0
        let opcode = b0 & 0x0f
        let masked = (b1 & 0x80) != 0

        var length = UInt64(b1 & 0x7f)
        var headerLen = 2
        if length == 126 {
            guard available >= 4 else { return nil }
            length = UInt64(data[base + 2]) << 8 | UInt64(data[base + 3])
            headerLen = 4
        } else if length == 127 {
            guard available >= 10 else { return nil }
            var extended: UInt64 = 0
            for index in 2..<10 {
                extended = (extended << 8) | UInt64(data[base + index])
            }
            length = extended
            headerLen = 10
        }

        // Validate against maxFrameBytes in UInt64 BEFORE converting to Int or adding headerLen so a crafted 64-bit
        // length (e.g. UInt64.max or > Int.max) can never overflow or trap.
        guard length <= UInt64(maxFrameBytes) else {
            throw CDPFrameError.frameTooLarge
        }

        let maskOffset = headerLen
        if masked { headerLen += 4 }
        let payloadLen = Int(length)
        guard available >= headerLen, available - headerLen >= payloadLen else { return nil }

        let frameLen = headerLen + payloadLen
        let raw = Data(data[base..<(base + frameLen)])
        readOffset += frameLen
        compactIfNeeded()

        // Decode text (opcode 1) and continuation (opcode 0) frames so fragmented JSON messages can be reassembled.
        guard decode, opcode == 1 || opcode == 0 else {
            return CDPWebSocketFrame(raw: raw, fin: fin, opcode: opcode, payload: Data())
        }

        var payload = [UInt8](raw[(raw.startIndex + headerLen)...])
        if masked {
            let maskBase = raw.startIndex + maskOffset
            let m0 = raw[maskBase]
            let m1 = raw[maskBase + 1]
            let m2 = raw[maskBase + 2]
            let m3 = raw[maskBase + 3]
            for index in payload.indices {
                switch index & 3 {
                case 0: payload[index] ^= m0
                case 1: payload[index] ^= m1
                case 2: payload[index] ^= m2
                default: payload[index] ^= m3
                }
            }
        }
        return CDPWebSocketFrame(raw: raw, fin: fin, opcode: opcode, payload: Data(payload))
    }

    /// Compacts the consumed prefix lazily to avoid O(N^2) copying when many small frames arrive in one chunk.
    private mutating func compactIfNeeded() {
        if readOffset == data.count {
            data.removeAll(keepingCapacity: data.count <= 65536)
            readOffset = 0
        } else if readOffset >= 65536 && readOffset * 2 >= data.count {
            data.removeSubrange(data.startIndex..<(data.startIndex + readOffset))
            readOffset = 0
        }
    }
}

/// Output of `CDPClientMessageAssembler.ingest(_:)`.
public enum CDPClientAction: Sendable, Equatable {
    /// Send a synthetic unmasked server text frame directly back to the client.
    case replyToClient(Data)
    /// Forward one or more raw client frames to upstream CEF in order.
    case forwardToUpstream([Data])
}

/// Reassembles fragmented client WebSocket text messages (RFC 6455 §5.4) so blocked CDP methods cannot bypass
/// `CDPMethodPolicy` by splitting a JSON request across continuation frames.
public struct CDPClientMessageAssembler: Sendable {
    public static let defaultMaxMessageBytes = 64 << 20

    public let maxMessageBytes: Int
    private var inFlight: InFlight = .none

    private enum InFlight: Sendable {
        case none
        case text(payload: Data, rawFrames: [Data])
        case other
    }

    public init(maxMessageBytes: Int = CDPClientMessageAssembler.defaultMaxMessageBytes) {
        self.maxMessageBytes = max(0, maxMessageBytes)
    }

    /// Processes one client frame. Returns `nil` while buffering a fragmented text message, `.replyToClient` when a
    /// complete message is intercepted, or `.forwardToUpstream` when frames should be sent to CEF.
    public mutating func ingest(_ frame: CDPWebSocketFrame) throws -> CDPClientAction? {
        // RFC 6455 §5.5: Control frames (opcode >= 8) MUST NOT be fragmented and MAY be interleaved inside a
        // fragmented data message.
        if frame.isControl {
            guard frame.fin else { throw CDPFrameError.fragmentedControlFrame }
            return .forwardToUpstream([frame.raw])
        }

        // Continuation frame (opcode 0) belongs to the currently in-flight fragmented message.
        if frame.opcode == 0 {
            switch inFlight {
            case .none:
                throw CDPFrameError.unexpectedContinuation
            case .other:
                if frame.fin { inFlight = .none }
                return .forwardToUpstream([frame.raw])
            case .text(var payload, var rawFrames):
                guard maxMessageBytes - payload.count >= frame.payload.count else {
                    inFlight = .none
                    throw CDPFrameError.messageTooLarge
                }
                payload.append(frame.payload)
                rawFrames.append(frame.raw)
                if frame.fin {
                    inFlight = .none
                    if let reply = CDPMethodPolicy.intercept(payload: payload) {
                        return .replyToClient(CDPWebSocketFrame.text(reply))
                    }
                    return .forwardToUpstream(rawFrames)
                }
                inFlight = .text(payload: payload, rawFrames: rawFrames)
                return nil
            }
        }

        // Starting a new data frame while a previous fragmented message is unfinished violates RFC 6455 §5.4.
        if case .none = inFlight {
            // ok
        } else {
            throw CDPFrameError.interleavedDataFrame
        }

        if frame.opcode == 1 {
            guard frame.payload.count <= maxMessageBytes else {
                throw CDPFrameError.messageTooLarge
            }
            if frame.fin {
                if let reply = CDPMethodPolicy.intercept(payload: frame.payload) {
                    return .replyToClient(CDPWebSocketFrame.text(reply))
                }
                return .forwardToUpstream([frame.raw])
            }
            inFlight = .text(payload: frame.payload, rawFrames: [frame.raw])
            return nil
        }

        // Non-text data frame (e.g. binary opcode 2): CDP commands are JSON text, so forward immediately while
        // tracking fragmentation state.
        if !frame.fin { inFlight = .other }
        return .forwardToUpstream([frame.raw])
    }
}
