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

// MARK: Archive helpers

private struct SyntheticZipEntry {
    let name: String
    let data: Data
    let unixMode: UInt16
    let lfhNameOverride: String?

    init(_ name: String, text: String, unixMode: UInt16 = 0o100644, lfhNameOverride: String? = nil) {
        self.name = name
        self.data = Data(text.utf8)
        self.unixMode = unixMode
        self.lfhNameOverride = lfhNameOverride
    }

    init(_ name: String, data: Data, unixMode: UInt16 = 0o100644, lfhNameOverride: String? = nil) {
        self.name = name
        self.data = data
        self.unixMode = unixMode
        self.lfhNameOverride = lfhNameOverride
    }

    static func directory(_ name: String) -> SyntheticZipEntry {
        SyntheticZipEntry(name, data: Data(), unixMode: 0o040755)
    }

    static func symlink(_ name: String, target: String) -> SyntheticZipEntry {
        SyntheticZipEntry(name, data: Data(target.utf8), unixMode: 0o120777)
    }
}

private func crc32(_ data: Data) -> UInt32 {
    var crc: UInt32 = 0xFFFF_FFFF
    for byte in data {
        crc ^= UInt32(byte)
        for _ in 0..<8 {
            crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : (crc >> 1)
        }
    }
    return crc ^ 0xFFFF_FFFF
}

private func appendLE(_ value: UInt16, to data: inout Data) {
    data.append(UInt8(value & 0xFF))
    data.append(UInt8((value >> 8) & 0xFF))
}

private func appendLE(_ value: UInt32, to data: inout Data) {
    data.append(UInt8(value & 0xFF))
    data.append(UInt8((value >> 8) & 0xFF))
    data.append(UInt8((value >> 16) & 0xFF))
    data.append(UInt8((value >> 24) & 0xFF))
}

private func makeZip(_ entries: [SyntheticZipEntry]) -> Data {
    var archive = Data()
    var centralDirectory = Data()
    for entry in entries {
        let cdName = Data(entry.name.utf8)
        let lfhName = Data((entry.lfhNameOverride ?? entry.name).utf8)
        let checksum = crc32(entry.data)
        let size = UInt32(entry.data.count)
        let lfhOffset = UInt32(archive.count)

        // Local File Header
        appendLE(UInt32(0x0403_4B50), to: &archive)
        appendLE(UInt16(20), to: &archive) // version needed
        appendLE(UInt16(0), to: &archive)  // flags
        appendLE(UInt16(0), to: &archive)  // method: Stored
        appendLE(UInt16(0), to: &archive)  // mod time
        appendLE(UInt16(0), to: &archive)  // mod date
        appendLE(checksum, to: &archive)
        appendLE(size, to: &archive)
        appendLE(size, to: &archive)
        appendLE(UInt16(lfhName.count), to: &archive)
        appendLE(UInt16(0), to: &archive)  // extra len
        archive.append(lfhName)
        archive.append(entry.data)

        // Central Directory File Header
        appendLE(UInt32(0x0201_4B50), to: &centralDirectory)
        appendLE(UInt16((3 << 8) | 20), to: &centralDirectory) // Unix + v2.0
        appendLE(UInt16(20), to: &centralDirectory)
        appendLE(UInt16(0), to: &centralDirectory)
        appendLE(UInt16(0), to: &centralDirectory)
        appendLE(UInt16(0), to: &centralDirectory)
        appendLE(UInt16(0), to: &centralDirectory)
        appendLE(checksum, to: &centralDirectory)
        appendLE(size, to: &centralDirectory)
        appendLE(size, to: &centralDirectory)
        appendLE(UInt16(cdName.count), to: &centralDirectory)
        appendLE(UInt16(0), to: &centralDirectory)
        appendLE(UInt16(0), to: &centralDirectory)
        appendLE(UInt16(0), to: &centralDirectory)
        appendLE(UInt16(0), to: &centralDirectory)
        appendLE(UInt32(entry.unixMode) << 16, to: &centralDirectory)
        appendLE(lfhOffset, to: &centralDirectory)
        centralDirectory.append(cdName)
    }

    let cdOffset = UInt32(archive.count)
    let cdSize = UInt32(centralDirectory.count)
    archive.append(centralDirectory)

    // End of Central Directory
    appendLE(UInt32(0x0605_4B50), to: &archive)
    appendLE(UInt16(0), to: &archive)
    appendLE(UInt16(0), to: &archive)
    appendLE(UInt16(entries.count), to: &archive)
    appendLE(UInt16(entries.count), to: &archive)
    appendLE(cdSize, to: &archive)
    appendLE(cdOffset, to: &archive)
    appendLE(UInt16(0), to: &archive)
    return archive
}

private func makeCRX2(zip: Data, pubKey: Data = Data(repeating: 0xAA, count: 16), sig: Data = Data(repeating: 0xBB, count: 24)) -> Data {
    var crx = Data("Cr24".utf8)
    appendLE(UInt32(2), to: &crx)
    appendLE(UInt32(pubKey.count), to: &crx)
    appendLE(UInt32(sig.count), to: &crx)
    crx.append(pubKey)
    crx.append(sig)
    crx.append(zip)
    return crx
}

private func makeCRX3(zip: Data, header: Data = Data(repeating: 0xCC, count: 32)) -> Data {
    var crx = Data("Cr24".utf8)
    appendLE(UInt32(3), to: &crx)
    appendLE(UInt32(header.count), to: &crx)
    crx.append(header)
    crx.append(zip)
    return crx
}

// MARK: CRX & ZIP archives

@Test func crx2HeaderStrippingExtractsZipPayload() throws {
    let zip = makeZip([SyntheticZipEntry("manifest.json", text: mv3)])
    let crx = makeCRX2(zip: zip, pubKey: Data(repeating: 0x11, count: 10), sig: Data(repeating: 0x22, count: 20))
    #expect(try ExtensionArchive.stripCRXHeader(crx) == zip)
}

@Test func crx3HeaderStrippingExtractsZipPayload() throws {
    let zip = makeZip([SyntheticZipEntry("manifest.json", text: mv3)])
    let crx = makeCRX3(zip: zip, header: Data(repeating: 0x33, count: 48))
    #expect(try ExtensionArchive.stripCRXHeader(crx) == zip)
}

@Test func crxHeaderStrippingRejectsInvalidAndTruncatedHeaders() {
    let zip = makeZip([SyntheticZipEntry("manifest.json", text: mv3)])
    #expect(failureText { _ = try ExtensionArchive.stripCRXHeader(Data("Cr2".utf8)) } != nil)
    #expect(failureText { _ = try ExtensionArchive.stripCRXHeader(Data("NOT_CRX_DATA_HERE".utf8)) }?.contains("Cr24") == true)

    var v1 = Data("Cr24".utf8)
    appendLE(UInt32(1), to: &v1)
    appendLE(UInt32(0), to: &v1)
    v1.append(zip)
    #expect(failureText { _ = try ExtensionArchive.stripCRXHeader(v1) }?.contains("version") == true)

    var v4 = Data("Cr24".utf8)
    appendLE(UInt32(4), to: &v4)
    appendLE(UInt32(0), to: &v4)
    v4.append(zip)
    #expect(failureText { _ = try ExtensionArchive.stripCRXHeader(v4) }?.contains("version") == true)

    // CRX2 truncated before 16-byte fixed header
    var shortCRX2 = Data("Cr24".utf8)
    appendLE(UInt32(2), to: &shortCRX2)
    appendLE(UInt32(4), to: &shortCRX2)
    #expect(failureText { _ = try ExtensionArchive.stripCRXHeader(shortCRX2) } != nil)

    // CRX2 lengths overflow / exceed file size
    var overflowCRX2 = Data("Cr24".utf8)
    appendLE(UInt32(2), to: &overflowCRX2)
    appendLE(UInt32.max, to: &overflowCRX2)
    appendLE(UInt32.max, to: &overflowCRX2)
    #expect(failureText { _ = try ExtensionArchive.stripCRXHeader(overflowCRX2) } != nil)

    // CRX3 header length exceeds file size
    var truncatedCRX3 = Data("Cr24".utf8)
    appendLE(UInt32(3), to: &truncatedCRX3)
    appendLE(UInt32(500), to: &truncatedCRX3)
    truncatedCRX3.append(Data(repeating: 0, count: 10))
    #expect(failureText { _ = try ExtensionArchive.stripCRXHeader(truncatedCRX3) } != nil)

    // Valid CRX3 header followed by non-ZIP bytes
    let nonZipCRX3 = makeCRX3(zip: Data("not a zip payload".utf8))
    #expect(failureText { _ = try ExtensionArchive.stripCRXHeader(nonZipCRX3) }?.contains("ZIP") == true)
}

@Test func stageExtractsFlatZipAndRemovesChromeMetadata() throws {
    let dir = TempDir("ext-stage-zip")
    defer { dir.cleanup() }
    let zipData = makeZip([
        SyntheticZipEntry("manifest.json", text: mv3),
        SyntheticZipEntry("content.js", text: "console.log(1);"),
        SyntheticZipEntry("_metadata/computed_hashes.json", text: "{}"),
    ])
    let archive = dir.file("my-ext.ZIP")
    try zipData.write(to: archive)
    let folder = dir.file("extensions")

    let (manifest, temporary) = try ExtensionStager.stage(source: archive, into: folder)
    #expect(manifest == ExtensionManifest(name: "Autoweb Selftest Extension", version: "1.0", manifestVersion: 3))
    #expect(temporary.deletingLastPathComponent().path == folder.path)
    #expect(temporary.lastPathComponent.hasPrefix(".staging-"))
    #expect(FileManager.default.fileExists(atPath: temporary.appendingPathComponent("manifest.json").path))
    #expect(FileManager.default.fileExists(atPath: temporary.appendingPathComponent("content.js").path))
    #expect(!FileManager.default.fileExists(atPath: temporary.appendingPathComponent("_metadata").path))
    #expect(mode(folder.path) == 0o700)
    #expect(mode(temporary.path) == 0o700)
    // Only the staged directory exists in folder; no leftover work dir.
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [temporary.lastPathComponent])
}

@Test func stageExtractsDeflateZipCreatedBySystemZip() throws {
    let dir = TempDir("ext-stage-syszip")
    defer { dir.cleanup() }
    let srcDir = dir.file("src")
    try writeExtension(srcDir, manifest: mv3, extra: ["sub/script.js": "export const x = 1;"])
    let zipPath = dir.file("packed.zip")
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    proc.arguments = ["-c", "-k", "--norsrc", srcDir.path, zipPath.path]
    try proc.run()
    proc.waitUntilExit()
    try #require(proc.terminationStatus == 0)

    let folder = dir.file("extensions")
    let (manifest, temporary) = try ExtensionStager.stage(source: zipPath, into: folder)
    #expect(manifest.name == "Autoweb Selftest Extension")
    #expect(FileManager.default.fileExists(atPath: temporary.appendingPathComponent("sub/script.js").path))
}

@Test func stageExtractsCRX2AndCRX3Archives() throws {
    let dir = TempDir("ext-stage-crx")
    defer { dir.cleanup() }
    let zip = makeZip([
        SyntheticZipEntry("manifest.json", text: mv3),
        SyntheticZipEntry("bg.js", text: "1"),
    ])
    let crx2 = dir.file("v2.crx")
    let crx3 = dir.file("v3.CRX")
    try makeCRX2(zip: zip).write(to: crx2)
    try makeCRX3(zip: zip).write(to: crx3)

    let folder = dir.file("extensions")
    let (m2, t2) = try ExtensionStager.stage(source: crx2, into: folder)
    #expect(m2.name == "Autoweb Selftest Extension")
    #expect(FileManager.default.fileExists(atPath: t2.appendingPathComponent("bg.js").path))

    let (m3, t3) = try ExtensionStager.stage(source: crx3, into: folder)
    #expect(m3.name == "Autoweb Selftest Extension")
    #expect(FileManager.default.fileExists(atPath: t3.appendingPathComponent("bg.js").path))
}

@Test func stageUnwrapsSingleTopLevelDirectoryInZip() throws {
    let dir = TempDir("ext-stage-wrapped")
    defer { dir.cleanup() }
    let zip = makeZip([
        .directory("my-extension/"),
        SyntheticZipEntry("my-extension/manifest.json", text: mv3),
        SyntheticZipEntry("my-extension/content.js", text: "hello"),
        SyntheticZipEntry("__MACOSX/my-extension/._manifest.json", text: "appledouble"),
        SyntheticZipEntry(".DS_Store", text: "ds"),
    ])
    let archive = dir.file("wrapped.zip")
    try zip.write(to: archive)
    let folder = dir.file("extensions")

    let (manifest, temporary) = try ExtensionStager.stage(source: archive, into: folder)
    #expect(manifest.name == "Autoweb Selftest Extension")
    #expect(FileManager.default.fileExists(atPath: temporary.appendingPathComponent("manifest.json").path))
    #expect(FileManager.default.fileExists(atPath: temporary.appendingPathComponent("content.js").path))
    #expect(!FileManager.default.fileExists(atPath: temporary.appendingPathComponent("my-extension").path))
    #expect(!FileManager.default.fileExists(atPath: temporary.appendingPathComponent("__MACOSX").path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [temporary.lastPathComponent])
}

@Test func stageRejectsZipSlipAndAbsolutePaths() throws {
    let dir = TempDir("ext-stage-zipslip")
    defer { dir.cleanup() }
    let folder = dir.file("extensions")

    let badArchives: [(String, [SyntheticZipEntry])] = [
        ("parent.zip", [
            SyntheticZipEntry("manifest.json", text: mv3),
            SyntheticZipEntry("../escape.js", text: "evil"),
        ]),
        ("nested-parent.zip", [
            SyntheticZipEntry("manifest.json", text: mv3),
            SyntheticZipEntry("a/b/../../../escape.js", text: "evil"),
        ]),
        ("absolute.zip", [
            SyntheticZipEntry("manifest.json", text: mv3),
            SyntheticZipEntry("/tmp/escape.js", text: "evil"),
        ]),
        ("backslash.zip", [
            SyntheticZipEntry("manifest.json", text: mv3),
            SyntheticZipEntry(#"..\escape.js"#, text: "evil"),
        ]),
        ("lfh-mismatch.zip", [
            SyntheticZipEntry("manifest.json", text: mv3),
            SyntheticZipEntry("safe.js", text: "evil", lfhNameOverride: "../evil.js"),
        ]),
    ]

    for (filename, entries) in badArchives {
        let archive = dir.file(filename)
        try makeZip(entries).write(to: archive)
        #expect(throws: Failure.self) {
            try ExtensionStager.stage(source: archive, into: folder)
        }
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: dir.file("escape.js").path))
    }
}

@Test func stageRejectsEscapingSymlinksAndAllowsInternalSymlink() throws {
    let dir = TempDir("ext-stage-symlink")
    defer { dir.cleanup() }
    let folder = dir.file("extensions")

    let escapingCases: [(String, [SyntheticZipEntry])] = [
        ("abs-link.zip", [
            SyntheticZipEntry("manifest.json", text: mv3),
            .symlink("passwd", target: "/etc/passwd"),
        ]),
        ("rel-escape.zip", [
            SyntheticZipEntry("manifest.json", text: mv3),
            .symlink("sub/escape", target: "../../outside"),
        ]),
        ("wrapped-escape.zip", [
            .directory("ext/"),
            SyntheticZipEntry("ext/manifest.json", text: mv3),
            .symlink("ext/escape", target: "../outside"),
        ]),
        ("symlink-dir-traversal.zip", [
            SyntheticZipEntry("manifest.json", text: mv3),
            .symlink("dirlink", target: "sub"),
            SyntheticZipEntry("dirlink/pwn.js", text: "evil"),
        ]),
        ("chained-symlink-escape.zip", [
            SyntheticZipEntry("manifest.json", text: mv3),
            .symlink("sub/up", target: ".."),
            .symlink("sub/escape", target: "up/../outside"),
        ]),
    ]

    for (filename, entries) in escapingCases {
        let archive = dir.file(filename)
        try makeZip(entries).write(to: archive)
        #expect(throws: Failure.self) {
            try ExtensionStager.stage(source: archive, into: folder)
        }
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).isEmpty)
    }

    // An internal relative symlink that stays within the staged root is allowed.
    let safeArchive = dir.file("safe-link.zip")
    try makeZip([
        SyntheticZipEntry("manifest.json", text: mv3),
        SyntheticZipEntry("content.js", text: "ok"),
        .symlink("alias.js", target: "content.js"),
    ]).write(to: safeArchive)
    let (manifest, temporary) = try ExtensionStager.stage(source: safeArchive, into: folder)
    #expect(manifest.name == "Autoweb Selftest Extension")
    #expect(FileManager.default.fileExists(atPath: temporary.appendingPathComponent("alias.js").path))
}

@Test func stageRejectsArchiveMissingManifestOrMV2() throws {
    let dir = TempDir("ext-stage-bad-archive")
    defer { dir.cleanup() }
    let folder = dir.file("extensions")

    // No manifest.json anywhere
    let noManifest = dir.file("no-manifest.zip")
    try makeZip([SyntheticZipEntry("content.js", text: "1")]).write(to: noManifest)
    let missingMsg = failureText { _ = try ExtensionStager.stage(source: noManifest, into: folder) }
    #expect(missingMsg?.contains("manifest.json") == true)
    #expect(((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).isEmpty)

    // Two top-level directories, neither unwrapped
    let twoRoots = dir.file("two-roots.zip")
    try makeZip([
        SyntheticZipEntry("a/manifest.json", text: mv3),
        SyntheticZipEntry("b/other.js", text: "1"),
    ]).write(to: twoRoots)
    #expect(throws: Failure.self) { try ExtensionStager.stage(source: twoRoots, into: folder) }
    #expect(((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).isEmpty)

    // MV2 manifest inside archive
    let mv2Zip = dir.file("mv2.zip")
    try makeZip([SyntheticZipEntry("manifest.json", text: #"{"name":"old","manifest_version":2}"#)]).write(to: mv2Zip)
    let mv2Msg = failureText { _ = try ExtensionStager.stage(source: mv2Zip, into: folder) }
    #expect(mv2Msg?.contains("manifest_version 3") == true)
    #expect(((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).isEmpty)
}

@Test func stageEnforcesSizeCapsAndRejectsUnsupportedFileTypes() throws {
    let dir = TempDir("ext-stage-limits")
    defer { dir.cleanup() }
    let folder = dir.file("extensions")

    let bigPayload = String(repeating: "a", count: 4096)
    let zip = makeZip([
        SyntheticZipEntry("manifest.json", text: mv3),
        SyntheticZipEntry("big.js", text: bigPayload),
    ])
    let archive = dir.file("big.zip")
    try zip.write(to: archive)

    // Compressed archive limit
    #expect(throws: Failure.self) {
        try ExtensionStager.stage(source: archive, into: folder, maxArchiveBytes: 512)
    }
    #expect(((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).isEmpty)

    // Uncompressed limit
    #expect(throws: Failure.self) {
        try ExtensionStager.stage(source: archive, into: folder, maxExtractedBytes: 1024)
    }
    #expect(((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).isEmpty)

    // Unsupported regular file extension
    let txt = dir.file("notes.txt")
    try Data("hello".utf8).write(to: txt)
    #expect(throws: Failure.self) {
        try ExtensionStager.stage(source: txt, into: folder)
    }
    #expect(((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).isEmpty)
}
