import AutowebCore
import Darwin
import Foundation

/// Unpacked Chrome extensions that `ext load` installs. CEF 158 has no API to load an extension at run time: Chrome
/// reads `--load-extension` once, at startup, and loads each listed directory into every persistent profile (the
/// global context included, ephemeral profiles never). So `ext load` and `ext remove` change what the next launch
/// loads, and the reply says so.
///
/// Chrome writes `_metadata/` (indexed rulesets, verified contents) into an unpacked extension's directory, so the
/// extension loads from a copy in `<root>/extensions/<id>/` and the person's own directory stays as it was.
final class ExtensionStore {
    typealias Record = ConfigStore.ExtensionRecord

    static let restartNote = "loaded for future launches (CEF loads unpacked extensions at startup; restart Autoweb to activate)"

    private let config: ConfigStore
    let folder: URL
    /// The ids this process passed to Chrome at startup.
    private(set) var activeIDs: Set<String> = []

    init(config: ConfigStore, folder: URL) {
        self.config = config
        self.folder = folder
    }

    var records: [Record] { config.config.extensions }

    /// The staged directories to pass to `--load-extension`, and the ids they belong to. A record whose copy is gone
    /// is left out: Chrome would log an error and load nothing for it.
    func startupPaths() -> [String] {
        let present = records.filter { FileManager.default.fileExists(atPath: "\($0.stagedPath)/manifest.json") }
        activeIDs = Set(present.map(\.id))
        return present.map(\.stagedPath)
    }

    /// Copies the extension at `source` into the root and records it. Loading the same source again replaces its copy.
    func load(_ source: String, profile: String?) throws -> Record {
        let sourceURL = URL(fileURLWithPath: source).standardizedFileURL.resolvingSymlinksInPath()
        let manifest = try Self.readManifest(at: sourceURL)
        let existing = records.first { $0.sourcePath == sourceURL.path }
        let id = existing?.id ?? uniqueID(for: manifest.name)
        let staged = folder.appending(path: id)

        try PrivateFile.createDirectory(folder)
        let temporary = folder.appending(path: ".staging-\(UUID().uuidString)")
        do {
            try FileManager.default.copyItem(at: sourceURL, to: temporary)
            // A copy of a directory Chrome already used carries Chrome's state for another install.
            try? FileManager.default.removeItem(at: temporary.appending(path: "_metadata"))
            chmod(temporary.path, 0o700)
            try? FileManager.default.removeItem(at: staged)
            try FileManager.default.moveItem(at: temporary, to: staged)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw Failure("could not copy \(sourceURL.path) to \(staged.path): \(error.localizedDescription)")
        }

        let record = Record(
            id: id, name: manifest.name, version: manifest.version, manifestVersion: manifest.manifestVersion,
            sourcePath: sourceURL.path, stagedPath: staged.path, profiles: profile.map { [$0] } ?? ["*"])
        var updated = records.filter { $0.id != id }
        updated.append(record)
        try config.setExtensions(updated)
        return record
    }

    /// Forgets the extension and deletes its copy. A running session keeps it until Autoweb restarts.
    func remove(_ id: String) throws -> Record {
        guard let record = records.first(where: { $0.id == id }) else {
            let known = records.map(\.id)
            throw Failure("no extension \(id) is installed" + (known.isEmpty ? "" : "; installed: \(known.joined(separator: ", "))"))
        }
        try config.setExtensions(records.filter { $0.id != id })
        // Only a directory this store made: the id came from the config, and the path must sit right under the folder.
        let staged = folder.appending(path: record.id)
        if URL(fileURLWithPath: record.stagedPath).standardizedFileURL.path == staged.standardizedFileURL.path {
            try? FileManager.default.removeItem(at: staged)
        }
        return record
    }

    func isActive(_ id: String) -> Bool { activeIDs.contains(id) }

    // MARK: Manifest

    struct Manifest {
        let name: String
        let version: String
        let manifestVersion: Int
    }

    static func readManifest(at directory: URL) throws -> Manifest {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw Failure("\(directory.path) is not a directory; ext load takes an unpacked extension's folder")
        }
        let file = directory.appending(path: "manifest.json")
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
        return Manifest(name: name, version: object["version"] as? String ?? "", manifestVersion: manifestVersion)
    }

    /// "Autoweb Selftest Extension" -> autoweb-selftest-extension, then -2, -3 while taken.
    private func uniqueID(for name: String) -> String {
        let slug = Self.slug(name)
        let taken = Set(records.map(\.id))
        var id = slug
        var n = 2
        while taken.contains(id) || FileManager.default.fileExists(atPath: folder.appending(path: id).path) {
            id = "\(slug)-\(n)"
            n += 1
        }
        return id
    }

    static func slug(_ name: String) -> String {
        let words = name.lowercased().split { character in
            !(character.isASCII && (character.isLetter || character.isNumber))
        }
        var slug = String(words.joined(separator: "-").prefix(48))
        while slug.hasSuffix("-") { slug.removeLast() }
        return slug.isEmpty ? "extension" : slug
    }
}
