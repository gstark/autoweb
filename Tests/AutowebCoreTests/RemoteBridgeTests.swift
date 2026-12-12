@testable import AutowebCore
import Darwin
import Foundation
import Testing

/// Runs a remote request with staging and downloads in throwaway folders, never the person's root.
private func execute(_ exec: RemoteExecRequest, dir: TempDir, isRunning: @escaping RemoteBridge.Availability = { true },
                     backend: @escaping RemoteBridge.Backend) -> RemoteExecResponse {
    RemoteBridge.execute(exec, downloadsRoot: dir.file("downloads"), stagingFolder: dir.file("tmp"), isRunning: isRunning, backend: backend)
}

// MARK: Policy

@Test func remotePolicyBlocksHostDestructiveCommandsAndHeaders() throws {
    let dir = TempDir("rb-policy")
    defer { dir.cleanup() }
    for argv in [["quit"], ["ws", "close-all"], ["profile", "delete", "work"], ["install", "cli"], ["update", "install"],
                 ["ext", "load", "/tmp/ext"], ["serve", "start"], ["video", "start"], ["video", "pause"],
                 ["video", "resume"], ["video", "stop"], ["video", "status"]] {
        let resp = execute(RemoteExecRequest(argv: argv), dir: dir) { _, _ in
            Issue.record("blocked command \(argv) must never reach backend")
            return Response(ok: true, sections: [])
        }
        #expect(!resp.ok)
        #expect(resp.exitCode == 1)
        #expect(resp.stderr.contains("not available to remote clients"))
    }

    let globalCfg = execute(RemoteExecRequest(argv: ["config", "set", "adblock", "on", "--global"]), dir: dir) { _, _ in
        Issue.record("--global must be rejected")
        return Response(ok: true, sections: [])
    }
    #expect(!globalCfg.ok)
    #expect(globalCfg.stderr.contains("--global"))

    // A host-side secret command is refused, with or without a client secret beside it.
    for secret in [nil, "client-secret"] {
        let hostSecret = execute(RemoteExecRequest(argv: ["fill", "e1", "--secret-cmd", "echo nope"], secret: secret), dir: dir) { _, _ in
            Issue.record("host-side --secret-cmd must be rejected")
            return Response(ok: true, sections: [])
        }
        #expect(!hostSecret.ok)
        #expect(hostSecret.stderr.contains("on the client"))
    }

    #expect(RemotePolicy.validateHeaders(["host": "127.0.0.1:19415"]) == nil)
    #expect(RemotePolicy.validateHeaders(["host": "localhost:19415"]) == nil)
    #expect(RemotePolicy.validateHeaders(["host": "autoweb.tail401889.ts.net"]) == nil)
    #expect(RemotePolicy.validateHeaders(["host": "autoweb.tail401889.ts.net:443"]) == nil)
    #expect(RemotePolicy.validateHeaders(["host": "::1"]) == nil)
    #expect(RemotePolicy.validateHeaders(["host": "[::1]:19415"]) == nil)
    #expect(RemotePolicy.validateHeaders(["host": "::2"]) != nil)
    #expect(RemotePolicy.validateHeaders(["host": "127.0.0.1:19415", "origin": "https://evil.example"]) != nil)
    #expect(RemotePolicy.validateHeaders(["host": "evil.example"]) != nil)
    #expect(RemotePolicy.validateHeaders([:]) != nil)

    #expect(RemotePolicy.safeFileName("../../etc/passwd") == "passwd")
    #expect(RemotePolicy.safeFileName(".hidden") == "hidden")
    #expect(RemotePolicy.safeFileName("...", fallback: "out.png") == "out.png")
    #expect(RemotePolicy.constantTimeEqual("secret-1", "secret-1"))
    #expect(!RemotePolicy.constantTimeEqual("secret-1", "secret-2"))
}

// MARK: Execution & File Staging

@Test func remoteBridgeExecutesAndTransfersFilesSafely() throws {
    let dir = TempDir("rb-exec")
    defer { dir.cleanup() }
    let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4])
    nonisolated(unsafe) var stagedPathSeen: String?

    let shot = execute(RemoteExecRequest(argv: ["screenshot"], defaultWorkspace: "vm-linux-1", wantFile: true,
                                         outLabel: "/home/agent/shot.png"), dir: dir) { req, _ in
        #expect(req.workspace == "vm-linux-1")
        #expect(req.command == "screenshot")
        let out = req.options["out"]!
        #expect(out != "/home/agent/shot.png")
        #expect(out.hasPrefix(dir.file("tmp").path + "/"))
        stagedPathSeen = out
        try? PrivateFile.write(pngBytes, toPath: out)
        return Response(ok: true, sections: [.result("saved \(out) (10x10, \(pngBytes.count) bytes)")], artifactPath: out)
    }
    #expect(shot.ok)
    #expect(shot.file?.name == "shot.png")
    #expect(shot.file?.placeholder == nil)
    #expect(shot.file.flatMap { Data(base64Encoded: $0.data) } == pngBytes)
    #expect(shot.stdout.contains("/home/agent/shot.png"))
    #expect(!shot.stdout.contains(stagedPathSeen!))
    #expect(!FileManager.default.fileExists(atPath: stagedPathSeen!))

    // Upload stages client bytes into a private temp file and removes it afterwards.
    let uploadData = Data("hello from vm".utf8)
    nonisolated(unsafe) var stagedUploadPath: String?
    nonisolated(unsafe) var stagedUploadBytes: Data?
    let up = execute(RemoteExecRequest(argv: ["upload", "#file", "doc.txt"], defaultWorkspace: "vm-linux-1",
                                       uploads: [RemoteFile(name: "../../doc.txt", data: uploadData.base64EncodedString())]), dir: dir) { req, _ in
        stagedUploadPath = req.args.last
        stagedUploadBytes = stagedUploadPath.flatMap { FileManager.default.contents(atPath: $0) }
        return Response(ok: true, sections: [.result("set 1 file on #file: doc.txt")])
    }
    #expect(up.ok)
    #expect(stagedUploadBytes == uploadData)
    #expect(stagedUploadPath?.hasSuffix("/doc.txt") == true)
    #expect(!FileManager.default.fileExists(atPath: stagedUploadPath!))

    // Raw upload without client file data is refused (cannot read Mac files).
    let badUpload = execute(RemoteExecRequest(argv: ["upload", "#file", "/etc/passwd"]), dir: dir) { _, _ in
        Issue.record("upload without uploads payload must be rejected")
        return Response(ok: true, sections: [])
    }
    #expect(!badUpload.ok)
    #expect(badUpload.stderr.contains("file contents"))
}

@Test func managedDownloadFollowsArtifactPathNotProse() throws {
    let dir = TempDir("rb-dl")
    defer { dir.cleanup() }
    // A name with " (" once cut the parsed path short and dropped the file.
    let dlBytes = Data("col1,col2\n1,2\n".utf8)
    let dlFile = dir.file("downloads").appendingPathComponent("report (2).pdf")
    let dl = execute(RemoteExecRequest(argv: ["download", "e8", "--json"], wantFile: true), dir: dir) { _, _ in
        try? PrivateFile.write(dlBytes, toPath: dlFile.path)
        return Response(ok: true, sections: [.result("saved \(dlFile.path) (\(dlBytes.count) bytes)")], artifactPath: dlFile.path)
    }
    #expect(dl.ok)
    #expect(dl.file?.name == "report (2).pdf")
    #expect(dl.file.flatMap { Data(base64Encoded: $0.data) } == dlBytes)
    let placeholder = try #require(dl.file?.placeholder)
    #expect(dl.stdout.contains(placeholder))
    #expect(!dl.stdout.contains(dir.path))
    #expect(!FileManager.default.fileExists(atPath: dlFile.path))

    // A path the bridge did not choose and that is not a managed download never leaves the host.
    let foreign = execute(RemoteExecRequest(argv: ["download", "e8"], wantFile: true), dir: dir) { _, _ in
        Response(ok: true, sections: [.result("saved /etc/hosts")], artifactPath: "/etc/hosts")
    }
    #expect(foreign.ok)
    #expect(foreign.file == nil)
}

@Test func remoteSecretSurvivesDoubleDashAndIsRedactedWithItsBasicAuthForm() throws {
    let dir = TempDir("rb-secret")
    defer { dir.cleanup() }
    // `--` before the target once turned an appended --secret-cmd into two more arguments.
    nonisolated(unsafe) var seen: [String] = []
    let fill = execute(RemoteExecRequest(argv: ["fill", "--", "-odd-target"], secret: "hunter2-pass"), dir: dir) { req, _ in
        seen = req.args
        return Response(ok: true, sections: [.result("filled \(req.args[0]) with \(req.args[1])")])
    }
    #expect(fill.ok, "\(fill.stderr)")
    #expect(seen == ["-odd-target", "hunter2-pass"])
    #expect(!fill.stdout.contains("hunter2-pass"))

    let basic = Data("alice:hunter2-pass".utf8).base64EncodedString()
    let goto = execute(RemoteExecRequest(argv: ["goto", "https://example.test", "--basic-auth", "alice"], secret: "hunter2-pass"), dir: dir) { req, _ in
        #expect(req.options["basic-auth-user"] == "alice")
        #expect(req.options["basic-auth-password"] == "hunter2-pass")
        return Response(ok: true, sections: [.result("Authorization: Basic \(basic)")])
    }
    #expect(goto.ok)
    #expect(!goto.stdout.contains(basic))

    let wrongCommand = execute(RemoteExecRequest(argv: ["click", "e1"], secret: "x"), dir: dir) { _, _ in
        Issue.record("a secret on a command that takes none must be refused")
        return Response(ok: true, sections: [])
    }
    #expect(!wrongCommand.ok)
    #expect(wrongCommand.stderr.contains("does not take --secret-cmd"))
}

@Test func mediaSetStagesTheFileInsteadOfSendingBase64ThroughTheSocket() throws {
    let dir = TempDir("rb-media")
    defer { dir.cleanup() }
    let bytes = Data([0, 0, 0, 0x20, 0x66, 0x74, 0x79, 0x70])
    nonisolated(unsafe) var uri: String?
    nonisolated(unsafe) var staged: String?
    let resp = execute(RemoteExecRequest(argv: ["media", "set", "clip.mp4"],
                                         uploads: [RemoteFile(name: "clip.mp4", data: bytes.base64EncodedString())]), dir: dir) { req, _ in
        #expect(req.args == ["clip.mp4"])
        #expect(req.options["kind"] == "both")
        #expect(req.options["data"] == nil)
        staged = req.options[MediaFile.stagedOption]
        uri = staged.flatMap { try? MediaFile.readStaged($0, stagingFolder: dir.file("tmp")) }
        return Response(ok: true, sections: [.result("both from clip.mp4")])
    }
    #expect(resp.ok)
    #expect(uri == "data:video/mp4;base64,\(bytes.base64EncodedString())")
    #expect(!FileManager.default.fileExists(atPath: staged!))
    // The app refuses a staged path outside its staging folder.
    #expect(throws: Failure.self) { try MediaFile.readStaged("/etc/hosts.mp4", stagingFolder: dir.file("tmp")) }

    let tooBig = execute(RemoteExecRequest(argv: ["media", "set", "big.mp4"],
                                           uploads: [RemoteFile(name: "big.mp4", data: Data(count: MediaFile.maxBytes + 1).base64EncodedString())]),
                         dir: dir) { _, _ in
        Issue.record("an oversized media file must not reach the app")
        return Response(ok: true, sections: [])
    }
    #expect(tooBig.stderr.contains("up to 25 MB"))
}

// MARK: Shared runner, local side

@Test func localRunnerWritesTextAnswersAndStagesMedia() throws {
    let dir = TempDir("runner-local")
    defer { dir.cleanup() }
    let paths = Autoweb.Paths(root: dir.file("root"))
    let clip = dir.file("clip.webm")
    try Data([1, 2, 3]).write(to: clip)
    nonisolated(unsafe) var stagedSeen: String?
    let host = CLIHost(isRunning: { true }, send: { req, _ in
        switch req.command {
        case "media set":
            stagedSeen = req.options[MediaFile.stagedOption]
            #expect(stagedSeen?.hasPrefix(paths.stagingFolder.path + "/") == true)
            #expect(stagedSeen.flatMap { FileManager.default.contents(atPath: $0) } == Data([1, 2, 3]))
            return Response(ok: true, sections: [.result("both from clip.webm")])
        default:
            return Response(ok: true, sections: [.result("# Title\nbody"), Section("Page", "- URL: x", format: .fields, context: true)])
        }
    })

    let media = try #require(parsedRun(["media", "set", "clip.webm"]))
    let mediaOut = CLIRunner.run(media, defaultWorkspace: "w", host: host, files: LocalFileBridge(cwd: dir.url, paths: paths))
    #expect(mediaOut.exitCode == 0)
    #expect(!FileManager.default.fileExists(atPath: stagedSeen!))

    let markdown = try #require(parsedRun(["markdown", "-o", "page.md"]))
    let out = CLIRunner.run(markdown, defaultWorkspace: "w", host: host, files: LocalFileBridge(cwd: dir.url, paths: paths))
    #expect(out.exitCode == 0)
    #expect(out.stdout.contains(dir.file("page.md").path))
    #expect(try String(contentsOf: dir.file("page.md"), encoding: .utf8) == "# Title\nbody\n")
    #expect(mode(dir.file("page.md").path) == 0o600)

    // Offline commands answer without launching; others report why the launch failed.
    let offline = CLIHost(isRunning: { false }, launch: { "no app here" }, send: { _, _ in nil })
    let close = CLIRunner.run(try #require(parsedRun(["close"])), defaultWorkspace: "w", host: offline,
                              files: LocalFileBridge(cwd: dir.url, paths: paths))
    #expect(close.stdout == "autoweb is not running\n")
    let goto = CLIRunner.run(try #require(parsedRun(["goto", "https://x.test"])), defaultWorkspace: "w", host: offline,
                             files: LocalFileBridge(cwd: dir.url, paths: paths))
    #expect(goto.stderr == "autoweb: no app here\n")
    #expect(goto.exitCode == 1)
}

@Test func proxyPasswordMovesToAnOptionAndItsBasicFormIsHidden() throws {
    var invocation = try #require(parsedRun(["profile", "proxy", "set", "work", "http://bob:s3cret-pw@proxy.test:8080"]))
    let secrets = try CLIRunner.bindSecrets(&invocation, secret: nil)
    #expect(invocation.args[1] == "http://bob@proxy.test:8080")
    #expect(invocation.options["proxy-password"] == "s3cret-pw")
    #expect(secrets.contains("s3cret-pw"))
    #expect(secrets.contains(Data("bob:s3cret-pw".utf8).base64EncodedString()))
}

private func parsedRun(_ argv: [String]) -> Invocation? {
    guard case .run(let invocation)? = try? CLIParser.parse(argv) else { return nil }
    return invocation
}

// MARK: HTTP Server

private func connectLoopback(port: UInt16) throws -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    #expect(fd >= 0)
    // The server may close before a test finishes writing; that must be an error, not SIGPIPE.
    POSIXIO.setSocketOption(fd, SO_NOSIGPIPE, Int32(1))
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    addr.sin_port = port.bigEndian
    let ok = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
    }
    guard ok else {
        close(fd)
        throw Failure("connect failed")
    }
    return fd
}

private func readHTTPReply(_ fd: Int32) throws -> (status: Int, body: Data) {
    guard case .ok(let raw) = SocketClient.readAll(fd, untilNewline: false, timeout: .seconds(5)) else { throw Failure("HTTP read failed") }
    let range = try #require(raw.range(of: Data([13, 10, 13, 10])))
    let statusLine = String(decoding: raw[..<range.lowerBound], as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
    return (Int(statusLine.split(separator: " ").dropFirst().first ?? "") ?? 0, Data(raw[range.upperBound...]))
}

private func rawHTTP(port: UInt16, request: String) throws -> (status: Int, body: Data) {
    let fd = try connectLoopback(port: port)
    defer { close(fd) }
    SocketClient.writeAll(fd, Data(request.utf8))
    return try readHTTPReply(fd)
}

@Test func httpServerEnforcesSecurityAndServesEndpoints() throws {
    let dir = TempDir("rb-http")
    defer { dir.cleanup() }
    let server = try RemoteBridgeServer(config: .init(
        port: 0,
        token: "tok-123",
        allowedUsers: ["gavin@example.com"],
        hostName: "mac-test",
        downloadsRoot: dir.file("downloads"),
        stagingFolder: dir.file("tmp"),
        backend: { req, _ in Response(ok: true, sections: [.result("ran \(req.command) in \(req.workspace)")]) }
    ))
    server.start()
    defer { server.stop() }

    // Health, CLI, Skill over valid Host
    let health = try rawHTTP(port: server.port, request: "GET /v1/health HTTP/1.1\r\nHost: autoweb.tail401889.ts.net\r\n\r\n")
    #expect(health.status == 200)
    let decodedHealth = try JSONDecoder().decode(RemoteHealth.self, from: health.body)
    #expect(decodedHealth.service == "autoweb")
    #expect(decodedHealth.host == "mac-test")

    let cli = try rawHTTP(port: server.port, request: "GET /v1/cli HTTP/1.1\r\nHost: 127.0.0.1:\(server.port)\r\n\r\n")
    #expect(cli.status == 200)
    #expect(String(decoding: cli.body, as: UTF8.self).hasPrefix("#!/usr/bin/env python3"))

    let skill = try rawHTTP(port: server.port, request: "GET /v1/skill HTTP/1.1\r\nHost: 127.0.0.1:\(server.port)\r\n\r\n")
    #expect(skill.status == 200)
    #expect(String(decoding: skill.body, as: UTF8.self) == SkillContent.markdown)

    // IPv6 loopback Host, bracketed with a port.
    #expect(try rawHTTP(port: server.port, request: "GET /v1/health HTTP/1.1\r\nHost: [::1]:\(server.port)\r\n\r\n").status == 200)

    // Origin rejected (CSRF), untrusted Host rejected (DNS rebinding)
    let origin = try rawHTTP(port: server.port, request: "GET /v1/health HTTP/1.1\r\nHost: 127.0.0.1:\(server.port)\r\nOrigin: https://evil.test\r\n\r\n")
    #expect(origin.status == 403)
    let badHost = try rawHTTP(port: server.port, request: "GET /v1/health HTTP/1.1\r\nHost: attacker.com\r\n\r\n")
    #expect(badHost.status == 403)

    // Token and Tailscale-User-Login enforcement on POST /v1/exec
    let payload = try JSONEncoder().encode(RemoteExecRequest(argv: ["goto", "https://example.com"], defaultWorkspace: "vm1"))
    let bodyStr = String(decoding: payload, as: UTF8.self)

    let noTok = try rawHTTP(port: server.port, request: "POST /v1/exec HTTP/1.1\r\nHost: 127.0.0.1:\(server.port)\r\nContent-Length: \(payload.count)\r\n\r\n\(bodyStr)")
    #expect(noTok.status == 401)

    let wrongUser = try rawHTTP(port: server.port, request: "POST /v1/exec HTTP/1.1\r\nHost: 127.0.0.1:\(server.port)\r\nAuthorization: Bearer tok-123\r\nTailscale-User-Login: other@example.com\r\nContent-Length: \(payload.count)\r\n\r\n\(bodyStr)")
    #expect(wrongUser.status == 403)

    // A second Tailscale-User-Login once overwrote the first; now it is refused outright.
    let dupUser = try rawHTTP(port: server.port, request: "POST /v1/exec HTTP/1.1\r\nHost: 127.0.0.1:\(server.port)\r\nAuthorization: Bearer tok-123\r\nTailscale-User-Login: other@example.com\r\nTailscale-User-Login: gavin@example.com\r\nContent-Length: \(payload.count)\r\n\r\n\(bodyStr)")
    #expect(dupUser.status == 400)

    let good = try rawHTTP(port: server.port, request: "POST /v1/exec HTTP/1.1\r\nHost: autoweb.tail401889.ts.net\r\nAuthorization: Bearer tok-123\r\nTailscale-User-Login: gavin@example.com\r\nContent-Length: \(payload.count)\r\n\r\n\(bodyStr)")
    #expect(good.status == 200)
    let execResp = try JSONDecoder().decode(RemoteExecResponse.self, from: good.body)
    #expect(execResp.ok)
    #expect(execResp.stdout.contains("ran goto in vm1"))
}

@Test func httpServerRefusesMalformedOversizedAndSlowRequests() throws {
    let server = try RemoteBridgeServer(config: .init(port: 0, hostName: "mac-test", readTimeout: .milliseconds(400), backend: { _, _ in nil }))
    server.start()
    defer { server.stop() }
    let host = "Host: 127.0.0.1:\(server.port)\r\n"

    #expect(try rawHTTP(port: server.port, request: "GARBAGE\r\n\r\n").status == 400)
    #expect(try rawHTTP(port: server.port, request: "GET /v1/health HTTP/1.1\r\n\(host)Host: evil.test\r\n\r\n").status == 400)
    #expect(try rawHTTP(port: server.port, request: "GET /v1/health HTTP/1.1\r\n\(host)Content-Length: 0\r\nContent-Length: 5\r\n\r\n").status == 400)
    #expect(try rawHTTP(port: server.port, request: "POST /v1/exec HTTP/1.1\r\n\(host)Transfer-Encoding: chunked\r\n\r\n0\r\n\r\n").status == 400)
    #expect(try rawHTTP(port: server.port, request: "POST /v1/exec HTTP/1.1\r\n\(host)Content-Length: +5\r\n\r\nhello").status == 400)
    #expect(try rawHTTP(port: server.port, request: "GET /v1/health HTTP/1.1\r\n\(host)Bad Name: x\r\n\r\n").status == 400)
    #expect(try rawHTTP(port: server.port, request: "POST /v1/exec HTTP/1.1\r\n\(host)\r\n").status == 411)
    #expect(try rawHTTP(port: server.port, request: "POST /v1/exec HTTP/1.1\r\n\(host)Content-Length: \(RemoteBridge.maxHTTPBodyBytes + 1)\r\n\r\n").status == 413)
    let bigHeader = "X-Fill: " + String(repeating: "a", count: RemoteBridge.maxHeaderBytes) + "\r\n"
    #expect(try rawHTTP(port: server.port, request: "GET /v1/health HTTP/1.1\r\n\(host)\(bigHeader)\r\n").status == 431)

    // A slow drip gets one total deadline, not a fresh timeout per read.
    let fd = try connectLoopback(port: server.port)
    defer { close(fd) }
    let started = ContinuousClock.now
    for piece in ["GET /v1/health HTTP/1.1\r\n", host, "X-A: 1\r\n", "X-B: 2\r\n", "X-C: 3\r\n", "X-D: 4\r\n"] {
        SocketClient.writeAll(fd, Data(piece.utf8))
        // Each piece arrives well inside any per-read timeout; stop once the server answers.
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        if poll(&pfd, 1, 150) > 0 { break }
    }
    #expect(try readHTTPReply(fd).status == 408)
    #expect(ContinuousClock.now - started < .seconds(3))
}

@Test func httpServerStopsCleanlyAndRefusesNewConnections() throws {
    let server = try RemoteBridgeServer(config: .init(port: 0, hostName: "mac-test", backend: { _, _ in nil }))
    let port = server.port
    server.start()
    #expect(try rawHTTP(port: port, request: "GET /v1/health HTTP/1.1\r\nHost: localhost\r\n\r\n").status == 200)
    server.stop()
    server.stop()
    #expect(throws: Failure.self) { _ = try connectLoopback(port: port) }

    // A server that never started still releases its socket.
    let idle = try RemoteBridgeServer(config: .init(port: 0, hostName: "mac-test", backend: { _, _ in nil }))
    let idlePort = idle.port
    idle.stop()
    #expect(throws: Failure.self) { _ = try connectLoopback(port: idlePort) }
}

// MARK: Python remote CLI

private struct PythonRun {
    let status: Int32
    let out: String
    let err: String
}

private func runPython(_ arguments: [String], env extra: [String: String] = [:]) async throws -> PythonRun {
    // Run off the Swift Concurrency cooperative pool so blocking process waits do not starve async tests.
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global().async {
            do {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
                proc.arguments = arguments
                var env = ProcessInfo.processInfo.environment
                env.removeValue(forKey: "AUTOWEB_WORKSPACE")
                for (k, v) in extra { env[k] = v }
                proc.environment = env
                let outPipe = Pipe(), errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe
                try proc.run()
                // Drain stderr concurrently while reading stdout so >64 KB on either pipe cannot deadlock waitUntilExit.
                final class LockedData: @unchecked Sendable {
                    private let lock = NSLock()
                    private var value = Data()
                    func set(_ data: Data) { lock.withLock { value = data } }
                    func get() -> Data { lock.withLock { value } }
                }
                let errBox = LockedData()
                let errHandle = errPipe.fileHandleForReading
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global().async {
                    errBox.set(errHandle.readDataToEndOfFile())
                    group.leave()
                }
                let out = outPipe.fileHandleForReading.readDataToEndOfFile()
                group.wait()
                proc.waitUntilExit()
                continuation.resume(returning: PythonRun(
                    status: proc.terminationStatus,
                    out: String(decoding: out, as: UTF8.self),
                    err: String(decoding: errBox.get(), as: UTF8.self)
                ))
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}

/// The served script, loaded as a module, with `code` run against it as `cli`.
private func pythonEval(_ code: String, dir: TempDir) async throws -> PythonRun {
    let script = dir.file("autoweb_remote.py")
    if !FileManager.default.fileExists(atPath: script.path) { try PrivateFile.write(Data(RemoteCLI.script.utf8), toPath: script.path) }
    let prelude = "import importlib.util, json, sys\n"
        + "spec = importlib.util.spec_from_file_location('cli', \(String(reflecting: script.path)))\n"
        + "cli = importlib.util.module_from_spec(spec); spec.loader.exec_module(cli)\n"
    return try await runPython(["-I", "-c", prelude + code], env: ["HOME": dir.path])
}

@Test func pythonRemoteCLIConstantsMatchSwift() async throws {
    let dir = TempDir("rb-py-consts")
    defer { dir.cleanup() }
    let run = try await pythonEval("""
        print(json.dumps({"value_flags": sorted(cli.VALUE_FLAGS), "skill_paths": cli.SKILL_PATHS, "port": cli.DEFAULT_PORT,
                          "secret_bytes": cli.MAX_SECRET_BYTES, "secret_timeout": cli.SECRET_TIMEOUT, "media": cli.MAX_MEDIA_BYTES}))
        """, dir: dir)
    #expect(run.status == 0, "\(run.err)")
    let values = try #require(try JSONSerialization.jsonObject(with: Data(run.out.utf8)) as? [String: Any])
    #expect(Set(values["value_flags"] as? [String] ?? []) == CommandRegistry.valueFlags)
    #expect(values["skill_paths"] as? [String: String] == Dictionary(uniqueKeysWithValues: LinkInstall.skillFiles.map { ($0.key, $0.value) }))
    #expect(values["port"] as? Int == Int(RemoteBridge.defaultPort))
    #expect(values["secret_bytes"] as? Int == SecretSource.maxBytes)
    #expect(values["secret_timeout"] as? Int == SecretSource.commandTimeout)
    #expect(values["media"] as? Int == MediaFile.maxBytes)
}

@Test func pythonSecretCommandAndPrivateFilesAreSafe() async throws {
    let dir = TempDir("rb-py-secret")
    defer { dir.cleanup() }
    // Only a command that exits 0 gives a secret, and it reads the first line.
    let ok = try await pythonEval("print(cli.read_secret_cmd(\"printf 'line-one\\\\nline-two'\"))", dir: dir)
    #expect(ok.out == "line-one\n", "\(ok.err)")
    let failed = try await pythonEval("cli.read_secret_cmd('printf partial; exit 3')", dir: dir)
    #expect(failed.status == 1)
    #expect(failed.err.contains("exited with status 3"))
    // stdin is closed, so a command that reads it cannot hang.
    let stdin = try await pythonEval("print(cli.read_secret_cmd('read x; echo got-$x-end'))", dir: dir)
    #expect(stdin.out == "got--end\n", "\(stdin.err)")

    // A symlink planted at the target is replaced by nothing and written through never.
    let victim = dir.file("victim")
    try Data("keep".utf8).write(to: victim)
    try FileManager.default.createSymbolicLink(atPath: dir.file("out.txt").path, withDestinationPath: victim.path)
    let link = try await pythonEval("cli.write_private_file(\(String(reflecting: dir.file("out.txt").path)), b'evil')", dir: dir)
    #expect(link.status == 1)
    #expect(try String(contentsOf: victim, encoding: .utf8) == "keep")
    let plain = try await pythonEval("cli.write_private_file(\(String(reflecting: dir.file("new.txt").path)), b'fresh')", dir: dir)
    #expect(plain.status == 0, "\(plain.err)")
    #expect(mode(dir.file("new.txt").path) == 0o600)

    // Help never runs the secret command.
    let marker = dir.file("ran")
    let split = try await pythonEval("print(cli.split_argv(['fill', 'e1', '--secret-cmd', 'touch \(marker.path)', '--help'])[-1])", dir: dir)
    #expect(split.out == "True\n")
    #expect(!FileManager.default.fileExists(atPath: marker.path))
}

@Test func pythonRemoteCLIEndToEndAgainstBridge() async throws {
    let dir = TempDir("rb-py")
    defer { dir.cleanup() }
    let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    nonisolated(unsafe) var lastUploadedBytes: Data?

    let server = try RemoteBridgeServer(config: .init(
        port: 0,
        hostName: "mac-host",
        downloadsRoot: dir.file("downloads"),
        stagingFolder: dir.file("tmp"),
        backend: { req, _ in
            switch req.command {
            case "goto":
                return Response(ok: true, sections: [.result("loaded \(req.args[0]) in ws=\(req.workspace)")])
            case "screenshot":
                let out = req.options["out"] ?? ""
                try? PrivateFile.write(pngBytes, toPath: out)
                return Response(ok: true, sections: [.result("saved \(out) (8 bytes)")], artifactPath: out)
            case "markdown":
                return Response(ok: true, sections: [.result("# Repo List\n- autoweb\n- slip")])
            case "upload":
                lastUploadedBytes = req.args.dropFirst().first.flatMap { FileManager.default.contents(atPath: $0) }
                return Response(ok: true, sections: [.result("uploaded \(req.args.count - 1) file")])
            case "fill":
                // Deliberately echo the filled secret to prove client + server redaction.
                return Response(ok: true, sections: [.result("filled \(req.args[0]) with \(req.args[1])")])
            default:
                return Response(ok: true, sections: [.result(req.command)])
            }
        }
    ))
    server.start()
    defer { server.stop() }

    // Fetch the exact script served from /v1/cli and execute it with python3.
    let cliResp = try rawHTTP(port: server.port, request: "GET /v1/cli HTTP/1.1\r\nHost: 127.0.0.1:\(server.port)\r\n\r\n")
    #expect(cliResp.status == 200)
    let cliPath = dir.file("autoweb").path
    try PrivateFile.write(cliResp.body, toPath: cliPath)
    chmod(cliPath, 0o755)
    let home = dir.file("home")
    func runPy(_ args: [String]) async throws -> PythonRun {
        try await runPython([cliPath] + args, env: ["AUTOWEB_URL": "http://127.0.0.1:\(server.port)", "HOME": home.path])
    }

    let st = try await runPy(["remote", "status"])
    #expect(st.status == 0)
    #expect(st.out.contains("Host:      mac-host"))

    let go = try await runPy(["goto", "https://github.com/gstark"])
    #expect(go.status == 0)
    #expect(go.out.contains("loaded https://github.com/gstark in ws="))

    // screenshot -o writes the binary file on the client with 0600.
    let shotOut = dir.file("shot.png").path
    let sh = try await runPy(["screenshot", "-o", shotOut])
    #expect(sh.status == 0)
    #expect(FileManager.default.contents(atPath: shotOut) == pngBytes)
    #expect(mode(shotOut) == 0o600)

    // Without -o the client picks the path and puts it where the host's placeholder was, also in --json.
    let saved = home.appendingPathComponent(".local/share/autoweb/downloads/screenshot.png").path
    let plain = try await runPy(["screenshot", "--json"])
    #expect(plain.status == 0, "\(plain.err)")
    let reply = try #require(try JSONSerialization.jsonObject(with: Data(plain.out.utf8)) as? [String: Any])
    #expect(reply["result"] as? String == "saved \(saved) (8 bytes)")
    #expect(FileManager.default.contents(atPath: saved) == pngBytes)

    // markdown -o writes text on the client.
    let mdOut = dir.file("repos.md").path
    let md = try await runPy(["markdown", "-o", mdOut])
    #expect(md.status == 0)
    #expect(try String(contentsOfFile: mdOut, encoding: .utf8).contains("autoweb"))

    let upFile = dir.file("payload.txt")
    try Data("vm-payload-123".utf8).write(to: upFile)
    let up = try await runPy(["upload", "#file", upFile.path])
    #expect(up.status == 0)
    #expect(lastUploadedBytes == Data("vm-payload-123".utf8))

    // fill --secret-cmd reads the secret on the client and redacts it from the reply.
    let fill = try await runPy(["fill", "#pw", "--secret-cmd", "printf 'topsecret42'"])
    #expect(fill.status == 0, "\(fill.err)")
    #expect(!fill.out.contains("topsecret42"))
    #expect(fill.out.contains("<hidden>"))

    let q = try await runPy(["quit"])
    #expect(q.status == 1)
    #expect(q.err.contains("not available to remote clients"))

    // install skill refuses an unknown flag instead of ignoring it.
    let skill = try await runPy(["install", "skill", "claude", "--forse"])
    #expect(skill.status == 1)
    #expect(skill.err.contains("--forse"))
}
