import Darwin
import Foundation
import Testing
import AutowebCore

private func tempSocketPath(_ label: String) -> String {
    "/tmp/aw-core-test-\(label)-\(UUID().uuidString.prefix(8)).sock"
}

private final class AtomicBool: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    func get() -> Bool { lock.withLock { value } }
}

@Test func socketRoundTripCarriesRequestAndResponse() throws {
    let path = tempSocketPath("rt")
    let handle = try SocketServer.serve(path: path) { request in
        Response(ok: true, sections: [.bare("\(request.workspace)|\(request.profile ?? "-")|\(request.command)|\(request.args.joined(separator: ","))")])
    }
    defer { handle.stop() }
    let request = Request(workspace: "w1", profile: "work", command: "tab new", args: ["https://example.com"], options: [:])
    let response = SocketClient.send(request, path: path, timeout: 5)
    #expect(response?.ok == true)
    #expect(response?.sections.first?.text == "w1|work|tab new|https://example.com")
}

@Test func socketFileIsOwnerOnly() throws {
    let path = tempSocketPath("perm")
    let handle = try SocketServer.serve(path: path) { _ in Response(ok: true, sections: []) }
    defer { handle.stop() }
    #expect(mode(path) == 0o600)
    #expect(SocketClient.isServing(path))
}

@Test func oversizedRequestIsRejectedWithoutRunningHandler() throws {
    let path = tempSocketPath("size")
    let called = AtomicBool()
    let handle = try SocketServer.serve(path: path, maxRequestBytes: 1024) { _ in
        called.set()
        return Response(ok: true, sections: [])
    }
    defer { handle.stop() }
    let request = Request(workspace: "w", command: "state load", args: [String(repeating: "a", count: 4096)], options: [:])
    let response = SocketClient.send(request, path: path, timeout: 5)
    #expect(!called.get())
    #expect(response?.ok == false)
    #expect(response?.error == "request too large")
}

@Test func slowClientTimesOut() throws {
    let path = tempSocketPath("slow")
    let handle = try SocketServer.serve(path: path, readTimeout: .milliseconds(300)) { _ in Response(ok: true, sections: []) }
    defer { handle.stop() }
    guard let fd = SocketClient.connect(path) else {
        Issue.record("could not connect")
        return
    }
    defer { close(fd) }
    _ = "{\"work".withCString { write(fd, $0, 6) }
    guard case .ok(let data) = SocketClient.readAll(fd, untilNewline: false, timeout: .seconds(3)) else {
        Issue.record("no reply")
        return
    }
    let response = try JSONDecoder().decode(Response.self, from: data)
    #expect(response.error == "request timed out")
}

@Test func malformedRequestGetsAnError() throws {
    let path = tempSocketPath("bad")
    let handle = try SocketServer.serve(path: path) { _ in Response(ok: true, sections: []) }
    defer { handle.stop() }
    guard let fd = SocketClient.connect(path) else {
        Issue.record("could not connect")
        return
    }
    defer { close(fd) }
    SocketClient.writeAll(fd, Data("not json\n".utf8))
    guard case .ok(let data) = SocketClient.readAll(fd, untilNewline: false, timeout: .seconds(3)) else {
        Issue.record("no reply")
        return
    }
    #expect(try JSONDecoder().decode(Response.self, from: data).error == "malformed request")
}

@Test func socketPathLongerThanSunPathIsRefused() {
    let path = "/tmp/aw-core-test-" + String(repeating: "x", count: 120) + ".sock"
    #expect(throws: Failure.self) { try SocketServer.serve(path: path) { _ in Response(ok: true, sections: []) } }
    #expect(SocketClient.connect(path) == nil)
}

@Test func clientReturnsNilWhenNobodyServes() {
    let path = tempSocketPath("none")
    #expect(!SocketClient.isServing(path))
    #expect(SocketClient.send(Request(workspace: "w", command: "version", args: [], options: [:]), path: path, timeout: 1) == nil)
}

@Test func lockOwnershipIsExclusive() throws {
    let dir = TempDir("lock")
    defer { dir.cleanup() }
    let socket = dir.file("autoweb.sock").path
    let first = Autoweb.lockOwnership(of: socket)
    #expect(first != nil)
    #expect(Autoweb.lockOwnership(of: socket) == nil)
    #expect(mode(socket + ".lock") == 0o600)
    if let first { close(first) }
    let again = Autoweb.lockOwnership(of: socket)
    #expect(again != nil)
    if let again { close(again) }
}

@Test func tempDirRemovesDirectoryOnDeinit() throws {
    let dirPath: String = try {
        let dir = TempDir("raii")
        try Data("probe".utf8).write(to: dir.file("file.txt"))
        #expect(FileManager.default.fileExists(atPath: dir.path))
        return dir.path
    }()
    #expect(!FileManager.default.fileExists(atPath: dirPath))
}

@Test func pathsAndRootResolution() {
    let home = URL(fileURLWithPath: "/Users/someone")
    let (root, isDefault) = Autoweb.resolveRoot(nil, home: home)
    #expect(root.path == "/Users/someone/Library/Application Support/autoweb")
    #expect(isDefault)
    #expect(Autoweb.resolveRoot("", home: home).isDefault)
    let custom = Autoweb.resolveRoot("/tmp/aw-core-test-x/../aw-root", home: home)
    #expect(custom.root.path == "/tmp/aw-root")
    #expect(!custom.isDefault)
    let paths = Autoweb.Paths(root: URL(fileURLWithPath: "/tmp/r"))
    #expect(paths.socket == "/tmp/r/autoweb.sock")
    #expect(paths.profilesFolder.path == "/tmp/r/profiles")
    #expect(paths.cefFolder.path == "/tmp/r/cef")
    #expect(paths.logsFolder.path == "/tmp/r/logs")
    #expect(paths.configFile.path == "/tmp/r/config.json")
    #expect(Autoweb.isTestBuild("com.gstark.autoweb.test"))
    #expect(!Autoweb.isTestBuild("com.gstark.autoweb"))
    #expect(Autoweb.maxRequestBytes == 16 << 20)
    #expect(SemVer(Autoweb.version) != nil)
}

@Test func versionMatchesTopLevelVersionFile() throws {
    let versionURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("VERSION")
    try #require(FileManager.default.fileExists(atPath: versionURL.path), "top-level VERSION file must exist")
    let onDisk = try String(contentsOf: versionURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    #expect(SemVer(Autoweb.version) != nil)
    #expect(Autoweb.version == onDisk, "Autoweb.version must match top-level VERSION")
}

@Test func socketServerHandleStopsCleanlyAndUnlinksSocket() throws {
    let dir = TempDir("sock-stop")
    defer { dir.cleanup() }
    let path = dir.file("sub/autoweb.sock").path
    let handle = try SocketServer.serve(path: path) { _ in
        Response(ok: true, sections: [.bare("pong")])
    }
    #expect(mode(dir.file("sub").path) == 0o700)
    #expect(mode(path) == 0o600)
    let first = SocketClient.send(Request(workspace: "w", command: "ping", args: [], options: [:]), path: path, timeout: 5)
    #expect(first?.sections.first?.text == "pong")

    handle.stop()
    handle.stop()  // idempotent
    #expect(!FileManager.default.fileExists(atPath: path))
    #expect(!SocketClient.isServing(path))
}

@Test func socketClientEnforcesMaxResponseBytes() throws {
    let path = tempSocketPath("resp-cap")
    let handle = try SocketServer.serve(path: path) { _ in
        Response(ok: true, sections: [.bare(String(repeating: "x", count: 4096))])
    }
    defer { handle.stop() }
    let request = Request(workspace: "w", command: "big", args: [], options: [:])
    #expect(SocketClient.send(request, path: path, timeout: 5, maxResponseBytes: 512) == nil)
    #expect(SocketClient.send(request, path: path, timeout: 5, maxResponseBytes: 16_384)?.ok == true)
}

@Test func socketServerBoundsConcurrentConnections() throws {
    let path = tempSocketPath("cap")
    final class Counter: @unchecked Sendable {
        let lock = NSLock()
        var current = 0
        var peak = 0
        var okCount = 0
        func enter() {
            lock.withLock {
                current += 1
                if current > peak { peak = current }
            }
        }
        func leave() {
            lock.withLock { current -= 1 }
        }
        func recordOK() {
            lock.withLock { okCount += 1 }
        }
    }
    let counter = Counter()
    let handle = try SocketServer.serve(path: path, maxConcurrentConnections: 2) { _ in
        counter.enter()
        try? await Task.sleep(for: .milliseconds(80))
        counter.leave()
        return Response(ok: true, sections: [.bare("ok")])
    }
    defer { handle.stop() }
    // Run blocking SocketClient.send calls on GCD threads rather than Swift Concurrency's cooperative pool so they
    // never starve the server's async handler Tasks.
    let group = DispatchGroup()
    for _ in 0..<6 {
        group.enter()
        DispatchQueue.global().async {
            if SocketClient.send(Request(workspace: "w", command: "ping", args: [], options: [:]), path: path, timeout: 5)?.ok == true {
                counter.recordOK()
            }
            group.leave()
        }
    }
    group.wait()
    #expect(counter.okCount == 6)
    #expect(counter.peak <= 2)
    #expect(counter.peak >= 1)
}
