import AutowebCore
import Foundation

/// `<root>/config.json`: the settings autoweb owns. A named profile's proxy lives here and not only in CEF's own
/// preferences, because CEF keeps a persistent profile's proxy on disk: this file decides, and every profile open
/// applies it again.
final class ConfigStore {
    struct ProfileConfig: Codable, Equatable {
        /// Holds the password too, which is why the file is 0600.
        var proxy: ProxySpec?
    }

    /// An unpacked extension that `ext load` installed. CEF loads unpacked extensions only at startup, through
    /// `--load-extension`, and loads each one into every persistent profile: `profiles` records what the person asked
    /// for (`["*"]` for every profile), not a limit CEF applies.
    struct ExtensionRecord: Codable, Equatable {
        var id: String
        var name: String
        var version: String
        var manifestVersion: Int
        var sourcePath: String
        var stagedPath: String
        var profiles: [String]
    }

    struct Config: Codable, Equatable {
        var profiles: [String: ProfileConfig] = [:]
        var extensions: [ExtensionRecord] = []

        init() {}

        /// A file from before a key existed still loads; a missing key is its empty default.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            profiles = try container.decodeIfPresent([String: ProfileConfig].self, forKey: .profiles) ?? [:]
            extensions = try container.decodeIfPresent([ExtensionRecord].self, forKey: .extensions) ?? []
        }
    }

    private let file: URL
    private(set) var config: Config

    init(file: URL) {
        self.file = file
        // A missing file is a fresh root. A damaged one must not take the app down; the next save replaces it.
        if let data = FileManager.default.contents(atPath: file.path),
           let decoded = try? JSONDecoder().decode(Config.self, from: data) {
            config = decoded
        } else {
            config = Config()
        }
    }

    var profileNames: [String] { Array(config.profiles.keys) }

    func proxy(for profile: String) -> ProxySpec? {
        config.profiles[profile]?.proxy
    }

    func setProxy(_ proxy: ProxySpec?, for profile: String) throws {
        var updated = config
        if let proxy {
            updated.profiles[profile, default: ProfileConfig()].proxy = proxy
        } else {
            updated.profiles[profile]?.proxy = nil
        }
        try save(updated)
    }

    func removeProfile(_ profile: String) throws {
        var updated = config
        updated.profiles[profile] = nil
        try save(updated)
    }

    func setExtensions(_ extensions: [ExtensionRecord]) throws {
        var updated = config
        updated.extensions = extensions
        try save(updated)
    }

    /// Changes memory only after the file is written, so a failed save never leaves the two different.
    private func save(_ updated: Config) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try PrivateFile.write(try encoder.encode(updated), toPath: file.path)
        config = updated
    }
}
