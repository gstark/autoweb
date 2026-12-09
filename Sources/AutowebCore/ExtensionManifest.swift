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

/// Copies an unpacked extension into the store and swaps it into place. Chrome writes `_metadata/` into an unpacked
/// extension's directory, so Chrome loads a copy and the person's own directory stays as it was.
public enum ExtensionStager {
    public static let stagingPrefix = ".staging-"
    public static let backupPrefix = ".backup-"
    public static let removingPrefix = ".removing-"
    /// The hidden siblings a load or remove makes in the store folder. A crash can leave any of them behind.
    public static let transientPrefixes = [stagingPrefix, backupPrefix, removingPrefix]

    /// Checks the manifest and copies `source` into a hidden `.staging-<uuid>` directory in `folder`, without the
    /// `_metadata` of an earlier install. Nothing is left behind when it throws.
    public static func stage(source: URL, into folder: URL) throws -> (manifest: ExtensionManifest, temporary: URL) {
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
