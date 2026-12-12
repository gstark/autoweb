import Darwin
import Foundation
import Testing
import AutowebCore

private final class RecordedRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Request] = []

    func append(_ request: Request) {
        lock.withLock { items.append(request) }
    }

    var all: [Request] {
        lock.withLock { items }
    }
}

private func decodeObject(_ line: String?) throws -> [String: Any] {
    let raw = try #require(line, "expected a JSON-RPC response line")
    #expect(!raw.contains("\n"), "JSON-RPC stdio message must be a single line")
    let obj = try JSONSerialization.jsonObject(with: Data(raw.utf8))
    return try #require(obj as? [String: Any], "expected JSON object")
}

private func encodeLine(_ object: Any) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    return String(decoding: data, as: UTF8.self)
}

private func makeMinimalPNG() -> Data {
    // Valid 1x1 transparent PNG.
    Data([
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
        0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
        0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
        0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
        0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
        0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
        0x42, 0x60, 0x82,
    ])
}

private func makeMinimalJPEG() -> Data {
    // Minimal JPEG SOI + APP0 + EOI markers.
    Data([
        0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46,
        0x49, 0x46, 0x00, 0x01, 0x01, 0x00, 0x00, 0x01,
        0x00, 0x01, 0x00, 0x00, 0xFF, 0xD9,
    ])
}

// 1. initialize returns protocolVersion, capabilities.tools, and serverInfo.
@Test func initializeReturnsProtocolCapabilitiesAndServerInfo() throws {
    let server = MCPServer(execute: { _ in Response(ok: true, sections: []) })

    let req1 = try encodeLine([
        "jsonrpc": "2.0",
        "id": 1,
        "method": "initialize",
        "params": ["protocolVersion": "2024-11-05", "capabilities": [:], "clientInfo": ["name": "test", "version": "1.0"]],
    ])
    let res1 = try decodeObject(server.handleLine(req1))
    #expect(res1["jsonrpc"] as? String == "2.0")
    #expect(res1["id"] as? Int == 1)
    let result1 = try #require(res1["result"] as? [String: Any])
    #expect(result1["protocolVersion"] as? String == "2024-11-05")
    let capabilities = try #require(result1["capabilities"] as? [String: Any])
    #expect(capabilities["tools"] is [String: Any])
    let serverInfo = try #require(result1["serverInfo"] as? [String: Any])
    #expect(serverInfo["name"] as? String == "autoweb")
    #expect(serverInfo["version"] as? String == Autoweb.version)

    // Supported newer protocol version is echoed; unknown version falls back to default.
    let req2 = try encodeLine([
        "jsonrpc": "2.0",
        "id": "init-2",
        "method": "initialize",
        "params": ["protocolVersion": "2025-03-26"],
    ])
    let res2 = try decodeObject(server.handleLine(req2))
    #expect(res2["id"] as? String == "init-2")
    let result2 = try #require(res2["result"] as? [String: Any])
    #expect(result2["protocolVersion"] as? String == "2025-03-26")

    let req3 = try encodeLine([
        "jsonrpc": "2.0",
        "id": 3,
        "method": "initialize",
        "params": ["protocolVersion": "1999-01-01"],
    ])
    let res3 = try decodeObject(server.handleLine(req3))
    let result3 = try #require(res3["result"] as? [String: Any])
    #expect(result3["protocolVersion"] as? String == MCPServer.defaultProtocolVersion)
}

// 2. notifications/initialized produces no response.
@Test func notificationsProduceNoResponse() throws {
    let server = MCPServer(execute: { _ in Response(ok: true, sections: []) })

    let initialized = try encodeLine(["jsonrpc": "2.0", "method": "notifications/initialized"])
    #expect(server.handleLine(initialized) == nil)

    let cancelled = try encodeLine(["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": 1]])
    #expect(server.handleLine(cancelled) == nil)
}

// 3. ping returns empty result object.
@Test func pingReturnsEmptyObject() throws {
    let server = MCPServer(execute: { _ in Response(ok: true, sections: []) })

    let req = try encodeLine(["jsonrpc": "2.0", "id": 42, "method": "ping"])
    let res = try decodeObject(server.handleLine(req))
    #expect(res["jsonrpc"] as? String == "2.0")
    #expect(res["id"] as? Int == 42)
    let result = try #require(res["result"] as? [String: Any])
    #expect(result.isEmpty)
}

// 4. tools/list exposes normalized browser tools and excludes meta/destructive commands.
@Test func toolsListExposesBrowserCommandsAndExcludesMetaCommands() throws {
    let server = MCPServer(execute: { _ in Response(ok: true, sections: []) })

    let req = try encodeLine(["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
    let res = try decodeObject(server.handleLine(req))
    let result = try #require(res["result"] as? [String: Any])
    let tools = try #require(result["tools"] as? [[String: Any]])
    #expect(!tools.isEmpty)

    let byName = Dictionary(uniqueKeysWithValues: tools.compactMap { tool -> (String, [String: Any])? in
        guard let name = tool["name"] as? String else { return nil }
        return (name, tool)
    })
    #expect(byName.count == tools.count, "tool names must be unique")

    // Core browser commands are present with underscore-normalized names.
    for expected in [
        "autoweb_open", "autoweb_goto", "autoweb_snapshot", "autoweb_click",
        "autoweb_fill", "autoweb_screenshot", "autoweb_net_list", "autoweb_tab_new",
        "autoweb_profile_proxy_set", "autoweb_dashboard", "autoweb_close",
    ] {
        #expect(byName[expected] != nil, "expected tool \(expected)")
    }

    // Client-only and unsafe meta commands are excluded.
    for excluded in [
        "autoweb_mcp", "autoweb_help", "autoweb_quit", "autoweb_ws_close_all",
        "autoweb_profile_delete", "autoweb_install_cli", "autoweb_install_skill",
        "autoweb_update_check", "autoweb_update_install", "autoweb_serve_start",
        "autoweb_serve_install", "autoweb_serve_uninstall", "autoweb_serve_status",
    ] {
        #expect(byName[excluded] == nil, "unexpected excluded tool \(excluded)")
    }

    // Verify description & schema structure on representative tools.
    let openTool = try #require(byName["autoweb_open"])
    #expect((openTool["description"] as? String)?.contains("start the workspace") == true)
    let openSchema = try #require(openTool["inputSchema"] as? [String: Any])
    #expect(openSchema["type"] as? String == "object")
    let openProps = try #require(openSchema["properties"] as? [String: Any])
    for prop in ["workspace", "profile", "instant", "timeout", "out", "args", "url", "header", "basic-auth"] {
        #expect(openProps[prop] != nil, "autoweb_open missing property \(prop)")
    }

    let shotTool = try #require(byName["autoweb_screenshot"])
    let shotProps = try #require((shotTool["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])
    for prop in ["workspace", "profile", "instant", "timeout", "out", "args", "target", "full-page", "2x", "format"] {
        #expect(shotProps[prop] != nil, "autoweb_screenshot missing property \(prop)")
    }
    let fullPageSchema = try #require(shotProps["full-page"] as? [String: Any])
    #expect(fullPageSchema["type"] as? String == "boolean")

    // No command should have an invalid tool name or empty description.
    for tool in tools {
        let name = try #require(tool["name"] as? String)
        let desc = try #require(tool["description"] as? String)
        #expect(name.hasPrefix("autoweb_"))
        #expect(!name.contains(" ") && !name.contains("-"))
        #expect(!desc.isEmpty)
        let schema = try #require(tool["inputSchema"] as? [String: Any])
        #expect(schema["type"] as? String == "object")
    }
}

@Test func videoToolsForwardRecordingControls() throws {
    let recorded = RecordedRequests()
    let server = MCPServer(defaultWorkspace: "demo") { request in
        recorded.append(request)
        return Response(ok: true, sections: [])
    }
    let verbs = ["start", "pause", "status", "resume", "stop"]
    for verb in verbs {
        let flags = verb == "start" ? ["no-cursor": true, "no-clicks": false] : [:]
        let line = try encodeLine([
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": "autoweb_video_\(verb)", "arguments": flags]
        ])
        _ = server.handleLine(line)
    }
    #expect(recorded.all.map(\.command) == verbs.map { "video \($0)" })
    #expect(recorded.all.allSatisfy { $0.workspace == "demo" })
    #expect(recorded.all.first?.options == ["no-cursor": ""])
}

// 5. tools/call executes requests and returns structured text content.
@Test func toolsCallExecutesCommandAndReturnsTextResponse() throws {
    let recorded = RecordedRequests()
    let server = MCPServer(defaultWorkspace: "default-ws", execute: { request in
        recorded.append(request)
        return Response(ok: true, sections: [
            Section("Page", "- URL: https://example.com\n- Title: Example", format: .fields, context: true),
            .result("clicked e12"),
        ])
    })

    // Named positional arg + global options + repeatable header option.
    let openCall = try encodeLine([
        "jsonrpc": "2.0",
        "id": 10,
        "method": "tools/call",
        "params": [
            "name": "autoweb_open",
            "arguments": [
                "workspace": "w1",
                "profile": "work",
                "instant": true,
                "timeout": 25,
                "url": "https://example.com",
                "header": ["X-One: 1", "X-Two: 2"],
            ],
        ],
    ])
    let openRes = try decodeObject(server.handleLine(openCall))
    let openResult = try #require(openRes["result"] as? [String: Any])
    #expect(openResult["isError"] as? Bool == false)
    let content = try #require(openResult["content"] as? [[String: Any]])
    #expect(content.count == 1)
    #expect(content[0]["type"] as? String == "text")
    let text = try #require(content[0]["text"] as? String)
    #expect(text.contains("### Page"))
    #expect(text.contains("clicked e12"))

    let firstReq = try #require(recorded.all.first)
    #expect(firstReq.workspace == "w1")
    #expect(firstReq.profile == "work")
    #expect(firstReq.command == "open")
    #expect(firstReq.args == ["https://example.com"])
    #expect(firstReq.timeout == 25)
    #expect(firstReq.options["instant"] == "")
    #expect(CLIParser.decodeHeaders(firstReq.options["headers"]) == ["X-One: 1", "X-Two: 2"])

    // `args` array form + leading-dash argument safety + default workspace.
    let typeCall = try encodeLine([
        "jsonrpc": "2.0",
        "id": 11,
        "method": "tools/call",
        "params": [
            "name": "autoweb_type",
            "arguments": [
                "args": ["--verbose"],
                "submit": true,
            ],
        ],
    ])
    let typeRes = try decodeObject(server.handleLine(typeCall))
    let typeResult = try #require(typeRes["result"] as? [String: Any])
    #expect(typeResult["isError"] as? Bool == false)

    let secondReq = try #require(recorded.all.last)
    #expect(secondReq.workspace == "default-ws")
    #expect(secondReq.command == "type")
    #expect(secondReq.args == ["--verbose"])
    #expect(secondReq.options["submit"] == "")
}

// 6. tools/call maps command failures and argument validation failures to isError: true.
@Test func toolsCallReturnsIsErrorOnCommandFailureAndValidationError() throws {
    let recorded = RecordedRequests()
    let server = MCPServer(execute: { request in
        recorded.append(request)
        return Response.failure("no visible element matches e99", sections: [
            Section("Page", "- URL: https://example.com", format: .fields, context: true),
        ])
    })

    // Command execution error -> isError: true with error text and context.
    let failCall = try encodeLine([
        "jsonrpc": "2.0",
        "id": 20,
        "method": "tools/call",
        "params": ["name": "autoweb_click", "arguments": ["target": "e99"]],
    ])
    let failRes = try decodeObject(server.handleLine(failCall))
    let failResult = try #require(failRes["result"] as? [String: Any])
    #expect(failResult["isError"] as? Bool == true)
    let failContent = try #require(failResult["content"] as? [[String: Any]])
    let failText = try #require(failContent.first?["text"] as? String)
    #expect(failText.contains("Error: no visible element matches e99"))
    #expect(failText.contains("### Page"))
    #expect(recorded.all.count == 1)

    // Unknown argument -> isError: true without calling executor.
    let badOpt = try encodeLine([
        "jsonrpc": "2.0",
        "id": 21,
        "method": "tools/call",
        "params": ["name": "autoweb_click", "arguments": ["target": "e1", "sumbit": true]],
    ])
    let badOptRes = try decodeObject(server.handleLine(badOpt))
    let badOptResult = try #require(badOptRes["result"] as? [String: Any])
    #expect(badOptResult["isError"] as? Bool == true)
    #expect(recorded.all.count == 1)

    // Missing required arg -> isError: true without calling executor.
    let missingArg = try encodeLine([
        "jsonrpc": "2.0",
        "id": 22,
        "method": "tools/call",
        "params": ["name": "autoweb_goto", "arguments": [:]],
    ])
    let missingRes = try decodeObject(server.handleLine(missingArg))
    let missingResult = try #require(missingRes["result"] as? [String: Any])
    #expect(missingResult["isError"] as? Bool == true)
    #expect(recorded.all.count == 1)

    // Boolean passed where integer timeout is expected -> isError: true.
    let boolTimeout = try encodeLine([
        "jsonrpc": "2.0",
        "id": 23,
        "method": "tools/call",
        "params": ["name": "autoweb_back", "arguments": ["timeout": true]],
    ])
    let boolTimeoutRes = try decodeObject(server.handleLine(boolTimeout))
    let boolTimeoutResult = try #require(boolTimeoutRes["result"] as? [String: Any])
    #expect(boolTimeoutResult["isError"] as? Bool == true)
    #expect(recorded.all.count == 1)
}

// 7. tools/call redacts inline secrets from responses via SecretRedactor.
@Test func toolsCallRedactsSecretsFromResponses() throws {
    let server = MCPServer(execute: { _ in
        Response(ok: true, sections: [.result("echoed s3cr3tPass! and Basic YWRtaW46czNjcjN0UGFzcyE=")])
    })

    let req = try encodeLine([
        "jsonrpc": "2.0",
        "id": 30,
        "method": "tools/call",
        "params": [
            "name": "autoweb_goto",
            "arguments": ["url": "https://example.com", "basic-auth": "admin:s3cr3tPass!"],
        ],
    ])
    let res = try decodeObject(server.handleLine(req))
    let result = try #require(res["result"] as? [String: Any])
    #expect(result["isError"] as? Bool == false)
    let content = try #require(result["content"] as? [[String: Any]])
    let text = try #require(content.first?["text"] as? String)
    #expect(!text.contains("s3cr3tPass!"))
    #expect(!text.contains("YWRtaW46czNjcjN0UGFzcyE="))
    #expect(text.contains(SecretRedactor.mask))
}

// 8. screenshot and dashboard include inline MCP image content blocks for PNG and JPEG under 10 MB.
@Test func toolsCallScreenshotReturnsInlinePNGAndJPEGImageBlocks() throws {
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("aw-mcp-img-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let pngData = makeMinimalPNG()
    let pngPath = tmpDir.appendingPathComponent("shot.png").path
    try pngData.write(to: URL(fileURLWithPath: pngPath))

    let jpegData = makeMinimalJPEG()
    let jpegPath = tmpDir.appendingPathComponent("shot.jpg").path
    try jpegData.write(to: URL(fileURLWithPath: jpegPath))

    let pdfPath = tmpDir.appendingPathComponent("doc.pdf").path
    try Data("%PDF-1.4\n".utf8).write(to: URL(fileURLWithPath: pdfPath))

    let bigPath = tmpDir.appendingPathComponent("huge.png").path
    var bigData = makeMinimalPNG()
    bigData.append(Data(repeating: 0, count: MCPServer.maxInlineImageBytes + 1))
    try bigData.write(to: URL(fileURLWithPath: bigPath))

    // PNG screenshot -> text + image/png
    let pngServer = MCPServer(execute: { _ in
        Response(ok: true, sections: [.result("saved \(pngPath)")], artifactPath: pngPath)
    })
    let pngCall = try encodeLine([
        "jsonrpc": "2.0",
        "id": 40,
        "method": "tools/call",
        "params": ["name": "autoweb_screenshot", "arguments": [:]],
    ])
    let pngRes = try decodeObject(pngServer.handleLine(pngCall))
    let pngResult = try #require(pngRes["result"] as? [String: Any])
    #expect(pngResult["isError"] as? Bool == false)
    let pngContent = try #require(pngResult["content"] as? [[String: Any]])
    #expect(pngContent.count == 2)
    #expect(pngContent[0]["type"] as? String == "text")
    #expect(pngContent[1]["type"] as? String == "image")
    #expect(pngContent[1]["mimeType"] as? String == "image/png")
    #expect(pngContent[1]["data"] as? String == pngData.base64EncodedString())

    // JPEG screenshot -> text + image/jpeg
    let jpegServer = MCPServer(execute: { _ in
        Response(ok: true, sections: [.result("saved \(jpegPath)")], artifactPath: jpegPath)
    })
    let jpegCall = try encodeLine([
        "jsonrpc": "2.0",
        "id": 41,
        "method": "tools/call",
        "params": ["name": "autoweb_screenshot", "arguments": ["format": "jpeg"]],
    ])
    let jpegRes = try decodeObject(jpegServer.handleLine(jpegCall))
    let jpegContent = try #require((jpegRes["result"] as? [String: Any])?["content"] as? [[String: Any]])
    #expect(jpegContent.count == 2)
    #expect(jpegContent[1]["type"] as? String == "image")
    #expect(jpegContent[1]["mimeType"] as? String == "image/jpeg")
    #expect(jpegContent[1]["data"] as? String == jpegData.base64EncodedString())

    // Dashboard with PNG artifact -> text + image/png
    let dashCall = try encodeLine([
        "jsonrpc": "2.0",
        "id": 42,
        "method": "tools/call",
        "params": ["name": "autoweb_dashboard", "arguments": ["out": pngPath]],
    ])
    let dashRes = try decodeObject(pngServer.handleLine(dashCall))
    let dashContent = try #require((dashRes["result"] as? [String: Any])?["content"] as? [[String: Any]])
    #expect(dashContent.count == 2)
    #expect(dashContent[1]["type"] as? String == "image")
    #expect(dashContent[1]["mimeType"] as? String == "image/png")

    // PDF command does not attach an image block even when artifactPath exists.
    let pdfServer = MCPServer(execute: { _ in
        Response(ok: true, sections: [.result("saved \(pdfPath)")], artifactPath: pdfPath)
    })
    let pdfCall = try encodeLine([
        "jsonrpc": "2.0",
        "id": 43,
        "method": "tools/call",
        "params": ["name": "autoweb_pdf", "arguments": [:]],
    ])
    let pdfRes = try decodeObject(pdfServer.handleLine(pdfCall))
    let pdfContent = try #require((pdfRes["result"] as? [String: Any])?["content"] as? [[String: Any]])
    #expect(pdfContent.count == 1)

    // Oversized (> 10 MB) screenshot skips inline image without failing the call.
    let bigServer = MCPServer(execute: { _ in
        Response(ok: true, sections: [.result("saved \(bigPath)")], artifactPath: bigPath)
    })
    let bigRes = try decodeObject(bigServer.handleLine(pngCall))
    let bigResult = try #require(bigRes["result"] as? [String: Any])
    #expect(bigResult["isError"] as? Bool == false)
    let bigContent = try #require(bigResult["content"] as? [[String: Any]])
    #expect(bigContent.count == 1)
}

// 9. Unknown method, unknown tool, and invalid JSON-RPC requests return standard error codes.
@Test func unknownToolAndUnknownMethodReturnJSONRPCErrors() throws {
    let server = MCPServer(execute: { _ in Response(ok: true, sections: []) })

    // Unknown method -> -32601
    let unknownMethod = try encodeLine(["jsonrpc": "2.0", "id": 50, "method": "resources/list"])
    let res1 = try decodeObject(server.handleLine(unknownMethod))
    #expect(res1["id"] as? Int == 50)
    let err1 = try #require(res1["error"] as? [String: Any])
    #expect(err1["code"] as? Int == -32601)

    // Unknown tool -> -32602
    let unknownTool = try encodeLine([
        "jsonrpc": "2.0",
        "id": 51,
        "method": "tools/call",
        "params": ["name": "autoweb_does_not_exist", "arguments": [:]],
    ])
    let res2 = try decodeObject(server.handleLine(unknownTool))
    let err2 = try #require(res2["error"] as? [String: Any])
    #expect(err2["code"] as? Int == -32602)

    // Excluded meta tool -> -32602
    let excludedTool = try encodeLine([
        "jsonrpc": "2.0",
        "id": 52,
        "method": "tools/call",
        "params": ["name": "autoweb_quit", "arguments": [:]],
    ])
    let res3 = try decodeObject(server.handleLine(excludedTool))
    let err3 = try #require(res3["error"] as? [String: Any])
    #expect(err3["code"] as? Int == -32602)

    // Missing params.name -> -32602
    let missingName = try encodeLine([
        "jsonrpc": "2.0",
        "id": 53,
        "method": "tools/call",
        "params": [:],
    ])
    let res4 = try decodeObject(server.handleLine(missingName))
    let err4 = try #require(res4["error"] as? [String: Any])
    #expect(err4["code"] as? Int == -32602)

    // Non-object JSON or missing method -> -32600
    let nonObjectRes = try decodeObject(server.handleLine("[1, 2, 3]"))
    let nonObjectErr = try #require(nonObjectRes["error"] as? [String: Any])
    #expect(nonObjectErr["code"] as? Int == -32600)

    let wrongVersion = try encodeLine(["jsonrpc": "1.0", "id": 54, "method": "ping"])
    let wrongVersionRes = try decodeObject(server.handleLine(wrongVersion))
    let wrongVersionErr = try #require(wrongVersionRes["error"] as? [String: Any])
    #expect(wrongVersionErr["code"] as? Int == -32600)
}

// 10. Malformed JSON returns -32700 Parse error; blank lines are ignored.
@Test func malformedJSONReturnsParseError() throws {
    let server = MCPServer(execute: { _ in Response(ok: true, sections: []) })

    let res = try decodeObject(server.handleLine("{not valid json"))
    #expect(res["jsonrpc"] as? String == "2.0")
    #expect(res["id"] is NSNull)
    let err = try #require(res["error"] as? [String: Any])
    #expect(err["code"] as? Int == -32700)

    #expect(server.handleLine("") == nil)
    #expect(server.handleLine("   \r  ") == nil)
}

// 11. Stdio pipe loop streams newline-delimited JSON-RPC messages and stops cleanly on EOF.
@Test func stdioTransportStreamsMultipleRequestsUntilEOF() throws {
    let server = MCPServer(execute: { request in
        Response(ok: true, sections: [.result("ran \(request.command) in \(request.workspace)")])
    })

    let inPipe = Pipe()
    let outPipe = Pipe()

    let inputLines = [
        try encodeLine(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2024-11-05"]]),
        try encodeLine(["jsonrpc": "2.0", "method": "notifications/initialized"]),
        "",
        try encodeLine(["jsonrpc": "2.0", "id": 2, "method": "ping"]),
        try encodeLine(["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "autoweb_back", "arguments": ["workspace": "pipe-ws"]]]),
        "{broken",
    ].joined(separator: "\n") + "\n"

    try inPipe.fileHandleForWriting.write(contentsOf: Data(inputLines.utf8))
    try inPipe.fileHandleForWriting.close()

    server.serve(inputFD: inPipe.fileHandleForReading.fileDescriptor, outputFD: outPipe.fileHandleForWriting.fileDescriptor)
    try outPipe.fileHandleForWriting.close()

    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let lines = String(decoding: outData, as: UTF8.self)
        .split(separator: "\n", omittingEmptySubsequences: false)
        .filter { !$0.isEmpty }
        .map(String.init)

    // 4 responses: initialize, ping, tools/call, parse error (notification & blank line produce none).
    #expect(lines.count == 4)
    let r1 = try decodeObject(lines[0])
    #expect(r1["id"] as? Int == 1)
    let r2 = try decodeObject(lines[1])
    #expect(r2["id"] as? Int == 2)
    let r3 = try decodeObject(lines[2])
    #expect(r3["id"] as? Int == 3)
    let r3Content = try #require((r3["result"] as? [String: Any])?["content"] as? [[String: Any]])
    #expect((r3Content.first?["text"] as? String)?.contains("ran back in pipe-ws") == true)
    let r4 = try decodeObject(lines[3])
    #expect((r4["error"] as? [String: Any])?["code"] as? Int == -32700)
}

// 12. CLIParser registers `mcp`, overview includes it, and non-local bridge refuses `mcp`.
@Test func cliParserAndRunnerAcceptMCPSubcommand() throws {
    guard case .run(let parsed) = try CLIParser.parse(["mcp"]) else {
        Issue.record("expected mcp to parse as a command")
        return
    }
    #expect(parsed.command == "mcp")
    #expect(parsed.args.isEmpty)
    #expect(CommandRegistry.overview().contains("  mcp"))

    final class DummyBridge: CLIFileBridge {
        let versionSuffix = ""
        let appLocation = "dummy"
        func secret(for invocation: Invocation) throws -> String? { nil }
        func prepare(_ invocation: inout Invocation) throws -> Bool { false }
        func saveAnswer(_ text: String) throws -> String { "" }
        func collect(artifact path: String) throws -> String? { nil }
        func cleanUp() {}
    }

    let host = CLIHost(isRunning: { false }, launch: { "should not launch" }, send: { _, _ in nil })
    let rendered = CLIRunner.run(parsed, defaultWorkspace: "default", host: host, files: DummyBridge())
    #expect(rendered.exitCode == 1)
    #expect(rendered.stderr.contains("stdio"))
}
