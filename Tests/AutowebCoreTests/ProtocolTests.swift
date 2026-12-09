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
    defer { unlink(path) }
    try SocketServer.serve(path: path) { request in
        Response(ok: true, sections: [.bare("\(request.workspace)|\(request.profile ?? "-")|\(request.command)|\(request.args.joined(separator: ","))")])
    }
    let request = Request(workspace: "w1", profile: "work", command: "tab new", args: ["https://example.com"], options: [:])
    let response = SocketClient.send(request, path: path, timeout: 5)
    #expect(response?.ok == true)
    #expect(response?.sections.first?.text == "w1|work|tab new|https://example.com")
}

@Test func socketFileIsOwnerOnly() throws {
    let path = tempSocketPath("perm")
    defer { unlink(path) }
    try SocketServer.serve(path: path) { _ in Response(ok: true, sections: []) }
    var st = stat()
    #expect(lstat(path, &st) == 0)
    #expect(st.st_mode & 0o777 == 0o600)
    #expect(SocketClient.isServing(path))
}

@Test func oversizedRequestIsRejectedWithoutRunningHandler() throws {
    let path = tempSocketPath("size")
    defer { unlink(path) }
    let called = AtomicBool()
    try SocketServer.serve(path: path, maxRequestBytes: 1024) { _ in
        called.set()
        return Response(ok: true, sections: [])
    }
    let request = Request(workspace: "w", command: "state load", args: [String(repeating: "a", count: 4096)], options: [:])
    let response = SocketClient.send(request, path: path, timeout: 5)
    #expect(!called.get())
    #expect(response?.ok == false)
    #expect(response?.error == "request too large")
}

@Test func slowClientTimesOut() throws {
    let path = tempSocketPath("slow")
    defer { unlink(path) }
    try SocketServer.serve(path: path, readTimeout: .milliseconds(300)) { _ in Response(ok: true, sections: []) }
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
    defer { unlink(path) }
    try SocketServer.serve(path: path) { _ in Response(ok: true, sections: []) }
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
    let dir = "/tmp/aw-core-test-lock-\(UUID().uuidString.prefix(8))"
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let socket = dir + "/autoweb.sock"
    let first = Autoweb.lockOwnership(of: socket)
    #expect(first != nil)
    #expect(Autoweb.lockOwnership(of: socket) == nil)
    var st = stat()
    #expect(stat(socket + ".lock", &st) == 0)
    #expect(st.st_mode & 0o777 == 0o600)
    if let first { close(first) }
    let again = Autoweb.lockOwnership(of: socket)
    #expect(again != nil)
    if let again { close(again) }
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
