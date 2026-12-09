import Foundation
import Testing
import AutowebCore

@Test func managedOutputCreatesOwnerOnlyFolderAndFormatsName() throws {
    let dir = TempDir("managed-basic")
    defer { dir.cleanup() }
    let fixed = Date(timeIntervalSince1970: 1_700_000_000.123)
    let path = try ManagedOutput.path(in: dir.url, folder: "screenshots", prefix: "screenshot", ext: "png", now: fixed)
    let folder = dir.file("screenshots")
    #expect(mode(folder.path) == 0o700)
    #expect(URL(fileURLWithPath: path).deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL)
    let name = URL(fileURLWithPath: path).lastPathComponent
    #expect(name.hasPrefix("screenshot-"))
    #expect(name.hasSuffix(".png"))
    // Expected format: screenshot-yyyyMMdd-HHmmss-SSS.png (27 chars for prefix + stamp + ext)
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
    #expect(name == "screenshot-\(formatter.string(from: fixed)).png")
}

@Test func managedOutputIncrementsSuffixOnSameTimestamp() throws {
    let dir = TempDir("managed-seq")
    defer { dir.cleanup() }
    let fixed = Date(timeIntervalSince1970: 1_700_000_123.456)
    let p1 = try ManagedOutput.path(in: dir.url, folder: "videos", prefix: "demo", ext: "mp4", now: fixed)
    let p2 = try ManagedOutput.path(in: dir.url, folder: "videos", prefix: "demo", ext: "mp4", now: fixed)
    let p3 = try ManagedOutput.path(in: dir.url, folder: "videos", prefix: "demo", ext: "mp4", now: fixed)

    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
    let stamp = formatter.string(from: fixed)

    #expect(URL(fileURLWithPath: p1).lastPathComponent == "demo-\(stamp).mp4")
    #expect(URL(fileURLWithPath: p2).lastPathComponent == "demo-\(stamp)-2.mp4")
    #expect(URL(fileURLWithPath: p3).lastPathComponent == "demo-\(stamp)-3.mp4")

    // A later timestamp resets back to the unsuffixed base name.
    let later = Date(timeIntervalSince1970: 1_700_000_123.457)
    let p4 = try ManagedOutput.path(in: dir.url, folder: "videos", prefix: "demo", ext: "mp4", now: later)
    #expect(URL(fileURLWithPath: p4).lastPathComponent == "demo-\(formatter.string(from: later)).mp4")
}

@Test func managedOutputSkipsExistingFilesOnDisk() throws {
    let dir = TempDir("managed-existing")
    defer { dir.cleanup() }
    let fixed = Date(timeIntervalSince1970: 1_700_000_555.789)
    let folder = dir.file("pdfs")
    try PrivateFile.createDirectory(folder)

    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
    let stamp = formatter.string(from: fixed)

    try Data("a".utf8).write(to: folder.appendingPathComponent("page-\(stamp).pdf"))
    try Data("b".utf8).write(to: folder.appendingPathComponent("page-\(stamp)-2.pdf"))

    let path = try ManagedOutput.path(in: dir.url, folder: "pdfs", prefix: "page", ext: "pdf", now: fixed)
    #expect(URL(fileURLWithPath: path).lastPathComponent == "page-\(stamp)-3.pdf")
}

@Test func managedOutputDistinctPathsUnderConcurrency() async throws {
    let dir = TempDir("managed-concurrent")
    defer { dir.cleanup() }
    let fixed = Date(timeIntervalSince1970: 1_700_000_999.001)
    let count = 64
    let root = dir.url

    let paths = try await withThrowingTaskGroup(of: String.self) { group in
        for _ in 0..<count {
            group.addTask {
                try ManagedOutput.path(in: root, folder: "screenshots", prefix: "shot", ext: "png", now: fixed)
            }
        }
        var results: [String] = []
        results.reserveCapacity(count)
        for try await p in group { results.append(p) }
        return results
    }

    #expect(paths.count == count)
    #expect(Set(paths).count == count)
}
