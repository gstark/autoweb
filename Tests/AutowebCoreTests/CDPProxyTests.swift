import AutowebCore
import Foundation
import Testing

// MARK: - Helpers

/// Builds a client-style WebSocket frame (RFC 6455) for unit testing.
private func makeFrame(
    fin: Bool = true,
    opcode: UInt8 = 1,
    masked: Bool = true,
    mask: [UInt8] = [0x37, 0xfa, 0x21, 0x3d],
    payload: Data
) -> Data {
    var out = Data()
    out.append((fin ? 0x80 : 0x00) | (opcode & 0x0f))
    let maskBit: UInt8 = masked ? 0x80 : 0x00
    switch payload.count {
    case ..<126:
        out.append(maskBit | UInt8(payload.count))
    case ..<65536:
        out.append(maskBit | 126)
        out.append(UInt8(payload.count >> 8))
        out.append(UInt8(payload.count & 0xff))
    default:
        out.append(maskBit | 127)
        for shift in stride(from: 56, through: 0, by: -8) {
            out.append(UInt8((UInt64(payload.count) >> UInt64(shift)) & 0xff))
        }
    }
    if masked {
        out.append(contentsOf: mask)
        var bytes = [UInt8](payload)
        for i in bytes.indices { bytes[i] ^= mask[i & 3] }
        out.append(contentsOf: bytes)
    } else {
        out.append(payload)
    }
    return out
}

/// Decodes a single unmasked server text frame emitted by `CDPWebSocketFrame.text(_:)`.
private func decodeServerJSON(_ rawFrame: Data) throws -> [String: Any] {
    var buf = CDPFrameBuffer()
    buf.append(rawFrame)
    let frame = try #require(try buf.next())
    #expect(frame.fin)
    #expect(frame.opcode == 1)
    let obj = try JSONSerialization.jsonObject(with: frame.payload) as? [String: Any]
    return try #require(obj)
}

// MARK: - 1. CDPMethodPolicy

@Test func cdpMethodPolicyInterceptsNoOpsAndRefused() throws {
    let bringToFront = Data(#"{"id":1,"method":"Page.bringToFront"}"#.utf8)
    let reply1 = try #require(CDPMethodPolicy.intercept(payload: bringToFront))
    let json1 = try #require(try JSONSerialization.jsonObject(with: reply1) as? [String: Any])
    #expect(json1["id"] as? Int == 1)
    #expect((json1["result"] as? [String: Any])?.isEmpty == true)
    #expect(json1["sessionId"] == nil)

    let activate = Data(#"{"id":2,"method":"Target.activateTarget","sessionId":"sess-42"}"#.utf8)
    let reply2 = try #require(CDPMethodPolicy.intercept(payload: activate))
    let json2 = try #require(try JSONSerialization.jsonObject(with: reply2) as? [String: Any])
    #expect(json2["id"] as? Int == 2)
    #expect(json2["sessionId"] as? String == "sess-42")
    #expect((json2["result"] as? [String: Any])?.isEmpty == true)

    let createTarget = Data(#"{"id":3,"method":"Target.createTarget","params":{"url":"https://example.com"}}"#.utf8)
    let reply3 = try #require(CDPMethodPolicy.intercept(payload: createTarget))
    let json3 = try #require(try JSONSerialization.jsonObject(with: reply3) as? [String: Any])
    #expect(json3["id"] as? Int == 3)
    let err3 = try #require(json3["error"] as? [String: Any])
    #expect(err3["code"] as? Int == -32000)
    #expect(err3["message"] as? String == CDPMethodPolicy.refused["Target.createTarget"])

    let closeBrowser = Data(#"{"id":"req-9","method":"Browser.close","sessionId":"s1"}"#.utf8)
    let reply4 = try #require(CDPMethodPolicy.intercept(payload: closeBrowser))
    let json4 = try #require(try JSONSerialization.jsonObject(with: reply4) as? [String: Any])
    #expect(json4["id"] as? String == "req-9")
    #expect(json4["sessionId"] as? String == "s1")
    let err4 = try #require(json4["error"] as? [String: Any])
    #expect(err4["code"] as? Int == -32000)
    #expect(err4["message"] as? String == CDPMethodPolicy.refused["Browser.close"])

    // Allowed methods, notifications (no id), and invalid JSON are forwarded (nil).
    #expect(CDPMethodPolicy.intercept(payload: Data(#"{"id":5,"method":"Runtime.evaluate"}"#.utf8)) == nil)
    #expect(CDPMethodPolicy.intercept(payload: Data(#"{"method":"Page.bringToFront"}"#.utf8)) == nil)
    #expect(CDPMethodPolicy.intercept(payload: Data("not json".utf8)) == nil)
}

// MARK: - 2. CDPHTTPHead, Host & Origin validation

@Test func httpHeadParsesRequestsResponsesAndLoopbackHosts() throws {
    let req = try #require(CDPHTTPHead(
        "GET /devtools/page/ABC HTTP/1.1\r\nHost: 127.0.0.1:9222\r\nUpgrade: WebSocket\r\nSec-WebSocket-Key: abc==\r\nOrigin: https://evil.example"
    ))
    #expect(req.method == "GET")
    #expect(req.target == "/devtools/page/ABC")
    #expect(req.statusCode == nil)
    #expect(req.headers["host"] == "127.0.0.1:9222")
    #expect(req.headers["upgrade"] == "WebSocket")
    #expect(req.headers["sec-websocket-key"] == "abc==")
    #expect(req.headers["origin"] == "https://evil.example")

    let res = try #require(CDPHTTPHead("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket"))
    #expect(res.statusCode == 101)
    #expect(res.headers["upgrade"] == "websocket")

    #expect(CDPHTTPHead("BADLINE") == nil)

    // Loopback hosts
    for valid in ["127.0.0.1", "127.0.0.1:9222", "localhost", "LOCALHOST:8080", "[::1]", "[::1]:9222", "::1"] {
        #expect(CDPHTTPHead.isLoopbackHost(valid), "expected \(valid) to be accepted")
    }
    for invalid in [
        nil, "", "127.0.0.1.evil.com", "[::1]evil", "evil.com:127.0.0.1",
        "127.0.0.1:", "127.0.0.1:abc", "127.0.0.1:99999", "127.0.0.1:0",
        "[::1]:", "[::1]:abc", "[::1]:99999", "[::1]:0", "127.0.0.1:80:80",
        "[127.0.0.1]", "attacker.example", "::1:9222",
    ] {
        #expect(!CDPHTTPHead.isLoopbackHost(invalid), "expected \(String(describing: invalid)) to be rejected")
    }

    // Origin validation
    #expect(CDPHTTPHead.isAllowedWebSocketOrigin(nil))
    #expect(!CDPHTTPHead.isAllowedWebSocketOrigin("https://evil.example"))
    #expect(!CDPHTTPHead.isAllowedWebSocketOrigin(""))
}

// MARK: - 3. Overflow protection & max frame cap

@Test func frameBufferRejectsOverflowAndOversizeFrames() throws {
    // UInt64.max extended length must throw frameTooLarge and never overflow or trap.
    var maxU64 = CDPFrameBuffer()
    maxU64.append(Data([0x81, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff]))
    #expect(throws: CDPFrameError.frameTooLarge) {
        _ = try maxU64.next()
    }

    // Int.max + 1 (0x8000_0000_0000_0000) must throw frameTooLarge.
    var aboveIntMax = CDPFrameBuffer()
    aboveIntMax.append(Data([0x81, 0x7f, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]))
    #expect(throws: CDPFrameError.frameTooLarge) {
        _ = try aboveIntMax.next()
    }

    // Frame exceeding configured maxFrameBytes (16-bit length encoding).
    var smallCap = CDPFrameBuffer(maxFrameBytes: 100)
    smallCap.append(makeFrame(payload: Data(repeating: 0x41, count: 101)))
    #expect(throws: CDPFrameError.frameTooLarge) {
        _ = try smallCap.next()
    }

    // Frame at exact maxFrameBytes succeeds.
    var exactCap = CDPFrameBuffer(maxFrameBytes: 100)
    exactCap.append(makeFrame(payload: Data(repeating: 0x42, count: 100)))
    let frame = try #require(try exactCap.next())
    #expect(frame.payload == Data(repeating: 0x42, count: 100))
}

// MARK: - 4. Chunked framing & compaction

@Test func frameBufferParsesChunkedMaskedFramesAndCompacts() throws {
    let mediumPayload = Data(repeating: 0x61, count: 300)
    let raw1 = makeFrame(payload: Data("hello".utf8))
    let raw2 = makeFrame(payload: mediumPayload)
    let combined = raw1 + raw2

    var buf = CDPFrameBuffer()
    var frames: [CDPWebSocketFrame] = []
    for byte in combined {
        buf.append(Data([byte]))
        while let f = try buf.next() { frames.append(f) }
    }
    #expect(frames.count == 2)
    #expect(frames[0].payload == Data("hello".utf8))
    #expect(frames[1].payload == mediumPayload)
    #expect(buf.bufferedByteCount == 0)

    // Feed > 64 KB with trailing partial bytes so readOffset triggers compaction mid-buffer.
    var compactBuf = CDPFrameBuffer()
    let bigChunk = makeFrame(payload: Data(repeating: 0x7a, count: 40_000))
    compactBuf.append(bigChunk)
    compactBuf.append(bigChunk)
    compactBuf.append(Data([0x81])) // incomplete 3rd frame
    let f1 = try #require(try compactBuf.next())
    let f2 = try #require(try compactBuf.next())
    #expect(f1.payload.count == 40_000)
    #expect(f2.payload.count == 40_000)
    #expect(try compactBuf.next() == nil)
    #expect(compactBuf.bufferedByteCount == 1)
}

// MARK: - 5. Fragmented blocked methods are reassembled and intercepted

@Test func assemblerInterceptsFragmentedBlockedMethods() throws {
    let cases: [(json: String, expectError: Bool)] = [
        (#"{"id":10,"method":"Page.bringToFront"}"#, false),
        (#"{"id":11,"method":"Target.activateTarget","sessionId":"s-1"}"#, false),
        (#"{"id":12,"method":"Target.createTarget","params":{"url":"about:blank"}}"#, true),
        (#"{"id":13,"method":"Browser.close"}"#, true),
    ]

    for (json, expectError) in cases {
        let bytes = Array(json.utf8)
        let cut1 = bytes.count / 3
        let cut2 = (bytes.count * 2) / 3
        let raw1 = makeFrame(fin: false, opcode: 1, payload: Data(bytes[..<cut1]))
        let raw2 = makeFrame(fin: false, opcode: 0, payload: Data(bytes[cut1..<cut2]))
        let raw3 = makeFrame(fin: true, opcode: 0, payload: Data(bytes[cut2...]))

        var buf = CDPFrameBuffer()
        var assembler = CDPClientMessageAssembler()
        buf.append(raw1 + raw2 + raw3)

        let f1 = try #require(try buf.next())
        let f2 = try #require(try buf.next())
        let f3 = try #require(try buf.next())

        #expect(try assembler.ingest(f1) == nil)
        #expect(try assembler.ingest(f2) == nil)
        let action = try #require(try assembler.ingest(f3))
        guard case .replyToClient(let replyFrame) = action else {
            Issue.record("expected replyToClient for \(json), got \(action)")
            continue
        }
        let replyJSON = try decodeServerJSON(replyFrame)
        if expectError {
            #expect(replyJSON["error"] != nil)
        } else {
            #expect((replyJSON["result"] as? [String: Any])?.isEmpty == true)
        }
    }
}

// MARK: - 6. Fragmented allowed messages are forwarded in order

@Test func assemblerForwardsFragmentedAllowedMessagesInOrder() throws {
    let json = #"{"id":20,"method":"Runtime.evaluate","params":{"expression":"1+1"}}"#
    let bytes = Array(json.utf8)
    let cut1 = 15
    let cut2 = 35
    let raw1 = makeFrame(fin: false, opcode: 1, payload: Data(bytes[..<cut1]))
    let raw2 = makeFrame(fin: false, opcode: 0, payload: Data(bytes[cut1..<cut2]))
    let raw3 = makeFrame(fin: true, opcode: 0, payload: Data(bytes[cut2...]))

    var buf = CDPFrameBuffer()
    var assembler = CDPClientMessageAssembler()
    buf.append(raw1 + raw2 + raw3)

    let f1 = try #require(try buf.next())
    let f2 = try #require(try buf.next())
    let f3 = try #require(try buf.next())
    #expect(try assembler.ingest(f1) == nil)
    #expect(try assembler.ingest(f2) == nil)
    let action = try #require(try assembler.ingest(f3))
    #expect(action == .forwardToUpstream([raw1, raw2, raw3]))
}

// MARK: - 7. Control frames interleaved inside fragmented messages

@Test func assemblerPassesInterleavedControlFramesDuringFragmentedMessage() throws {
    let part1 = Data(#"{"id":30,"method":"#.utf8)
    let part2 = Data(#""Page.bringToFront"}"#.utf8)
    let rawStart = makeFrame(fin: false, opcode: 1, payload: part1)
    let rawPing = makeFrame(fin: true, opcode: 0x9, payload: Data("ping".utf8))
    let rawPong = makeFrame(fin: true, opcode: 0xA, payload: Data("pong".utf8))
    let rawEnd = makeFrame(fin: true, opcode: 0, payload: part2)

    var buf = CDPFrameBuffer()
    var assembler = CDPClientMessageAssembler()
    buf.append(rawStart + rawPing + rawPong + rawEnd)

    let fStart = try #require(try buf.next())
    let fPing = try #require(try buf.next())
    let fPong = try #require(try buf.next())
    let fEnd = try #require(try buf.next())
    #expect(try assembler.ingest(fStart) == nil)
    #expect(try assembler.ingest(fPing) == .forwardToUpstream([rawPing]))
    #expect(try assembler.ingest(fPong) == .forwardToUpstream([rawPong]))

    let finalAction = try #require(try assembler.ingest(fEnd))
    guard case .replyToClient(let replyFrame) = finalAction else {
        Issue.record("expected replyToClient, got \(finalAction)")
        return
    }
    let reply = try decodeServerJSON(replyFrame)
    #expect(reply["id"] as? Int == 30)
    #expect((reply["result"] as? [String: Any])?.isEmpty == true)
}

// MARK: - 8. Protocol violations & max message cap

@Test func assemblerRejectsProtocolViolationsAndOversizeMessages() throws {
    // Continuation without a start frame.
    var a1 = CDPClientMessageAssembler()
    let orphanCont = CDPWebSocketFrame(raw: Data(), fin: true, opcode: 0, payload: Data("x".utf8))
    #expect(throws: CDPFrameError.unexpectedContinuation) {
        _ = try a1.ingest(orphanCont)
    }

    // New data frame while a fragmented text message is in flight.
    var a2 = CDPClientMessageAssembler()
    let start = CDPWebSocketFrame(raw: Data(), fin: false, opcode: 1, payload: Data("{".utf8))
    let interleaved = CDPWebSocketFrame(raw: Data(), fin: true, opcode: 1, payload: Data("{}".utf8))
    #expect(try a2.ingest(start) == nil)
    #expect(throws: CDPFrameError.interleavedDataFrame) {
        _ = try a2.ingest(interleaved)
    }

    // Fragmented control frame (RFC 6455 forbids fragmenting control frames).
    var a3 = CDPClientMessageAssembler()
    let fragPing = CDPWebSocketFrame(raw: Data(), fin: false, opcode: 0x9, payload: Data())
    #expect(throws: CDPFrameError.fragmentedControlFrame) {
        _ = try a3.ingest(fragPing)
    }

    // Fragmented text message exceeding maxMessageBytes.
    var a4 = CDPClientMessageAssembler(maxMessageBytes: 10)
    let f1 = CDPWebSocketFrame(raw: Data(), fin: false, opcode: 1, payload: Data(repeating: 0x61, count: 6))
    let f2 = CDPWebSocketFrame(raw: Data(), fin: true, opcode: 0, payload: Data(repeating: 0x62, count: 5))
    #expect(try a4.ingest(f1) == nil)
    #expect(throws: CDPFrameError.messageTooLarge) {
        _ = try a4.ingest(f2)
    }
}
