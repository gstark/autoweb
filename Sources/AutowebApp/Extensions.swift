import AutowebCore
import Foundation

/// Chrome extensions that `ext load` installs from unpacked directories, `.zip`, or `.crx` archives. CEF 158 has no
/// API to load an extension at run time: Chrome reads `--load-extension` once, at startup, and loads each listed
/// directory into every persistent profile (the global context included, ephemeral profiles never). So `ext load` and
/// `ext remove` change what the next launch loads, and the reply says so.
///
/// Chrome writes `_metadata/` (indexed rulesets, verified contents) into an unpacked extension's directory, so the
/// extension loads from a staged directory in `<root>/extensions/<id>/` and the source stays as it was. Copying,
/// extracting, and deleting a large extension take long enough to drop frames, so that file work runs off the main
/// actor.
@MainActor
final class ExtensionStore {
    typealias Record = ConfigStore.ExtensionRecord

    static let restartNote = "loaded for future launches (CEF loads unpacked extensions at startup; restart Autoweb to activate)"

    private let config: ConfigStore
    /// With symlinks resolved, so a staged path matches the one CEF reports and the one the config recorded before.
    let folder: URL
    /// The ids this process passed to Chrome at startup.
    private(set) var activeIDs: Set<String> = []
    /// The startup sweep of transient directories. A load waits for it, so the sweep never deletes that load's own
    /// `.staging-` or `.backup-` directory.
    private var pruneTask: Task<Void, Never>?

    init(config: ConfigStore, folder: URL) {
        self.config = config
        self.folder = URL(fileURLWithPath: ExtensionManifest.canonicalPath(folder.path))
    }

    var records: [Record] { config.config.extensions }

    /// Deletes the transient directories a crash during an earlier load or remove left behind. A recursive delete
    /// of a large extension can take long enough to drop frames, so it runs off the main actor.
    func pruneOrphans() {
        guard pruneTask == nil else { return }
        let folder = folder
        pruneTask = Task.detached(priority: .utility) { _ = ExtensionStager.pruneOrphans(in: folder) }
    }

    /// The staged directories to pass to `--load-extension`, and the ids they belong to. A record whose copy is gone
    /// is left out: Chrome would log an error and load nothing for it. So is a path with a comma, which Chrome would
    /// split into two paths that do not exist.
    func startupPaths() -> [String] {
        let present = records.filter {
            !$0.stagedPath.contains(",") && FileManager.default.fileExists(atPath: "\($0.stagedPath)/manifest.json")
        }
        activeIDs = Set(present.map(\.id))
        return present.map(\.stagedPath)
    }

    /// Stages the extension at `source` (an unpacked directory, `.zip`, or `.crx` archive) into the root and records
    /// it. Loading the same source again replaces its staged copy; when the config cannot be saved, the copy before
    /// stays in place.
    func load(_ source: String, profile: String?) async throws -> Record {
        let sourceURL = URL(fileURLWithPath: ExtensionManifest.canonicalPath(source))
        let folder = folder
        await pruneTask?.value
        let (manifest, temporary) = try await Task.detached(priority: .utility) {
            try ExtensionStager.stage(source: sourceURL, into: folder)
        }.value

        // The records are read only now, after the copy, so a load or remove that ran meanwhile is not undone.
        let existing = records.first { ExtensionManifest.canonicalPath($0.sourcePath) == sourceURL.path }
        let id = existing?.id ?? ExtensionManifest.uniqueID(for: manifest.name, takenIDs: Set(records.map(\.id))) {
            FileManager.default.fileExists(atPath: folder.appending(path: $0).path)
        }
        let staged = folder.appending(path: id)
        let record = Record(
            id: id, name: manifest.name, version: manifest.version, manifestVersion: manifest.manifestVersion,
            sourcePath: sourceURL.path, stagedPath: staged.path, profiles: profile.map { [$0] } ?? ["*"])
        var updated = records.filter { $0.id != id }
        updated.append(record)
        let backup = try ExtensionStager.commitStaged(temporary: temporary, to: staged, in: folder) {
            try config.setExtensions(updated)
        }
        if let backup {
            Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: backup) }
        }
        return record
    }

    /// Forgets the extension and deletes its copy. A running session keeps it until Autoweb restarts. The copy leaves
    /// its place before this returns, so a load right after never meets it; the slow delete runs in the background.
    func remove(_ id: String) throws -> Record {
        guard let record = records.first(where: { $0.id == id }) else {
            let known = records.map(\.id)
            throw Failure("no extension \(id) is installed" + (known.isEmpty ? "" : "; installed: \(known.joined(separator: ", "))"))
        }
        try config.setExtensions(records.filter { $0.id != id })
        // Only a directory this store made: the id and path come from a file someone could edit.
        guard ExtensionManifest.isManagedStagedPath(record.stagedPath, id: record.id, in: folder) else { return record }
        let staged = folder.appending(path: record.id)
        let removing = folder.appending(path: "\(ExtensionStager.removingPrefix)\(UUID().uuidString)")
        if (try? FileManager.default.moveItem(at: staged, to: removing)) != nil {
            Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: removing) }
        }
        return record
    }

    func isActive(_ id: String) -> Bool { activeIDs.contains(id) }
}
