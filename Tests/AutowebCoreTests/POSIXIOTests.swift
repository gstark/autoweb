import Darwin
import Foundation
import Testing
import AutowebCore

@Test func posixIOWriteAllWritesCompleteBufferAndFailsOnClosedFD() throws {
    var fds: [Int32] = [-1, -1]
    #expect(pipe(&fds) == 0)
    defer {
        close(fds[0])
        close(fds[1])
    }
    let payload = Data("hello posix io\n".utf8)
    try POSIXIO.writeAll(fd: fds[1], data: payload)
    var buf = [UInt8](repeating: 0, count: payload.count)
    let n = Darwin.read(fds[0], &buf, buf.count)
    #expect(n == payload.count)
    #expect(Data(buf) == payload)

    // Writing to an invalid fd throws Failure rather than looping or silently dropping.
    #expect(throws: Failure.self) {
        try POSIXIO.writeAll(fd: -1, data: payload)
    }
    #expect(POSIXIO.writeAllReturningErrno(fd: -1, data: payload) == EBADF)
}

@Test func posixIOReadWithDeadlineReportsErrorsInsteadOfPartialOK() throws {
    // Bad file descriptor fails with EBADF, never .ok(Data()) or .timedOut.
    let bad = POSIXIO.readWithDeadline(fd: -1, untilNewline: true, maxBytes: 1024, timeout: .milliseconds(200))
    #expect(bad == .failed(EBADF))

    // Unopened high fd triggers POLLNVAL and reports .failed(EBADF) (never reuses another test's live fd).
    #expect(POSIXIO.readWithDeadline(fd: 99999, untilNewline: true, maxBytes: 1024, timeout: .milliseconds(200)) == .failed(EBADF))

    // Reading from a directory fd hits a read() error (EISDIR), reported as .failed instead of .ok.
    let dirFD = open("/tmp", O_RDONLY)
    #expect(dirFD >= 0)
    defer { close(dirFD) }
    #expect(POSIXIO.readWithDeadline(fd: dirFD, untilNewline: false, maxBytes: 1024) == .failed(EISDIR))

    // An unconnected stream socket returns .failed(ENOTCONN) instead of misreporting .ok(Data()).
    let unconnected = socket(AF_UNIX, SOCK_STREAM, 0)
    #expect(unconnected >= 0)
    defer { close(unconnected) }
    #expect(POSIXIO.readWithDeadline(fd: unconnected, untilNewline: false, maxBytes: 1024) == .failed(ENOTCONN))

    // Without a timeout, bad fd also reports .failed(EBADF).
    let badNoTimeout = POSIXIO.readWithDeadline(fd: -1, untilNewline: false)
    #expect(badNoTimeout == .failed(EBADF))

    // Normal newline-delimited read and cap enforcement on a pipe.
    var fds: [Int32] = [-1, -1]
    #expect(pipe(&fds) == 0)
    defer {
        close(fds[0])
        close(fds[1])
    }
    try POSIXIO.writeAll(fd: fds[1], data: Data("line1\n".utf8))
    let first = POSIXIO.readWithDeadline(fd: fds[0], untilNewline: true, maxBytes: 16, timeout: .seconds(1))
    #expect(first == .ok(Data("line1\n".utf8)))

    try POSIXIO.writeAll(fd: fds[1], data: Data("line2\n".utf8))
    let tooBig = POSIXIO.readWithDeadline(fd: fds[0], untilNewline: true, maxBytes: 3, timeout: .seconds(1))
    #expect(tooBig == .tooLarge)
}

@Test func posixIOReadDataOrMissingDistinguishesMissingFromBrokenSymlinkAndDirectory() throws {
    let dir = TempDir("posix-read")
    defer { dir.cleanup() }

    #expect(try POSIXIO.readDataOrMissing(at: dir.file("absent")) == nil)

    let regular = dir.file("ok.txt")
    try Data("content".utf8).write(to: regular)
    #expect(try POSIXIO.readDataOrMissing(at: regular) == Data("content".utf8))

    let broken = dir.file("dangling")
    #expect(symlink(dir.file("gone").path, broken.path) == 0)
    #expect(throws: Failure.self) { try POSIXIO.readDataOrMissing(at: broken) }

    let subdir = dir.file("subdir")
    try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: false)
    #expect(throws: Failure.self) { try POSIXIO.readDataOrMissing(at: subdir) }
}

@Test func posixIOAppendPrivateLineEnforcesPermissionsAndRefusesSymlinks() throws {
    let dir = TempDir("posix-append")
    defer { dir.cleanup() }
    let logs = dir.file("logs")

    try POSIXIO.appendPrivateLine("first", to: "app.log", in: logs)
    try POSIXIO.appendPrivateLine("second\n", to: "app.log", in: logs)

    let logFile = logs.appendingPathComponent("app.log")
    #expect(mode(logs.path) == 0o700)
    #expect(mode(logFile.path) == 0o600)
    #expect(try String(contentsOf: logFile, encoding: .utf8) == "first\nsecond\n")

    // Refuses a planted symlink.
    let victim = dir.file("victim")
    try Data("keep".utf8).write(to: victim)
    let sym = logs.appendingPathComponent("sym.log")
    #expect(symlink(victim.path, sym.path) == 0)
    #expect(throws: Failure.self) {
        try POSIXIO.appendPrivateLine("bad", to: "sym.log", in: logs)
    }
    #expect(try String(contentsOf: victim, encoding: .utf8) == "keep")
}

@Test func posixIOWithFileLockSerializesConcurrentAccess() throws {
    let dir = TempDir("posix-lock")
    defer { dir.cleanup() }
    let lockURL = dir.file("sub/.test.lock")
    let counterFile = dir.file("sub/counter")
    final class ErrorBox: @unchecked Sendable {
        let lock = NSLock()
        var firstError: Error?
        func record(_ error: Error) { lock.withLock { if firstError == nil { firstError = error } } }
    }
    let errors = ErrorBox()
    DispatchQueue.concurrentPerform(iterations: 20) { _ in
        do {
            try POSIXIO.withFileLock(at: lockURL) {
                let current = (try? String(contentsOf: counterFile, encoding: .utf8)).flatMap(Int.init) ?? 0
                try Data("\(current + 1)".utf8).write(to: counterFile)
            }
        } catch {
            errors.record(error)
        }
    }
    if let err = errors.firstError { throw err }
    #expect(mode(lockURL.path) == 0o600)
    #expect(try String(contentsOf: counterFile, encoding: .utf8) == "20")
}
