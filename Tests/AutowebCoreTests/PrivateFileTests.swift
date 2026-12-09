import Darwin
import Foundation
import Testing
import AutowebCore

@Test func writeCreatesOwnerOnlyFileAndParents() throws {
    let dir = TempDir("pf-write")
    defer { dir.cleanup() }
    let target = dir.file("a/b/out.md").path
    try PrivateFile.write(Data("hello".utf8), toPath: target)
    #expect(try String(contentsOfFile: target, encoding: .utf8) == "hello")
    #expect(mode(target) == 0o600)
    try PrivateFile.write(Data("again".utf8), toPath: target)
    #expect(try String(contentsOfFile: target, encoding: .utf8) == "again")
    // No temporary file is left next to it.
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.file("a/b").path) == ["out.md"])
}

@Test func writeTightensAnExistingLooseFile() throws {
    let dir = TempDir("pf-loose")
    defer { dir.cleanup() }
    let target = dir.file("out.txt").path
    FileManager.default.createFile(atPath: target, contents: Data("x".utf8), attributes: [.posixPermissions: 0o644])
    try PrivateFile.write(Data("y".utf8), toPath: target)
    #expect(mode(target) == 0o600)
}

@Test func writeRefusesDirectoriesAndSymlinks() throws {
    let dir = TempDir("pf-refuse")
    defer { dir.cleanup() }
    #expect(throws: Failure.self) { try PrivateFile.write(Data(), toPath: dir.path) }
    #expect(throws: Failure.self) { try PrivateFile.write(Data(), toPath: dir.path + "/sub/") }
    #expect(throws: Failure.self) { try PrivateFile.write(Data(), toPath: "") }
    try Data("secret".utf8).write(to: dir.file("real"))
    #expect(symlink(dir.file("real").path, dir.file("link").path) == 0)
    #expect(throws: Failure.self) { try PrivateFile.write(Data("x".utf8), toPath: dir.file("link").path) }
    #expect(try String(contentsOf: dir.file("real"), encoding: .utf8) == "secret")
}

@Test func createDirectoryIsOwnerOnly() throws {
    let dir = TempDir("pf-dir")
    defer { dir.cleanup() }
    let target = dir.file("x/y")
    try PrivateFile.createDirectory(target)
    #expect(mode(target.path) == 0o700)
    #expect(mode(dir.file("x").path) == 0o700)
    try PrivateFile.createDirectory(target)  // idempotent
    try Data().write(to: dir.file("file"))
    #expect(throws: Failure.self) { try PrivateFile.createDirectory(dir.file("file")) }

    // Existing directory preserves its mode (never chmods existing folders) and refuses a symlink target.
    let existing = dir.file("existing-755")
    try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: false)
    chmod(existing.path, 0o755)
    try PrivateFile.createDirectory(existing)
    #expect(mode(existing.path) == 0o755)

    let linkedDir = dir.file("linked-dir")
    #expect(symlink(existing.path, linkedDir.path) == 0)
    #expect(throws: Failure.self) { try PrivateFile.createDirectory(linkedDir) }
    #expect(mode(existing.path) == 0o755)
}

@Test func resolveExpandsRelativePathsAndKeepsDirectoryIntent() {
    let cwd = URL(fileURLWithPath: "/tmp/work")
    #expect(PrivateFile.resolve("out.md", relativeTo: cwd) == "/tmp/work/out.md")
    #expect(PrivateFile.resolve("../x/out.md", relativeTo: cwd) == "/tmp/x/out.md")
    #expect(PrivateFile.resolve("/abs/out.md", relativeTo: cwd) == "/abs/out.md")
    #expect(PrivateFile.resolve("dir/", relativeTo: cwd) == "/tmp/work/dir/")
    #expect(PrivateFile.resolve("~/x", relativeTo: cwd) == NSHomeDirectory() + "/x")
}
