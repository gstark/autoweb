import AutowebCore
import Darwin
import Foundation
import Testing

// MARK: Policy

@Test func remotePolicyBlocksHostDestructiveCommandsAndHeaders() throws {
    for argv in [["quit"], ["ws", "close-all"], ["profile", "delete", "work"], ["install", "cli"], ["update", "install"],
                 ["ext", "load", "/tmp/ext"], ["serve", "start"], ["video", "start"]] {
        let resp = RemoteBridge.execute(RemoteExecRequest(argv: argv)) { _, _ in
            Issue.record("blocked command \(argv) must never reach backend")
            return Response(ok: true, sections: [])
        }
        #expect(!resp.ok)
        #expect(resp.exitCode == 1)
        #expect(resp.stderr.contains("not available to remote clients"))
    }

    let globalCfg = RemoteBridge.execute(RemoteExecRequest(argv: ["config", "set", "adblock", "on", "--global"])) { _, _ in
        Issue.record("--global must be rejected")
        return Response(ok: true, sections: [])
    }
    #expect(!globalCfg.ok)
    #expect(globalCfg.stderr.contains("--global"))

    let hostSecret = RemoteBridge.execute(RemoteExecRequest(argv: ["fill", "e1", "--secret-cmd", "echo nope"])) { _, _ in
        Issue.record("host-side --secret-cmd must be rejected")
        return Response(ok: true, sections: [])
    }
    #expect(!hostSecret.ok)
    #expect(hostSecret.stderr.contains("on the client"))

    #expect(RemotePolicy.validateHeaders(["host": "127.0.0.1:19415"]) == nil)
    #expect(RemotePolicy.validateHeaders(["host": "localhost:19415"]) == nil)
    #expect(RemotePolicy.validateHeaders(["host": "autoweb.tail401889.ts.net"]) == nil)
    #expect(RemotePolicy.validateHeaders(["host": "autoweb.tail401889.ts.net:443"]) == nil)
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
    let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4])
    nonisolated(unsafe) var stagedPathSeen: String?

    let shot = RemoteBridge.execute(RemoteExecRequest(
        argv: ["screenshot"],
        defaultWorkspace: "vm-linux-1",
        wantFile: true,
        outLabel: "/home/agent/shot.png"
    )) { req, _ in
        #expect(req.workspace == "vm-linux-1")
        #expect(req.command == "screenshot")
        let out = req.options["out"]!
        #expect(out != "/home/agent/shot.png")
        stagedPathSeen = out
        try? PrivateFile.write(pngBytes, toPath: out)
        return Response(ok: true, sections: [.result("saved \(out) (10x10, \(pngBytes.count) bytes)")])
    }
    #expect(shot.ok)
    #expect(shot.file?.name == "shot.png")
    #expect(shot.file.flatMap { Data(base64Encoded: $0.data) } == pngBytes)
    #expect(shot.stdout.contains("/home/agent/shot.png"))
    #expect(!shot.stdout.contains(stagedPathSeen!))
    #expect(!FileManager.default.fileExists(atPath: stagedPathSeen!))

    // Upload stages client bytes into a private temp file and removes it afterwards.
    let uploadData = Data("hello from vm".utf8)
    nonisolated(unsafe) var stagedUploadPath: String?
    nonisolated(unsafe) var stagedUploadBytes: Data?
    let up = RemoteBridge.execute(RemoteExecRequest(
        argv: ["upload", "#file", "doc.txt"],
        defaultWorkspace: "vm-linux-1",
        uploads: [RemoteFile(name: "../../doc.txt", data: uploadData.base64EncodedString())]
    )) { req, _ in
        stagedUploadPath = req.args.last
        stagedUploadBytes = stagedUploadPath.flatMap { FileManager.default.contents(atPath: $0) }
        return Response(ok: true, sections: [.result("set 1 file on #file: doc.txt")])
    }
    #expect(up.ok)
    #expect(stagedUploadBytes == uploadData)
    #expect(!FileManager.default.fileExists(atPath: stagedUploadPath!))

    // Raw upload without client file data is refused (cannot read Mac files).
    let badUpload = RemoteBridge.execute(RemoteExecRequest(argv: ["upload", "#file", "/etc/passwd"])) { _, _ in
        Issue.record("upload without uploads payload must be rejected")
        return Response(ok: true, sections: [])
    }
    #expect(!badUpload.ok)
    #expect(badUpload.stderr.contains("file contents"))

    // Managed download (without -o) streams the file from downloadsRoot and deletes the host copy.
    let dir = TempDir("rb-dl")
    let dlBytes = Data("col1,col2\n1,2\n".utf8)
    let dlFile = dir.file("report.csv")
    let dl = RemoteBridge.execute(RemoteExecRequest(argv: ["download", "e8"], wantFile: true), downloadsRoot: dir.url) { _, _ in
        try? PrivateFile.write(dlBytes, toPath: dlFile.path)
        return Response(ok: true, sections: [.result("saved \(dlFile.path) (\(dlBytes.count) bytes)")])
    }
    #expect(dl.ok)
    #expect(dl.file?.name == "report.csv")
    #expect(dl.file.flatMap { Data(base64Encoded: $0.data) } == dlBytes)
    #expect(!FileManager.default.fileExists(atPath: dlFile.path))
}

// MARK: HTTP Server & End-to-End Python Remote CLI

private func rawHTTP(port: UInt16, request: String) throws -> (status: Int, body: Data) {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    #expect(fd >= 0)
    defer { close(fd) }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    addr.sin_port = port.bigEndian
    let ok = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
        }
    }
    #expect(ok)
    SocketClient.writeAll(fd, Data(request.utf8))
    guard case .ok(let raw) = SocketClient.readAll(fd, untilNewline: false, timeout: .seconds(5)) else {
        throw Failure("HTTP read failed")
    }
    let sep = Data([13, 10, 13, 10])
    let range = try #require(raw.range(of: sep))
    let headerText = String(decoding: raw[..<range.lowerBound], as: UTF8.self)
    let statusLine = headerText.components(separatedBy: "\r\n").first ?? ""
    let status = Int(statusLine.split(separator: " ").dropFirst().first ?? "") ?? 0
    return (status, Data(raw[range.upperBound...]))
}

@Test func httpServerEnforcesSecurityAndServesEndpoints() throws {
    let server = try RemoteBridgeServer(config: .init(
        port: 0,
        token: "tok-123",
        allowedUsers: ["gavin@example.com"],
        hostName: "mac-test",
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

    let good = try rawHTTP(port: server.port, request: "POST /v1/exec HTTP/1.1\r\nHost: autoweb.tail401889.ts.net\r\nAuthorization: Bearer tok-123\r\nTailscale-User-Login: gavin@example.com\r\nContent-Length: \(payload.count)\r\n\r\n\(bodyStr)")
    #expect(good.status == 200)
    let execResp = try JSONDecoder().decode(RemoteExecResponse.self, from: good.body)
    #expect(execResp.ok)
    #expect(execResp.stdout.contains("ran goto in vm1"))
}

@Test func pythonRemoteCLIEndToEndAgainstBridge() throws {
    let dir = TempDir("rb-py")
    let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    nonisolated(unsafe) var lastUploadedBytes: Data?

    let server = try RemoteBridgeServer(config: .init(
        port: 0,
        hostName: "mac-host",
        backend: { req, _ in
            switch req.command {
            case "goto":
                return Response(ok: true, sections: [.result("loaded \(req.args[0]) in ws=\(req.workspace)")])
            case "screenshot":
                if let out = req.options["out"] { try? PrivateFile.write(pngBytes, toPath: out) }
                return Response(ok: true, sections: [.result("saved \(req.options["out"] ?? "") (8 bytes)")])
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

    func runPy(_ args: [String], extraEnv: [String: String] = [:]) throws -> (status: Int32, out: String, err: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = [cliPath] + args
        var env = ProcessInfo.processInfo.environment
        env["AUTOWEB_URL"] = "http://127.0.0.1:\(server.port)"
        env.removeValue(forKey: "AUTOWEB_WORKSPACE")
        for (k, v) in extraEnv { env[k] = v }
        proc.environment = env
        let outPipe = Pipe(), errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        return (
            proc.terminationStatus,
            String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
            String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        )
    }

    // 1. remote status
    let st = try runPy(["remote", "status"])
    #expect(st.status == 0)
    #expect(st.out.contains("Host:      mac-host"))

    // 2. goto uses hostname as default workspace
    let go = try runPy(["goto", "https://github.com/gstark"])
    #expect(go.status == 0)
    #expect(go.out.contains("loaded https://github.com/gstark in ws="))

    // 3. screenshot -o writes binary file locally on client with 0600
    let shotOut = dir.file("shot.png").path
    let sh = try runPy(["screenshot", "-o", shotOut])
    #expect(sh.status == 0)
    #expect(FileManager.default.contents(atPath: shotOut) == pngBytes)
    var sb = stat()
    #expect(stat(shotOut, &sb) == 0 && (sb.st_mode & 0o777) == 0o600)

    // 4. markdown -o writes text locally on client
    let mdOut = dir.file("repos.md").path
    let md = try runPy(["markdown", "-o", mdOut])
    #expect(md.status == 0)
    #expect(try String(contentsOfFile: mdOut, encoding: .utf8).contains("autoweb"))

    // 5. upload streams client file bytes to host
    let upFile = dir.file("payload.txt")
    try Data("vm-payload-123".utf8).write(to: upFile)
    let up = try runPy(["upload", "#file", upFile.path])
    #expect(up.status == 0)
    #expect(lastUploadedBytes == Data("vm-payload-123".utf8))

    // 6. fill --secret-cmd reads secret on client and redacts it from reply
    let fill = try runPy(["fill", "#pw", "--secret-cmd", "printf 'topsecret42'"])
    #expect(fill.status == 0)
    #expect(!fill.out.contains("topsecret42"))
    #expect(fill.out.contains("<hidden>"))

    // 7. quit is blocked remotely
    let q = try runPy(["quit"])
    #expect(q.status == 1)
    #expect(q.err.contains("not available to remote clients"))
}
