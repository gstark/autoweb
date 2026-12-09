import Darwin
import Foundation
import Testing
import AutowebCore

private func writeExtension(_ dir: URL, manifest: String, extra: [String: String] = [:]) throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try Data(manifest.utf8).write(to: dir.appendingPathComponent("manifest.json"))
    for (name, text) in extra {
        let file = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }
}

private let mv3 = #"{"name": "Autoweb Selftest Extension", "version": "1.0", "manifest_version": 3}"#

private func failureText(_ body: () throws -> Void) -> String? {
    do {
        try body()
        return nil
    } catch {
        return (error as? Failure)?.description ?? "\(error)"
    }
}

// MARK: Manifest

@Test func manifestReadsAnMV3Extension() throws {
    let dir = TempDir("ext-mv3")
    defer { dir.cleanup() }
    try writeExtension(dir.url, manifest: mv3)
    #expect(try ExtensionManifest.read(at: dir.url) == ExtensionManifest(name: "Autoweb Selftest Extension", version: "1.0", manifestVersion: 3))
}

@Test func manifestRejectsWhatChromeWouldNotLoad() throws {
    let dir = TempDir("ext-bad")
    defer { dir.cleanup() }
    let file = dir.file("manifest.json").path
    #expect(failureText { _ = try ExtensionManifest.read(at: dir.file("missing")) }
        == "\(dir.file("missing").path) is not a directory; ext load takes an unpacked extension's folder")
    #expect(failureText { _ = try ExtensionManifest.read(at: dir.url) } == "\(dir.path) has no manifest.json")
    try writeExtension(dir.url, manifest: "[1]")
    #expect(failureText { _ = try ExtensionManifest.read(at: dir.url) } == "\(file) is not a JSON object")
    try writeExtension(dir.url, manifest: #"{"name": "  ", "manifest_version": 3}"#)
    #expect(failureText { _ = try ExtensionManifest.read(at: dir.url) } == "\(file) has no name")
    try writeExtension(dir.url, manifest: #"{"name": "x"}"#)
    #expect(failureText { _ = try ExtensionManifest.read(at: dir.url) } == "\(file) has no manifest_version")
    try writeExtension(dir.url, manifest: #"{"name": "x", "manifest_version": 2}"#)
    #expect(failureText { _ = try ExtensionManifest.read(at: dir.url) }
        == "\(file) has manifest_version 2; Autoweb's Chrome loads manifest_version 3 only")
}

@Test func slugAndUniqueIDAvoidTakenNames() {
    #expect(ExtensionManifest.slug("Autoweb Selftest Extension") == "autoweb-selftest-extension")
    #expect(ExtensionManifest.slug("  ¡¡ ") == "extension")
    #expect(ExtensionManifest.slug(String(repeating: "ab ", count: 40)).count <= 48)
    #expect(!ExtensionManifest.slug(String(repeating: "ab ", count: 40)).hasSuffix("-"))
    #expect(ExtensionManifest.uniqueID(for: "My Ext", takenIDs: [], pathExists: { _ in false }) == "my-ext")
    #expect(ExtensionManifest.uniqueID(for: "My Ext", takenIDs: ["my-ext"], pathExists: { $0 == "my-ext-2" }) == "my-ext-3")
}

// MARK: Paths

@Test func stagedPathWithACommaIsRefused() {
    // Chrome splits --load-extension on commas; such a path would load two broken halves.
    let message = failureText { try ExtensionManifest.validateStagedPath("/tmp/a,b/extensions/x") }
    #expect(message?.contains("comma") == true)
    #expect(failureText { try ExtensionManifest.validateStagedPath("/tmp/ab/extensions/x") } == nil)
}

@Test func canonicalPathResolvesTmpAndMissingLeaves() {
    #expect(ExtensionManifest.canonicalPath("/tmp") == "/private/tmp")
    #expect(ExtensionManifest.canonicalPath("/tmp/aw-missing-\(UUID().uuidString)").hasPrefix("/private/tmp/aw-missing-"))
    #expect(ExtensionManifest.canonicalPath("/nonexistent-\(UUID().uuidString)/a/../b").hasSuffix("/b"))
}

@Test func managedStagedPathMatchesAcrossTheTmpSymlink() throws {
    let dir = TempDir("ext-managed")
    defer { dir.cleanup() }
    let folder = dir.file("extensions")
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("my-ext"), withIntermediateDirectories: true)
    // TempDir lives under /tmp; the same directory through /private/tmp is still the store's own.
    let privatePath = "/private" + folder.appendingPathComponent("my-ext").path
    #expect(ExtensionManifest.isManagedStagedPath(privatePath, id: "my-ext", in: folder))
    #expect(ExtensionManifest.isManagedStagedPath(folder.appendingPathComponent("my-ext").path, id: "my-ext", in: folder))
    #expect(!ExtensionManifest.isManagedStagedPath(dir.file("elsewhere").path, id: "my-ext", in: folder))
    #expect(!ExtensionManifest.isManagedStagedPath(folder.path, id: "", in: folder))
    #expect(!ExtensionManifest.isManagedStagedPath(dir.path, id: "..", in: folder))
    #expect(!ExtensionManifest.isManagedStagedPath(folder.appendingPathComponent("a/b").path, id: "a/b", in: folder))
}

// MARK: Staging

@Test func stageCopiesWithoutChromeMetadata() throws {
    let dir = TempDir("ext-stage")
    defer { dir.cleanup() }
    let source = dir.file("source")
    try writeExtension(source, manifest: mv3, extra: ["_metadata/computed_hashes.json": "{}", "content.js": "1"])
    let folder = dir.file("extensions")
    let (manifest, temporary) = try ExtensionStager.stage(source: source, into: folder)
    #expect(manifest.name == "Autoweb Selftest Extension")
    #expect(temporary.deletingLastPathComponent().path == folder.path)
    #expect(temporary.lastPathComponent.hasPrefix(".staging-"))
    #expect(FileManager.default.fileExists(atPath: temporary.appendingPathComponent("content.js").path))
    #expect(!FileManager.default.fileExists(atPath: temporary.appendingPathComponent("_metadata").path))
    #expect(mode(folder.path) == 0o700)
    #expect(mode(temporary.path) == 0o700)
    // The person's own folder keeps Chrome's metadata as it was.
    #expect(FileManager.default.fileExists(atPath: source.appendingPathComponent("_metadata").path))
}

@Test func stageLeavesNothingBehindForABadManifest() throws {
    let dir = TempDir("ext-stage-bad")
    defer { dir.cleanup() }
    let source = dir.file("source")
    try writeExtension(source, manifest: #"{"name": "x", "manifest_version": 2}"#)
    let folder = dir.file("extensions")
    #expect(throws: Failure.self) { try ExtensionStager.stage(source: source, into: folder) }
    #expect(((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).isEmpty)
}

@Test func commitReplacesTheStagedCopyAndReturnsTheBackup() throws {
    let dir = TempDir("ext-commit")
    defer { dir.cleanup() }
    let folder = dir.file("extensions")
    let staged = folder.appendingPathComponent("my-ext")
    try writeExtension(staged, manifest: mv3, extra: ["old.js": "old"])
    let source = dir.file("source")
    try writeExtension(source, manifest: mv3, extra: ["new.js": "new"])
    let (_, temporary) = try ExtensionStager.stage(source: source, into: folder)
    var saved = false
    let backup = try ExtensionStager.commitStaged(temporary: temporary, to: staged, in: folder) { saved = true }
    #expect(saved)
    #expect(FileManager.default.fileExists(atPath: staged.appendingPathComponent("new.js").path))
    #expect(!FileManager.default.fileExists(atPath: staged.appendingPathComponent("old.js").path))
    #expect(!FileManager.default.fileExists(atPath: temporary.path))
    let backupURL = try #require(backup)
    #expect(backupURL.lastPathComponent.hasPrefix(".backup-"))
    #expect(FileManager.default.fileExists(atPath: backupURL.appendingPathComponent("old.js").path))
}

@Test func commitWithNoPreviousCopyHasNoBackup() throws {
    let dir = TempDir("ext-commit-new")
    defer { dir.cleanup() }
    let folder = dir.file("extensions")
    let source = dir.file("source")
    try writeExtension(source, manifest: mv3)
    let (_, temporary) = try ExtensionStager.stage(source: source, into: folder)
    let staged = folder.appendingPathComponent("my-ext")
    #expect(try ExtensionStager.commitStaged(temporary: temporary, to: staged, in: folder) {} == nil)
    #expect(FileManager.default.fileExists(atPath: staged.appendingPathComponent("manifest.json").path))
}

@Test func commitRestoresThePreviousCopyWhenTheConfigSaveFails() throws {
    let dir = TempDir("ext-rollback")
    defer { dir.cleanup() }
    let folder = dir.file("extensions")
    let staged = folder.appendingPathComponent("my-ext")
    try writeExtension(staged, manifest: mv3, extra: ["old.js": "old"])
    let source = dir.file("source")
    try writeExtension(source, manifest: mv3, extra: ["new.js": "new"])
    let (_, temporary) = try ExtensionStager.stage(source: source, into: folder)
    #expect(throws: Failure("disk full")) {
        try ExtensionStager.commitStaged(temporary: temporary, to: staged, in: folder) { throw Failure("disk full") }
    }
    #expect(FileManager.default.fileExists(atPath: staged.appendingPathComponent("old.js").path))
    #expect(!FileManager.default.fileExists(atPath: staged.appendingPathComponent("new.js").path))
    // Neither the staging copy nor a backup is left in the folder.
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["my-ext"])
}

@Test func commitWithNoPreviousCopyRemovesTheNewOneWhenTheConfigSaveFails() throws {
    let dir = TempDir("ext-rollback-new")
    defer { dir.cleanup() }
    let folder = dir.file("extensions")
    let source = dir.file("source")
    try writeExtension(source, manifest: mv3)
    let (_, temporary) = try ExtensionStager.stage(source: source, into: folder)
    let staged = folder.appendingPathComponent("my-ext")
    #expect(throws: Failure.self) {
        try ExtensionStager.commitStaged(temporary: temporary, to: staged, in: folder) { throw Failure("disk full") }
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
}

@Test func commitRefusesACommaPathBeforeTouchingAnything() throws {
    let dir = TempDir("ext-comma")
    defer { dir.cleanup() }
    let folder = dir.file("a,b")
    let source = dir.file("source")
    try writeExtension(source, manifest: mv3)
    let (_, temporary) = try ExtensionStager.stage(source: source, into: folder)
    var saved = false
    #expect(throws: Failure.self) {
        try ExtensionStager.commitStaged(temporary: temporary, to: folder.appendingPathComponent("my-ext"), in: folder) { saved = true }
    }
    #expect(!saved)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
}

// MARK: Orphan sweep

@Test func pruneOrphansRemovesEveryTransientDirectory() throws {
    let dir = TempDir("ext-prune")
    defer { dir.cleanup() }
    let names = [".staging-a", ".backup-b", ".removing-c"]
    for name in names {
        try writeExtension(dir.file(name), manifest: mv3, extra: ["nested/deep.js": "x"])
    }
    #expect(ExtensionStager.pruneOrphans(in: dir.url) == 3)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
}

@Test func pruneOrphansKeepsExtensionsFilesAndSymlinks() throws {
    let dir = TempDir("ext-prune-keep")
    defer { dir.cleanup() }
    let target = TempDir("ext-prune-target")
    defer { target.cleanup() }
    try writeExtension(target.url, manifest: mv3)
    for name in ["my-ext", "staging-ext", "backup-ext", ".other-dir"] {
        try writeExtension(dir.file(name), manifest: mv3)
    }
    try Data().write(to: dir.file(".DS_Store"))
    try Data("x".utf8).write(to: dir.file(".staging-file"))
    try FileManager.default.createSymbolicLink(at: dir.file(".staging-link"), withDestinationURL: target.url)
    try writeExtension(dir.file(".backup-orphan"), manifest: mv3)

    #expect(ExtensionStager.pruneOrphans(in: dir.url) == 1)
    let left = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
    #expect(left == ["my-ext", "staging-ext", "backup-ext", ".other-dir", ".DS_Store", ".staging-file", ".staging-link"])
    #expect(FileManager.default.fileExists(atPath: target.file("manifest.json").path))
}

@Test func pruneOrphansLeavesAMissingFolderMissing() {
    let dir = TempDir("ext-prune-missing")
    defer { dir.cleanup() }
    let folder = dir.file("extensions")
    #expect(ExtensionStager.pruneOrphans(in: folder) == 0)
    #expect(!FileManager.default.fileExists(atPath: folder.path))
}

@Test func pruneOrphansOnAnEmptyFolderRemovesNothing() {
    let dir = TempDir("ext-prune-empty")
    defer { dir.cleanup() }
    #expect(ExtensionStager.pruneOrphans(in: dir.url) == 0)
}
