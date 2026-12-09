@testable import AutowebCore
import Foundation
import Testing

@Test func emptyArchiveEmitsValidHAR12Schema() throws {
    let data = try HAR.encode(records: [])
    let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    let log = try #require(root["log"] as? [String: Any])
    #expect(log["version"] as? String == "1.2")

    let creator = try #require(log["creator"] as? [String: Any])
    #expect(creator["name"] as? String == "autoweb")
    #expect(creator["version"] as? String == Autoweb.version)

    let entries = try #require(log["entries"] as? [Any])
    #expect(entries.isEmpty)
}

@Test func entrySerializesRequestResponseTimingsAndCache() throws {
    let started = Date(timeIntervalSince1970: 1_700_000_000.125)
    let finished = started.addingTimeInterval(0.2455)
    let record = HAR.Record(
        startedAt: started,
        finishedAt: finished,
        method: "POST",
        url: "https://api.example.com/v1/items?limit=10&sort=asc",
        httpProtocol: "http/1.1",
        requestHeaders: [
            "Content-Type": "application/json",
            "Accept": "application/json",
            "Cookie": "sid=abc; theme=dark",
        ],
        requestBody: #"{"name":"widget"}"#,
        status: 201,
        statusText: "Created",
        responseHeaders: [
            "Content-Type": "application/json; charset=utf-8",
            "X-Request-Id": "req-42",
            "Set-Cookie": "session=xyz; Path=/; HttpOnly",
        ],
        mimeType: "application/json",
        responseBody: #"{"id":99,"ok":true}"#,
        encodedDataLength: 19
    )

    let data = try HAR.encode(records: [record])
    let text = String(decoding: data, as: UTF8.self)
    // URLs should not have escaped slashes in HAR JSON.
    #expect(text.contains("https://api.example.com/v1/items?limit=10&sort=asc"))

    let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    let log = try #require(root["log"] as? [String: Any])
    let entries = try #require(log["entries"] as? [[String: Any]])
    #expect(entries.count == 1)

    let entry = entries[0]
    #expect(entry["startedDateTime"] as? String == "2023-11-14T22:13:20.125Z")
    #expect(entry["time"] as? Double == 245.5)

    let cache = try #require(entry["cache"] as? [String: Any])
    #expect(cache.isEmpty)

    let timings = try #require(entry["timings"] as? [String: Any])
    #expect(timings["send"] as? Double == 0)
    #expect(timings["wait"] as? Double == 245.5)
    #expect(timings["receive"] as? Double == 0)

    let decoded = try JSONDecoder().decode(HAR.Archive.self, from: data)
    let decodedEntry = try #require(decoded.log.entries.first)
    #expect(decodedEntry.request.method == "POST")
    #expect(decodedEntry.request.url == "https://api.example.com/v1/items?limit=10&sort=asc")
    #expect(decodedEntry.request.httpVersion == "HTTP/1.1")
    #expect(decodedEntry.request.headersSize == -1)
    #expect(decodedEntry.request.bodySize == #"{"name":"widget"}"#.utf8.count)
    #expect(decodedEntry.request.postData == HAR.PostData(mimeType: "application/json", text: #"{"name":"widget"}"#))
    #expect(decodedEntry.request.queryString == [
        HAR.NameValue(name: "limit", value: "10"),
        HAR.NameValue(name: "sort", value: "asc"),
    ])
    #expect(decodedEntry.request.cookies == [
        HAR.Cookie(name: "sid", value: "abc"),
        HAR.Cookie(name: "theme", value: "dark"),
    ])

    #expect(decodedEntry.response.status == 201)
    #expect(decodedEntry.response.statusText == "Created")
    #expect(decodedEntry.response.httpVersion == "HTTP/1.1")
    #expect(decodedEntry.response.redirectURL == "")
    #expect(decodedEntry.response.headersSize == -1)
    #expect(decodedEntry.response.bodySize == 19)
    #expect(decodedEntry.response.content == HAR.Content(
        size: #"{"id":99,"ok":true}"#.utf8.count,
        mimeType: "application/json",
        text: #"{"id":99,"ok":true}"#,
        encoding: nil
    ))
    #expect(decodedEntry.response.cookies == [HAR.Cookie(name: "session", value: "xyz")])
}

@Test func headersQueryStringCookiesAndRedirectSerialization() throws {
    let record = HAR.Record(
        startedAt: Date(timeIntervalSince1970: 0),
        finishedAt: Date(timeIntervalSince1970: 0.05),
        method: "GET",
        url: "https://example.test/login?next=%2Fhome&flag&tag=a&tag=b",
        httpProtocol: "h2",
        requestHeaders: [
            "Z-Header": "last",
            "accept": "*/*",
            "Host": "example.test",
        ],
        status: 302,
        statusText: "Found",
        responseHeaders: [
            "Location": "https://example.test/home",
            "Set-Cookie": "a=1; Path=/\nb=two=2; Secure; HttpOnly",
        ]
    )

    let archive = HAR.build(records: [record])
    let entry = try #require(archive.log.entries.first)

    #expect(entry.request.httpVersion == "HTTP/2.0")
    #expect(entry.response.httpVersion == "HTTP/2.0")
    #expect(entry.request.headers.map(\.name) == ["accept", "Host", "Z-Header"])
    #expect(entry.request.queryString == [
        HAR.NameValue(name: "next", value: "/home"),
        HAR.NameValue(name: "flag", value: ""),
        HAR.NameValue(name: "tag", value: "a"),
        HAR.NameValue(name: "tag", value: "b"),
    ])
    #expect(entry.request.postData == nil)
    #expect(entry.request.bodySize == 0)

    #expect(entry.response.redirectURL == "https://example.test/home")
    #expect(entry.response.cookies == [
        HAR.Cookie(name: "a", value: "1"),
        HAR.Cookie(name: "b", value: "two=2"),
    ])
    let setCookieHeaders = entry.response.headers.filter { $0.name.lowercased() == "set-cookie" }
    #expect(setCookieHeaders.map(\.value) == ["a=1; Path=/", "b=two=2; Secure; HttpOnly"])
}

@Test func timingsClampNegativeOrMissingDurationAndBinaryContent() throws {
    let started = Date(timeIntervalSince1970: 100)
    let skewed = HAR.Record(
        startedAt: started,
        finishedAt: started.addingTimeInterval(-2.0),
        method: "GET",
        url: "https://example.test/image.png",
        status: 200,
        mimeType: "image/png",
        responseBody: Data([0x89, 0x50, 0x4E, 0x47]).base64EncodedString(),
        responseBodyEncoding: "base64",
        responseBodyDecodedSize: 4,
        encodedDataLength: 4
    )
    let pending = HAR.Record(
        startedAt: started,
        finishedAt: nil,
        method: "GET",
        url: "https://example.test/slow"
    )

    let archive = HAR.build(records: [skewed, pending])
    #expect(archive.log.entries.count == 2)

    let first = archive.log.entries[0]
    #expect(first.time == 0)
    #expect(first.timings == HAR.Timings(send: 0, wait: 0, receive: 0))
    #expect(first.response.content.encoding == "base64")
    #expect(first.response.content.size == 4)
    #expect(first.response.content.text == Data([0x89, 0x50, 0x4E, 0x47]).base64EncodedString())

    let second = archive.log.entries[1]
    #expect(second.time == 0)
    #expect(second.request.httpVersion == "HTTP/1.1")
    #expect(second.response.status == 0)
    #expect(second.response.statusText == "")
    #expect(second.response.content.text == nil)
    #expect(second.response.content.encoding == nil)
    #expect(second.response.bodySize == -1)
}

@Test func redactsSecretsAcrossURLQueryHeadersCookiesPostDataRedirectAndBody() throws {
    let secret = "s3cr3t/p@ss=99"
    let basic = Data("alice:\(secret)".utf8).base64EncodedString()
    let redactor = SecretRedactor([secret, basic])

    let record = HAR.Record(
        startedAt: Date(timeIntervalSince1970: 1_700_000_000),
        finishedAt: Date(timeIntervalSince1970: 1_700_000_000.1),
        method: "POST",
        url: "https://api.example.com/auth?token=s3cr3t%2Fp%40ss%3D99&keep=yes",
        requestHeaders: [
            "Authorization": "Basic \(basic)",
            "X-Token": secret,
            "Cookie": "auth=\(secret); keep=1",
            "Content-Type": "application/json",
        ],
        requestBody: #"{"password":"s3cr3t/p@ss=99","user":"alice"}"#,
        status: 302,
        statusText: "Found",
        responseHeaders: [
            "Location": "https://api.example.com/cb?code=s3cr3t%2Fp%40ss%3D99",
            "Set-Cookie": "tok=\(secret); Path=/",
            "X-Echo": secret,
        ],
        mimeType: "application/json",
        responseBody: #"{"echo":"s3cr3t/p@ss=99","ok":true}"#,
        encodedDataLength: 35
    )

    let data = try HAR.encode(records: [record], redactor: redactor)
    let rawJSON = String(decoding: data, as: UTF8.self)
    #expect(!rawJSON.contains(secret))
    #expect(!rawJSON.contains("s3cr3t%2Fp%40ss%3D99"))
    #expect(!rawJSON.contains(basic))
    #expect(rawJSON.contains(SecretRedactor.mask))

    let archive = try JSONDecoder().decode(HAR.Archive.self, from: data)
    let entry = try #require(archive.log.entries.first)
    // Query parameters remain structured even after redaction introduces "<hidden>".
    #expect(entry.request.queryString == [
        HAR.NameValue(name: "token", value: SecretRedactor.mask),
        HAR.NameValue(name: "keep", value: "yes"),
    ])
    #expect(entry.request.cookies == [
        HAR.Cookie(name: "auth", value: SecretRedactor.mask),
        HAR.Cookie(name: "keep", value: "1"),
    ])
    #expect(entry.response.cookies == [
        HAR.Cookie(name: "tok", value: SecretRedactor.mask),
    ])
    #expect(entry.response.redirectURL.contains(SecretRedactor.mask))
    #expect(entry.request.postData?.text.contains(SecretRedactor.mask) == true)
    #expect(entry.response.content.text?.contains(SecretRedactor.mask) == true)
    // Redacted response bodySize matches redacted content size rather than leaking raw secret length.
    #expect(entry.response.bodySize == entry.response.content.size)
}

@Test func netExportCLIParsingAndLocalFileBridge() throws {
    guard case .run(let plain) = try CLIParser.parse(["net", "export"]) else {
        Issue.record("expected net export to parse")
        return
    }
    #expect(plain.command == "net export")
    #expect(plain.args.isEmpty)

    guard case .run(let withFile) = try CLIParser.parse(["net", "export", "trace.har", "--filter", "/api", "--type", "fetch"]) else {
        Issue.record("expected net export with file to parse")
        return
    }
    #expect(withFile.command == "net export")
    #expect(withFile.args == ["trace.har"])
    #expect(withFile.options == ["filter": "/api", "type": "fetch"])

    guard case .run(let withOut) = try CLIParser.parse(["net", "export", "-o", "out.har"]) else {
        Issue.record("expected net export -o to parse")
        return
    }
    #expect(withOut.out == "out.har")
    #expect(withOut.args.isEmpty)

    #expect(throws: Failure.self) {
        _ = try CLIParser.parse(["net", "export", "a.har", "b.har"])
    }

    let dir = TempDir("har-local")
    defer { dir.cleanup() }
    let paths = Autoweb.Paths(root: dir.file("root"))
    let bridge = LocalFileBridge(cwd: dir.url, paths: paths)

    var posInv = withFile
    let savesPos = try bridge.prepare(&posInv)
    #expect(!savesPos)
    #expect(posInv.args.isEmpty)
    #expect(posInv.options["out"] == dir.file("trace.har").path)

    var outInv = withOut
    let savesOut = try bridge.prepare(&outInv)
    #expect(!savesOut)
    #expect(outInv.options["out"] == dir.file("out.har").path)

    var managedInv = plain
    let savesManaged = try bridge.prepare(&managedInv)
    #expect(!savesManaged)
    #expect(managedInv.options["out"] == nil)
}

@Test func netExportRemoteBridgeStagesAndTransfersFile() throws {
    let dir = TempDir("har-remote")
    defer { dir.cleanup() }
    let harBytes = try HAR.encode(records: [])
    nonisolated(unsafe) var stagedPathSeen: String?

    let withLabel = RemoteBridge.execute(
        RemoteExecRequest(argv: ["net", "export", "--filter", "/api"], defaultWorkspace: "vm-1", wantFile: true,
                          outLabel: "/home/agent/trace.har"),
        downloadsRoot: dir.file("downloads"),
        stagingFolder: dir.file("tmp")
    ) { req, _ in
        #expect(req.command == "net export")
        #expect(req.args.isEmpty)
        #expect(req.options["filter"] == "/api")
        let out = req.options["out"]!
        #expect(out != "/home/agent/trace.har")
        #expect(out.hasPrefix(dir.file("tmp").path + "/"))
        stagedPathSeen = out
        try? PrivateFile.write(harBytes, toPath: out)
        return Response(ok: true, sections: [.result("saved \(out) (0 entries, \(harBytes.count) bytes)")], artifactPath: out)
    }

    #expect(withLabel.ok, "\(withLabel.stderr)")
    #expect(withLabel.file?.name == "trace.har")
    #expect(withLabel.file?.placeholder == nil)
    #expect(withLabel.file.flatMap { Data(base64Encoded: $0.data) } == harBytes)
    #expect(withLabel.stdout.contains("/home/agent/trace.har"))
    #expect(!withLabel.stdout.contains(stagedPathSeen!))
    #expect(!FileManager.default.fileExists(atPath: stagedPathSeen!))

    let withoutLabel = RemoteBridge.execute(
        RemoteExecRequest(argv: ["net", "export"], defaultWorkspace: "vm-1", wantFile: true),
        downloadsRoot: dir.file("downloads"),
        stagingFolder: dir.file("tmp")
    ) { req, _ in
        let out = req.options["out"]!
        try? PrivateFile.write(harBytes, toPath: out)
        return Response(ok: true, sections: [.result("saved \(out) (0 entries, \(harBytes.count) bytes)")], artifactPath: out)
    }

    #expect(withoutLabel.ok, "\(withoutLabel.stderr)")
    #expect(withoutLabel.file?.name == "network.har")
    let placeholder = try #require(withoutLabel.file?.placeholder)
    #expect(withoutLabel.stdout.contains(placeholder))
}

@Test func pythonRemoteCLITransfersNetExportFile() async throws {
    let dir = TempDir("har-py-remote")
    defer { dir.cleanup() }
    let harBytes = try HAR.encode(records: [
        HAR.Record(
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            finishedAt: Date(timeIntervalSince1970: 1_700_000_000.05),
            method: "GET",
            url: "https://example.test/api",
            status: 200,
            statusText: "OK",
            mimeType: "application/json",
            responseBody: #"{"ok":true}"#
        ),
    ])

    let server = try RemoteBridgeServer(config: .init(
        port: 0,
        hostName: "mac-host",
        downloadsRoot: dir.file("downloads"),
        stagingFolder: dir.file("tmp"),
        backend: { req, _ in
            guard req.command == "net export", let out = req.options["out"] else {
                return .failure("unexpected request \(req.command)")
            }
            try? PrivateFile.write(harBytes, toPath: out)
            return Response(ok: true, sections: [.result("saved \(out) (1 entry, \(harBytes.count) bytes)")], artifactPath: out)
        }
    ))
    server.start()
    defer { server.stop() }

    let cliPath = dir.file("autoweb").path
    try PrivateFile.write(Data(RemoteCLI.script.utf8), toPath: cliPath)
    chmod(cliPath, 0o755)
    let home = dir.file("home")

    func runPy(_ args: [String]) async throws -> (status: Int32, out: String, err: String) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                do {
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
                    proc.arguments = [cliPath] + args
                    var env = ProcessInfo.processInfo.environment
                    env.removeValue(forKey: "AUTOWEB_WORKSPACE")
                    env["AUTOWEB_URL"] = "http://127.0.0.1:\(server.port)"
                    env["HOME"] = home.path
                    proc.environment = env
                    let outPipe = Pipe(), errPipe = Pipe()
                    proc.standardOutput = outPipe
                    proc.standardError = errPipe
                    try proc.run()
                    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    proc.waitUntilExit()
                    continuation.resume(returning: (
                        proc.terminationStatus,
                        String(decoding: outData, as: UTF8.self),
                        String(decoding: errData, as: UTF8.self)
                    ))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // Positional file path
    let posOut = dir.file("pos.har").path
    let pos = try await runPy(["net", "export", posOut, "--filter", "/api"])
    #expect(pos.status == 0, "\(pos.err)")
    #expect(pos.out.contains(posOut))
    #expect(FileManager.default.contents(atPath: posOut) == harBytes)
    #expect(mode(posOut) == 0o600)

    // -o path
    let flagOut = dir.file("flag.har").path
    let flag = try await runPy(["net", "export", "-o", flagOut])
    #expect(flag.status == 0, "\(flag.err)")
    #expect(flag.out.contains(flagOut))
    #expect(FileManager.default.contents(atPath: flagOut) == harBytes)
    #expect(mode(flagOut) == 0o600)

    // Default managed download location on remote client
    let def = try await runPy(["net", "export", "--json"])
    #expect(def.status == 0, "\(def.err)")
    let expectedDefault = home.appendingPathComponent(".local/share/autoweb/downloads/network.har").path
    let reply = try #require(try JSONSerialization.jsonObject(with: Data(def.out.utf8)) as? [String: Any])
    #expect(reply["result"] as? String == "saved \(expectedDefault) (1 entry, \(harBytes.count) bytes)")
    #expect(FileManager.default.contents(atPath: expectedDefault) == harBytes)
    #expect(mode(expectedDefault) == 0o600)
}
