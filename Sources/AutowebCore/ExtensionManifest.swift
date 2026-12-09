import Compression
import Darwin
import Foundation

/// The parts of an unpacked extension's `manifest.json` that `ext load` records, and the path rules for the copies it
/// keeps in `<root>/extensions/`. Pure file work, so the app runs it off the main actor and the tests run it without CEF.
public struct ExtensionManifest: Sendable, Equatable {
    public let name: String
    public let version: String
    public let manifestVersion: Int

    public init(name: String, version: String, manifestVersion: Int) {
        self.name = name
        self.version = version
        self.manifestVersion = manifestVersion
    }

    public static func read(at directory: URL) throws -> ExtensionManifest {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw Failure("\(directory.path) is not a directory; ext load takes an unpacked extension's folder")
        }
        let file = directory.appendingPathComponent("manifest.json")
        guard let data = FileManager.default.contents(atPath: file.path) else {
            throw Failure("\(directory.path) has no manifest.json")
        }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw Failure("\(file.path) is not a JSON object")
        }
        guard let name = object["name"] as? String, !name.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw Failure("\(file.path) has no name")
        }
        guard let manifestVersion = object["manifest_version"] as? Int else {
            throw Failure("\(file.path) has no manifest_version")
        }
        // Chrome 158 no longer loads manifest version 2.
        guard manifestVersion == 3 else {
            throw Failure("\(file.path) has manifest_version \(manifestVersion); Autoweb's Chrome loads manifest_version 3 only")
        }
        return ExtensionManifest(name: name, version: object["version"] as? String ?? "", manifestVersion: manifestVersion)
    }

    // MARK: IDs

    /// "Autoweb Selftest Extension" -> autoweb-selftest-extension.
    public static func slug(_ name: String) -> String {
        let words = name.lowercased().split { character in
            !(character.isASCII && (character.isLetter || character.isNumber))
        }
        var slug = String(words.joined(separator: "-").prefix(48))
        while slug.hasSuffix("-") { slug.removeLast() }
        return slug.isEmpty ? "extension" : slug
    }

    /// The slug, then -2, -3 while a record has it or a directory of that name is already in the folder.
    public static func uniqueID(for name: String, takenIDs: Set<String>, pathExists: (String) -> Bool) -> String {
        let slug = slug(name)
        var id = slug
        var n = 2
        while takenIDs.contains(id) || pathExists(id) {
            id = "\(slug)-\(n)"
            n += 1
        }
        return id
    }

    // MARK: Paths

    /// `path` with every symlink resolved, the way the kernel sees it. realpath, because
    /// URL.resolvingSymlinksInPath() turns /private/tmp back into /tmp. A path that does not exist yet keeps its last
    /// component under its resolved parent.
    public static func canonicalPath(_ path: String) -> String {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL
        if let resolved = realpathString(standardized.path) { return resolved }
        if let parent = realpathString(standardized.deletingLastPathComponent().path) {
            return URL(fileURLWithPath: parent).appendingPathComponent(standardized.lastPathComponent).path
        }
        return standardized.path
    }

    /// Chrome splits `--load-extension` on commas, so a staged path with one would load as two broken halves.
    public static func validateStagedPath(_ path: String) throws {
        guard !path.contains(",") else {
            throw Failure("\(path) contains a comma; Chrome's --load-extension flag splits its list on commas, so it cannot load "
                + "an extension from there. Use an Autoweb root whose path has no comma")
        }
    }

    /// Whether `stagedPath` is the store's own copy for `id`: right under `folder`, through any symlinks. Only such a
    /// path may be deleted, since the id and path come from a config file someone could edit.
    public static func isManagedStagedPath(_ stagedPath: String, id: String, in folder: URL) -> Bool {
        guard !id.isEmpty, !id.contains("/"), !id.contains("..") else { return false }
        return canonicalPath(stagedPath) == canonicalPath(folder.appendingPathComponent(id).path)
    }

    private static func realpathString(_ path: String) -> String? {
        guard let pointer = realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }
}

/// Copies an unpacked extension or extracts a `.zip`/`.crx` archive into the store and swaps it into place. Chrome
/// writes `_metadata/` into an unpacked extension's directory, so Chrome loads a staged copy and the source stays as it
/// was.
public enum ExtensionStager {
    public static let stagingPrefix = ".staging-"
    public static let backupPrefix = ".backup-"
    public static let removingPrefix = ".removing-"
    /// The hidden siblings a load or remove makes in the store folder. A crash can leave any of them behind.
    public static let transientPrefixes = [stagingPrefix, backupPrefix, removingPrefix]
    /// Maximum compressed `.zip`/`.crx` file size accepted by `stage` (100 MB).
    public static let maxArchiveBytes: Int = 100 * 1024 * 1024
    /// Maximum total uncompressed size accepted when extracting an archive (250 MB).
    public static let maxExtractedBytes: UInt64 = 250 * 1024 * 1024

    /// Checks the manifest and stages `source` (an unpacked directory, `.zip`, or `.crx` archive) into a hidden
    /// `.staging-<uuid>` directory in `folder`, without the `_metadata` of an earlier install. Nothing is left behind
    /// when it throws.
    public static func stage(
        source: URL,
        into folder: URL,
        maxArchiveBytes: Int = maxArchiveBytes,
        maxExtractedBytes: UInt64 = maxExtractedBytes
    ) throws -> (manifest: ExtensionManifest, temporary: URL) {
        var st = stat()
        guard stat(source.path, &st) == 0 else {
            throw Failure("\(source.path) does not exist")
        }
        switch st.st_mode & S_IFMT {
        case S_IFDIR:
            return try stageDirectory(source: source, into: folder)
        case S_IFREG:
            let ext = source.pathExtension.lowercased()
            guard ext == "zip" || ext == "crx" else {
                throw Failure("\(source.path) is not a directory or a .zip/.crx archive; ext load takes an unpacked folder, .zip, or .crx")
            }
            return try stageArchive(
                source: source,
                isCRX: ext == "crx",
                into: folder,
                maxArchiveBytes: maxArchiveBytes,
                maxExtractedBytes: maxExtractedBytes
            )
        default:
            throw Failure("\(source.path) is not a directory or a .zip/.crx archive; ext load takes an unpacked folder, .zip, or .crx")
        }
    }

    private static func stageDirectory(source: URL, into folder: URL) throws -> (manifest: ExtensionManifest, temporary: URL) {
        let manifest = try ExtensionManifest.read(at: source)
        try PrivateFile.createDirectory(folder)
        let temporary = folder.appendingPathComponent("\(stagingPrefix)\(UUID().uuidString)")
        do {
            try FileManager.default.copyItem(at: source, to: temporary)
            // A copy of a directory Chrome already used carries Chrome's state for another install.
            try? FileManager.default.removeItem(at: temporary.appendingPathComponent("_metadata"))
            // copyItem keeps the source's mode; the root keeps everything 0700.
            guard chmod(temporary.path, 0o700) == 0 else { throw Failure(String(cString: strerror(errno))) }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw Failure("could not copy \(source.path) to \(folder.path): \((error as? Failure)?.description ?? error.localizedDescription)")
        }
        return (manifest, temporary)
    }

    private static func stageArchive(
        source: URL,
        isCRX: Bool,
        into folder: URL,
        maxArchiveBytes: Int,
        maxExtractedBytes: UInt64
    ) throws -> (manifest: ExtensionManifest, temporary: URL) {
        let rawData = try PrivateFile.read(source.path, maxBytes: maxArchiveBytes, followLinks: true)
        let zipData = isCRX ? try ExtensionArchive.stripCRXHeader(rawData) : rawData
        try ExtensionArchive.validateZip(zipData, maxExtractedBytes: maxExtractedBytes)

        try PrivateFile.createDirectory(folder)
        let workDir = folder.appendingPathComponent("\(stagingPrefix)\(UUID().uuidString)")
        let temporary = folder.appendingPathComponent("\(stagingPrefix)\(UUID().uuidString)")
        var promoted = false
        defer {
            try? FileManager.default.removeItem(at: workDir)
            if !promoted { try? FileManager.default.removeItem(at: temporary) }
        }

        try PrivateFile.createDirectory(workDir)
        let archiveFile = workDir.appendingPathComponent("archive.zip")
        let extractDir = workDir.appendingPathComponent("extracted")
        try PrivateFile.write(zipData, toPath: archiveFile.path)
        try PrivateFile.createDirectory(extractDir)

        try ExtensionArchive.extractZip(at: archiveFile, into: extractDir)
        try? FileManager.default.removeItem(at: archiveFile)

        try ExtensionArchive.verifyExtractedTree(at: extractDir, maxExtractedBytes: maxExtractedBytes)

        let stagedRoot = try ExtensionArchive.resolveStagedRoot(in: extractDir)
        if stagedRoot.path != extractDir.path {
            // Re-verify relative to the promoted root so a symlink pointing to a sibling in extractDir cannot escape.
            try ExtensionArchive.verifyExtractedTree(at: stagedRoot, maxExtractedBytes: maxExtractedBytes)
        }
        try? FileManager.default.removeItem(at: stagedRoot.appendingPathComponent("_metadata"))
        try? FileManager.default.removeItem(at: stagedRoot.appendingPathComponent("__MACOSX"))

        let manifest: ExtensionManifest
        do {
            manifest = try ExtensionManifest.read(at: stagedRoot)
        } catch let failure as Failure {
            throw Failure(failure.description.replacingOccurrences(of: stagedRoot.path, with: source.path))
        }

        do {
            try FileManager.default.moveItem(at: stagedRoot, to: temporary)
            guard chmod(temporary.path, 0o700) == 0 else { throw Failure(String(cString: strerror(errno))) }
            promoted = true
        } catch {
            throw Failure("could not stage \(source.path) into \(folder.path): \((error as? Failure)?.description ?? error.localizedDescription)")
        }
        return (manifest, temporary)
    }

    /// Moves `temporary` to `staged`, keeping any copy already there as `.backup-<uuid>`, then runs `saveConfig`. When
    /// the move or the save fails, the folder goes back to how it was and the error is rethrown, so the config and the
    /// folder never disagree. On success it returns the backup for the caller to delete, which can be slow for a large
    /// extension.
    public static func commitStaged(temporary: URL, to staged: URL, in folder: URL, saveConfig: () throws -> Void) throws -> URL? {
        do {
            try ExtensionManifest.validateStagedPath(staged.path)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        let fileManager = FileManager.default
        var backup: URL?
        var placed = false
        do {
            if fileManager.fileExists(atPath: staged.path) {
                let url = folder.appendingPathComponent("\(backupPrefix)\(UUID().uuidString)")
                try fileManager.moveItem(at: staged, to: url)
                backup = url
            }
            try fileManager.moveItem(at: temporary, to: staged)
            placed = true
            try saveConfig()
            return backup
        } catch {
            try? fileManager.removeItem(at: temporary)
            if placed { try? fileManager.removeItem(at: staged) }
            if let backup { try? fileManager.moveItem(at: backup, to: staged) }
            throw error
        }
    }

    /// Deletes the transient directories an interrupted load or remove left in `folder` and returns how many went.
    /// Only real directories go: a symlink with a transient name could point at the person's own files. A missing
    /// folder stays missing.
    @discardableResult
    public static func pruneOrphans(in folder: URL) -> Int {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return 0 }
        var removed = 0
        for name in names where transientPrefixes.contains(where: name.hasPrefix) {
            let entry = folder.appendingPathComponent(name)
            var info = stat()
            guard lstat(entry.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { continue }
            if (try? FileManager.default.removeItem(at: entry)) != nil { removed += 1 }
        }
        return removed
    }
}

/// CRX2/CRX3 header stripping and safe ZIP validation/extraction for packed Chrome extensions.
public enum ExtensionArchive {
    private static let maxEntries = 20_000
    private static let maxSymlinkTargetBytes = 4096

    /// Strips a CRX2 or CRX3 header and returns the embedded ZIP payload starting at `PK\x03\x04`.
    public static func stripCRXHeader(_ data: Data) throws -> Data {
        guard data.count >= 12 else {
            throw Failure("truncated CRX header: file is only \(data.count) bytes")
        }
        let base = data.startIndex
        guard data[base] == 0x43, data[base + 1] == 0x72, data[base + 2] == 0x32, data[base + 3] == 0x34 else {
            throw Failure("invalid CRX header: missing Cr24 magic")
        }
        let version = readUInt32LE(data, at: 4)
        let zipOffset: UInt64
        switch version {
        case 2:
            guard data.count >= 16 else {
                throw Failure("truncated CRX2 header: expected at least 16 bytes")
            }
            let pubKeyLen = readUInt32LE(data, at: 8)
            let sigLen = readUInt32LE(data, at: 12)
            zipOffset = 16 + UInt64(pubKeyLen) + UInt64(sigLen)
        case 3:
            let headerSize = readUInt32LE(data, at: 8)
            zipOffset = 12 + UInt64(headerSize)
        default:
            throw Failure("unsupported CRX version \(version); expected CRX2 or CRX3")
        }
        guard zipOffset <= UInt64(data.count) else {
            throw Failure("truncated CRX\(version) archive: header exceeds file size")
        }
        let offset = Int(zipOffset)
        guard data.count - offset >= 4,
              data[base + offset] == 0x50,
              data[base + offset + 1] == 0x4B,
              data[base + offset + 2] == 0x03,
              data[base + offset + 3] == 0x04
        else {
            throw Failure("invalid CRX\(version) archive: embedded ZIP payload not found")
        }
        return Data(data[(base + offset)...])
    }

    /// Parses the ZIP Central Directory and matching Local File Headers to reject zip-slip paths, absolute paths,
    /// encrypted entries, special files, escaping symlinks, symlink directory traversal, and uncompressed size bombs
    /// before anything is written to disk.
    static func validateZip(_ data: Data, maxExtractedBytes: UInt64) throws {
        let eocd = try locateCentralDirectory(in: data)
        guard eocd.entryCount <= UInt64(maxEntries) else {
            throw Failure("archive contains \(eocd.entryCount) entries; the limit is \(maxEntries)")
        }

        let cdStart = Int(eocd.cdOffset)
        let cdEnd = cdStart + Int(eocd.cdSize)
        var cursor = cdStart
        var totalUncompressed: UInt64 = 0
        var allPaths: [[String]] = []
        var symlinkPaths: [[String]] = []

        for _ in 0..<eocd.entryCount {
            guard cursor + 46 <= cdEnd else {
                throw Failure("invalid ZIP archive: truncated central directory entry")
            }
            guard readUInt32LE(data, at: cursor) == 0x0201_4B50 else {
                throw Failure("invalid ZIP archive: bad central directory signature")
            }
            let versionMadeBy = readUInt16LE(data, at: cursor + 4)
            let flags = readUInt16LE(data, at: cursor + 8)
            let method = readUInt16LE(data, at: cursor + 10)
            let compSize32 = readUInt32LE(data, at: cursor + 20)
            let uncompSize32 = readUInt32LE(data, at: cursor + 24)
            let nameLen = Int(readUInt16LE(data, at: cursor + 28))
            let extraLen = Int(readUInt16LE(data, at: cursor + 30))
            let commentLen = Int(readUInt16LE(data, at: cursor + 32))
            let externalAttr = readUInt32LE(data, at: cursor + 38)
            let lfhOffset32 = readUInt32LE(data, at: cursor + 42)

            guard (flags & 0x0001) == 0 else {
                throw Failure("encrypted ZIP archives are not supported")
            }

            let nameStart = cursor + 46
            let extraStart = nameStart + nameLen
            let nextCursor = extraStart + extraLen + commentLen
            guard nextCursor <= cdEnd else {
                throw Failure("invalid ZIP archive: entry metadata exceeds central directory")
            }

            let base = data.startIndex
            let nameBytes = data[(base + nameStart)..<(base + nameStart + nameLen)]
            guard !nameBytes.isEmpty, !nameBytes.contains(0) else {
                throw Failure("invalid ZIP archive: empty or NUL entry path")
            }
            guard let name = String(bytes: nameBytes, encoding: .utf8) else {
                throw Failure("invalid ZIP archive: entry path is not valid UTF-8")
            }
            let normalized = try validateEntryPath(name)
            let lowerComponents = normalized.map { $0.lowercased() }
            if !lowerComponents.isEmpty { allPaths.append(lowerComponents) }

            let extraBytes = data[(base + extraStart)..<(base + extraStart + extraLen)]
            let (uncompressedSize, compressedSize, lfhOffset) = try resolveEntrySizes(
                uncomp32: uncompSize32,
                comp32: compSize32,
                lfhOffset32: lfhOffset32,
                extra: extraBytes
            )

            let (newTotal, overflow) = totalUncompressed.addingReportingOverflow(uncompressedSize)
            guard !overflow, newTotal <= maxExtractedBytes else {
                throw Failure("archive uncompressed size exceeds the \(formatByteLimit(maxExtractedBytes)) limit")
            }
            totalUncompressed = newTotal

            // Verify matching Local File Header to prevent central-directory / local-header parser differentials.
            guard lfhOffset <= UInt64(cdStart), Int(lfhOffset) + 30 <= cdStart else {
                throw Failure("invalid ZIP archive: local file header offset out of bounds")
            }
            let lfhPos = Int(lfhOffset)
            guard readUInt32LE(data, at: lfhPos) == 0x0403_4B50 else {
                throw Failure("invalid ZIP archive: bad local file header signature for '\(name)'")
            }
            let lfhNameLen = Int(readUInt16LE(data, at: lfhPos + 26))
            let lfhExtraLen = Int(readUInt16LE(data, at: lfhPos + 28))
            guard lfhPos + 30 + lfhNameLen + lfhExtraLen <= cdStart else {
                throw Failure("invalid ZIP archive: truncated local file header for '\(name)'")
            }
            let lfhNameBytes = data[(base + lfhPos + 30)..<(base + lfhPos + 30 + lfhNameLen)]
            guard lfhNameBytes.elementsEqual(nameBytes) else {
                throw Failure("invalid ZIP archive: header filename mismatch for '\(name)'")
            }

            let creatorOS = versionMadeBy >> 8
            let unixMode = (externalAttr >> 16) & 0xFFFF
            let fileType = unixMode & UInt32(S_IFMT)
            if creatorOS == 3 || creatorOS == 19 || fileType != 0 {
                switch fileType {
                case 0, UInt32(S_IFREG), UInt32(S_IFDIR):
                    break
                case UInt32(S_IFLNK):
                    guard !lowerComponents.isEmpty else {
                        throw Failure("archive contains invalid root symlink '\(name)'")
                    }
                    symlinkPaths.append(lowerComponents)
                    let payloadStart = UInt64(lfhPos + 30 + lfhNameLen + lfhExtraLen)
                    let (payloadEnd, payloadOverflow) = payloadStart.addingReportingOverflow(compressedSize)
                    guard !payloadOverflow, payloadEnd <= UInt64(cdStart) else {
                        throw Failure("invalid ZIP archive: symlink payload out of bounds for '\(name)'")
                    }
                    let target = try readSymlinkTarget(
                        from: data[(base + Int(payloadStart))..<(base + Int(payloadEnd))],
                        method: method,
                        uncompressedSize: uncompressedSize,
                        entryName: name
                    )
                    try validateSymlinkTargetLexically(target, fromParent: Array(normalized.dropLast()), entryName: name)
                default:
                    throw Failure("archive contains unsupported special file '\(name)'")
                }
            }

            cursor = nextCursor
        }

        // Prevent symlink-directory traversal during extraction (case-insensitive for APFS).
        if !symlinkPaths.isEmpty {
            for link in symlinkPaths {
                for path in allPaths where path.count > link.count && Array(path.prefix(link.count)) == link {
                    throw Failure("archive writes through symlink directory '\(link.joined(separator: "/"))'")
                }
            }
        }
    }

    static func extractZip(at archiveURL: URL, into destination: URL) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        proc.arguments = ["-qq", "-o", archiveURL.path, "-d", destination.path]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        let errPipe = Pipe()
        proc.standardError = errPipe
        do {
            try proc.run()
        } catch {
            throw Failure("could not run /usr/bin/unzip: \(error.localizedDescription)")
        }
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            let detail = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure("could not extract archive" + (detail.isEmpty ? " (unzip exited \(proc.terminationStatus))" : ": \(detail)"))
        }
    }

    /// Defense-in-depth walk of the extracted tree: refuses escaping/looping symlinks, special files, and actual
    /// extracted sizes over `maxExtractedBytes`, and ensures owner permissions allow reading and cleanup.
    static func verifyExtractedTree(at root: URL, maxExtractedBytes: UInt64) throws {
        let canonicalRoot = ExtensionManifest.canonicalPath(root.path)
        var totalBytes: UInt64 = 0
        try walkTree(directory: root, canonicalRoot: canonicalRoot, totalBytes: &totalBytes, maxExtractedBytes: maxExtractedBytes)
    }

    /// Promotes a single top-level directory containing `manifest.json` when no `manifest.json` sits at the root
    /// (ignoring macOS `__MACOSX` and `.DS_Store` archive artifacts).
    static func resolveStagedRoot(in extractDir: URL) throws -> URL {
        var st = stat()
        let rootManifest = extractDir.appendingPathComponent("manifest.json")
        if lstat(rootManifest.path, &st) == 0 {
            return extractDir
        }
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: extractDir.path)) ?? []
        let meaningful = entries.filter { $0 != "__MACOSX" && $0 != ".DS_Store" }
        guard meaningful.count == 1, let single = meaningful.first else {
            return extractDir
        }
        let candidate = extractDir.appendingPathComponent(single)
        var candidateStat = stat()
        guard lstat(candidate.path, &candidateStat) == 0, (candidateStat.st_mode & S_IFMT) == S_IFDIR else {
            return extractDir
        }
        let nestedManifest = candidate.appendingPathComponent("manifest.json")
        guard lstat(nestedManifest.path, &st) == 0 else {
            return extractDir
        }
        return candidate
    }

    // MARK: ZIP helpers

    private struct CentralDirectoryLocation {
        let entryCount: UInt64
        let cdSize: UInt64
        let cdOffset: UInt64
    }

    private static func locateCentralDirectory(in data: Data) throws -> CentralDirectoryLocation {
        guard data.count >= 22 else {
            throw Failure("invalid ZIP archive: file is too small")
        }
        let minOffset = max(0, data.count - 22 - 65_535)
        var eocdOffset: Int?
        var pos = data.count - 22
        while pos >= minOffset {
            if readUInt32LE(data, at: pos) == 0x0605_4B50 {
                let commentLen = Int(readUInt16LE(data, at: pos + 20))
                if pos + 22 + commentLen == data.count {
                    eocdOffset = pos
                    break
                }
            }
            pos -= 1
        }
        guard let eocdPos = eocdOffset else {
            throw Failure("invalid ZIP archive: end-of-central-directory record not found")
        }

        let diskNumber = readUInt16LE(data, at: eocdPos + 4)
        let cdStartDisk = readUInt16LE(data, at: eocdPos + 6)
        let entryCount16 = readUInt16LE(data, at: eocdPos + 10)
        let cdSize32 = readUInt32LE(data, at: eocdPos + 12)
        let cdOffset32 = readUInt32LE(data, at: eocdPos + 16)

        let needsZip64 = diskNumber == 0xFFFF || cdStartDisk == 0xFFFF || entryCount16 == 0xFFFF
            || cdSize32 == 0xFFFF_FFFF || cdOffset32 == 0xFFFF_FFFF

        let entryCount: UInt64
        let cdSize: UInt64
        let cdOffset: UInt64

        if needsZip64 {
            guard eocdPos >= 20, readUInt32LE(data, at: eocdPos - 20) == 0x0706_4B50 else {
                throw Failure("invalid ZIP64 archive: locator not found")
            }
            let z64Disk = readUInt32LE(data, at: eocdPos - 16)
            let z64Offset = readUInt64LE(data, at: eocdPos - 12)
            let z64TotalDisks = readUInt32LE(data, at: eocdPos - 4)
            guard z64Disk == 0, z64TotalDisks <= 1 else {
                throw Failure("multi-disk ZIP archives are not supported")
            }
            guard z64Offset <= UInt64(eocdPos - 20), Int(z64Offset) + 56 <= eocdPos - 20 else {
                throw Failure("invalid ZIP64 archive: EOCD offset out of bounds")
            }
            let z64Pos = Int(z64Offset)
            guard readUInt32LE(data, at: z64Pos) == 0x0606_4B50 else {
                throw Failure("invalid ZIP64 archive: bad EOCD signature")
            }
            let z64DiskNum = readUInt32LE(data, at: z64Pos + 16)
            let z64CDDisk = readUInt32LE(data, at: z64Pos + 20)
            guard z64DiskNum == 0, z64CDDisk == 0 else {
                throw Failure("multi-disk ZIP archives are not supported")
            }
            entryCount = readUInt64LE(data, at: z64Pos + 32)
            cdSize = readUInt64LE(data, at: z64Pos + 40)
            cdOffset = readUInt64LE(data, at: z64Pos + 48)
        } else {
            guard diskNumber == 0, cdStartDisk == 0 else {
                throw Failure("multi-disk ZIP archives are not supported")
            }
            entryCount = UInt64(entryCount16)
            cdSize = UInt64(cdSize32)
            cdOffset = UInt64(cdOffset32)
        }

        let (cdEnd, overflow) = cdOffset.addingReportingOverflow(cdSize)
        guard !overflow, cdEnd <= UInt64(eocdPos) else {
            throw Failure("invalid ZIP archive: central directory bounds exceed file")
        }
        return CentralDirectoryLocation(entryCount: entryCount, cdSize: cdSize, cdOffset: cdOffset)
    }

    private static func resolveEntrySizes(
        uncomp32: UInt32,
        comp32: UInt32,
        lfhOffset32: UInt32,
        extra: Data
    ) throws -> (uncompressed: UInt64, compressed: UInt64, lfhOffset: UInt64) {
        let needUncomp = uncomp32 == 0xFFFF_FFFF
        let needComp = comp32 == 0xFFFF_FFFF
        let needOffset = lfhOffset32 == 0xFFFF_FFFF
        if !needUncomp && !needComp && !needOffset {
            return (UInt64(uncomp32), UInt64(comp32), UInt64(lfhOffset32))
        }
        var cursor = 0
        while cursor + 4 <= extra.count {
            let tag = readUInt16LE(extra, at: cursor)
            let size = Int(readUInt16LE(extra, at: cursor + 2))
            guard cursor + 4 + size <= extra.count else { break }
            if tag == 0x0001 {
                var pos = cursor + 4
                let end = pos + size
                var uncomp = UInt64(uncomp32)
                var comp = UInt64(comp32)
                var offset = UInt64(lfhOffset32)
                if needUncomp {
                    guard pos + 8 <= end else { throw Failure("invalid ZIP64 extra field") }
                    uncomp = readUInt64LE(extra, at: pos)
                    pos += 8
                }
                if needComp {
                    guard pos + 8 <= end else { throw Failure("invalid ZIP64 extra field") }
                    comp = readUInt64LE(extra, at: pos)
                    pos += 8
                }
                if needOffset {
                    guard pos + 8 <= end else { throw Failure("invalid ZIP64 extra field") }
                    offset = readUInt64LE(extra, at: pos)
                }
                return (uncomp, comp, offset)
            }
            cursor += 4 + size
        }
        throw Failure("invalid ZIP64 archive: missing ZIP64 extra field for oversized entry")
    }

    private static func validateEntryPath(_ name: String) throws -> [String] {
        guard !name.isEmpty else {
            throw Failure("invalid ZIP archive: empty entry path")
        }
        guard !name.hasPrefix("/") else {
            throw Failure("archive contains absolute path '\(name)'")
        }
        guard !name.contains("\\") else {
            throw Failure("archive contains invalid backslash path '\(name)'")
        }
        var components: [String] = []
        for rawPart in name.split(separator: "/", omittingEmptySubsequences: false) {
            let part = String(rawPart)
            if part == ".." {
                throw Failure("archive contains path traversal entry '\(name)'")
            }
            if part.isEmpty || part == "." { continue }
            components.append(part)
        }
        return components
    }

    private static func readSymlinkTarget(
        from payload: Data,
        method: UInt16,
        uncompressedSize: UInt64,
        entryName: String
    ) throws -> String {
        guard uncompressedSize <= UInt64(maxSymlinkTargetBytes) else {
            throw Failure("archive symlink '\(entryName)' target exceeds \(maxSymlinkTargetBytes) bytes")
        }
        let targetBytes: Data
        switch method {
        case 0:
            targetBytes = payload
        case 8:
            let cap = max(Int(uncompressedSize), 1)
            var out = [UInt8](repeating: 0, count: cap)
            let decodedCount = payload.withUnsafeBytes { rawBuf -> Int in
                guard let src = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(&out, cap, src, payload.count, nil, COMPRESSION_ZLIB)
            }
            guard decodedCount > 0, decodedCount == Int(uncompressedSize) else {
                throw Failure("archive symlink '\(entryName)' could not be validated")
            }
            targetBytes = Data(out.prefix(decodedCount))
        default:
            throw Failure("archive symlink '\(entryName)' uses unsupported compression method \(method)")
        }
        guard !targetBytes.isEmpty, !targetBytes.contains(0),
              let target = String(bytes: targetBytes, encoding: .utf8)
        else {
            throw Failure("archive symlink '\(entryName)' has an invalid target")
        }
        return target
    }

    private static func validateSymlinkTargetLexically(_ target: String, fromParent parent: [String], entryName: String) throws {
        guard !target.hasPrefix("/") else {
            throw Failure("archive symlink '\(entryName)' points to an absolute path")
        }
        var depth = parent.count
        for part in target.split(separator: "/") {
            if part == "." || part.isEmpty { continue }
            if part == ".." {
                depth -= 1
                if depth < 0 {
                    throw Failure("archive symlink '\(entryName)' points outside the extension root")
                }
            } else {
                depth += 1
            }
        }
    }

    private static func walkTree(
        directory: URL,
        canonicalRoot: String,
        totalBytes: inout UInt64,
        maxExtractedBytes: UInt64
    ) throws {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            throw Failure("could not inspect extracted directory: \(error.localizedDescription)")
        }
        for name in names {
            let item = directory.appendingPathComponent(name)
            var st = stat()
            guard lstat(item.path, &st) == 0 else {
                throw Failure("could not inspect extracted entry \(name): \(String(cString: strerror(errno)))")
            }
            switch st.st_mode & S_IFMT {
            case S_IFDIR:
                if (st.st_mode & 0o700) != 0o700 {
                    _ = chmod(item.path, (st.st_mode & 0o777) | 0o700)
                }
                try walkTree(directory: item, canonicalRoot: canonicalRoot, totalBytes: &totalBytes, maxExtractedBytes: maxExtractedBytes)
            case S_IFREG:
                if (st.st_mode & 0o600) != 0o600 {
                    _ = chmod(item.path, (st.st_mode & 0o777) | 0o600)
                }
                let size = UInt64(max(0, st.st_size))
                let (nextTotal, overflow) = totalBytes.addingReportingOverflow(size)
                guard !overflow, nextTotal <= maxExtractedBytes else {
                    throw Failure("archive uncompressed size exceeds the \(formatByteLimit(maxExtractedBytes)) limit")
                }
                totalBytes = nextTotal
            case S_IFLNK:
                guard let target = readlinkString(item.path) else {
                    throw Failure("could not read symlink target for \(name)")
                }
                try verifySymlinkStaysInRoot(at: item, target: target, canonicalRoot: canonicalRoot)
            default:
                throw Failure("archive contains unsupported special file '\(name)'")
            }
        }
    }

    private static func verifySymlinkStaysInRoot(at linkURL: URL, target: String, canonicalRoot: String) throws {
        guard !target.isEmpty, !target.hasPrefix("/") else {
            throw Failure("archive contains symlink escaping the extension root: \(linkURL.lastPathComponent)")
        }
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        if let resolved = realpathString(linkURL.path) {
            guard resolved == canonicalRoot || resolved.hasPrefix(rootPrefix) else {
                throw Failure("archive contains symlink escaping the extension root: \(linkURL.lastPathComponent)")
            }
        }
        let rootComponents = URL(fileURLWithPath: canonicalRoot).pathComponents
        let parentCanonical = ExtensionManifest.canonicalPath(linkURL.deletingLastPathComponent().path)
        guard parentCanonical == canonicalRoot || parentCanonical.hasPrefix(rootPrefix) else {
            throw Failure("archive contains symlink escaping the extension root: \(linkURL.lastPathComponent)")
        }
        var current = URL(fileURLWithPath: parentCanonical).pathComponents
        var pending = target.split(separator: "/").map(String.init)
        var hops = 0
        while !pending.isEmpty {
            let part = pending.removeFirst()
            if part.isEmpty || part == "." { continue }
            if part == ".." {
                guard current.count > rootComponents.count else {
                    throw Failure("archive contains symlink escaping the extension root: \(linkURL.lastPathComponent)")
                }
                current.removeLast()
                continue
            }
            current.append(part)
            let candidatePath = "/" + current.dropFirst().joined(separator: "/")
            var st = stat()
            if lstat(candidatePath, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
                hops += 1
                guard hops <= 40 else {
                    throw Failure("archive contains a symlink loop: \(linkURL.lastPathComponent)")
                }
                guard let nextTarget = readlinkString(candidatePath), !nextTarget.hasPrefix("/") else {
                    throw Failure("archive contains symlink escaping the extension root: \(linkURL.lastPathComponent)")
                }
                current.removeLast()
                pending.insert(contentsOf: nextTarget.split(separator: "/").map(String.init), at: 0)
            }
        }
    }

    private static func readlinkString(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let count = readlink(path, &buffer, buffer.count - 1)
        guard count > 0 else { return nil }
        buffer[count] = 0
        return String(cString: buffer)
    }

    private static func realpathString(_ path: String) -> String? {
        guard let pointer = realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }

    private static func formatByteLimit(_ bytes: UInt64) -> String {
        bytes >= 1024 * 1024 ? "\(bytes >> 20) MB" : "\(bytes) bytes"
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        let i = data.startIndex + offset
        return UInt16(data[i]) | (UInt16(data[i + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return UInt32(data[i])
            | (UInt32(data[i + 1]) << 8)
            | (UInt32(data[i + 2]) << 16)
            | (UInt32(data[i + 3]) << 24)
    }

    private static func readUInt64LE(_ data: Data, at offset: Int) -> UInt64 {
        UInt64(readUInt32LE(data, at: offset)) | (UInt64(readUInt32LE(data, at: offset + 4)) << 32)
    }
}
