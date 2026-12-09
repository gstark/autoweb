import Darwin
import Foundation
import Testing
import AutowebCore

@Test func missingAndEmptyRootsAreAccepted() {
    let dir = TempDir("root-empty")
    defer { dir.cleanup() }
    #expect(Autoweb.validateRoot(dir.file("new")) == nil)
    #expect(Autoweb.validateRoot(dir.url) == nil)
    FileManager.default.createFile(atPath: dir.file(".DS_Store").path, contents: Data())
    #expect(Autoweb.validateRoot(dir.url) == nil)
}

@Test func foreignNonEmptyRootIsRefused() throws {
    let dir = TempDir("root-foreign")
    defer { dir.cleanup() }
    try Data("x".utf8).write(to: dir.file("README.md"))
    let problem = Autoweb.validateRoot(dir.url)
    #expect(problem?.contains("is not empty and is not an autoweb root") == true)
    #expect(problem?.contains("AUTOWEB_ROOT") == true)
    // The default root is autoweb's whatever it holds.
    #expect(Autoweb.validateRoot(dir.url, isDefault: true) == nil)
}

@Test func fileRootIsRefused() throws {
    let dir = TempDir("root-file")
    defer { dir.cleanup() }
    try Data().write(to: dir.file("f"))
    #expect(Autoweb.validateRoot(dir.file("f"))?.contains("is not a directory") == true)
}

@Test func rootsWithDistinctiveEntriesAreAccepted() throws {
    for entry in ["autoweb.sock", "autoweb.sock.lock", "cef", "profiles", "config.json", "Autoweb.app"] {
        let dir = TempDir("root-known")
        defer { dir.cleanup() }
        try Data().write(to: dir.file(entry))
        try FileManager.default.createDirectory(at: dir.file("logs"), withIntermediateDirectories: true)
        #expect(Autoweb.validateRoot(dir.url) == nil, "entry \(entry)")
    }
    // A generic name alone proves nothing.
    let dir = TempDir("root-generic")
    defer { dir.cleanup() }
    try FileManager.default.createDirectory(at: dir.file("logs"), withIntermediateDirectories: true)
    #expect(Autoweb.validateRoot(dir.url) != nil)
}

@Test func markedRootIsAcceptedWhateverElseItHolds() throws {
    let dir = TempDir("root-marked")
    defer { dir.cleanup() }
    try Data("x".utf8).write(to: dir.file("unrelated.txt"))
    #expect(Autoweb.markRoot(dir.url))
    #expect(mode(dir.file(".autoweb-root").path) == 0o600)
    #expect(Autoweb.validateRoot(dir.url) == nil)
    #expect(Autoweb.markRoot(dir.url))  // idempotent
}

@Test func symlinkedMarkerIsNotTrusted() throws {
    let dir = TempDir("root-symlink")
    defer { dir.cleanup() }
    try Data("x".utf8).write(to: dir.file("target"))
    try Data("x".utf8).write(to: dir.file("unrelated.txt"))
    #expect(symlink(dir.file("target").path, dir.file(".autoweb-root").path) == 0)
    #expect(Autoweb.validateRoot(dir.url) != nil)
    #expect(!Autoweb.markRoot(dir.url))
}
