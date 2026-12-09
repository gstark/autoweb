import AutowebCore
import Foundation

/// `<root>/config.json`: the settings autoweb owns. A named profile's proxy lives here and not only in CEF's own
/// preferences, because CEF keeps a persistent profile's proxy on disk: this file decides, and every profile open
/// applies it again.
///
/// The same file holds the `config` hierarchy (`global`, `profiles.<name>`, `workspaces.<name>`) that `ConfigFile`
/// reads. Every write here starts from the file on disk and changes only its own keys, so a profile's proxy or the
/// extension list never wipes a value that `autoweb config set` or the Settings tab wrote.
final class ConfigStore {
    struct ProfileConfig: Codable, Equatable {
        /// Holds the password too, which is why the file is 0600.
        var proxy: ProxySpec?

        init(proxy: ProxySpec? = nil) { self.proxy = proxy }

        /// `"direct"` (from `config set proxy direct`) or a value from a newer build reads as no proxy.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            proxy = try? container.decodeIfPresent(ProxySpec.self, forKey: .proxy)
        }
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

        /// A file from before a key existed still loads; a missing key is its empty default. A profile section that is
        /// not an object is skipped, so one bad entry never hides the others.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let raw: [String: Lenient<ProfileConfig>]? = try? container.decodeIfPresent([String: Lenient<ProfileConfig>].self, forKey: .profiles)
            profiles = (raw ?? [:]).compactMapValues(\.value)
            let records: [ExtensionRecord]? = try? container.decodeIfPresent([ExtensionRecord].self, forKey: .extensions)
            extensions = records ?? []
        }
    }

    private let file: URL
    private(set) var config: Config

    init(file: URL) {
        self.file = file
        // A missing file is a fresh root. A damaged one must not take the app down.
        config = Self.decode(FileManager.default.contents(atPath: file.path))
    }

    var profileNames: [String] { Array(config.profiles.keys) }

    func proxy(for profile: String) -> ProxySpec? {
        config.profiles[profile]?.proxy
    }

    func setProxy(_ proxy: ProxySpec?, for profile: String) throws {
        try update { try ConfigFile.setting(.proxy, to: proxy.map { .proxy($0) }, scope: .profile(profile), in: $0) }
    }

    func removeProfile(_ profile: String) throws {
        try update { data in
            guard let data else { return try ConfigFile.encode([:]) }
            return try ConfigFile.removing(profile: profile, in: data)
        }
    }

    func setExtensions(_ extensions: [ExtensionRecord]) throws {
        try update { data in
            var object = try Self.object(data)
            let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(extensions))
            object["extensions"] = extensions.isEmpty ? nil : encoded
            return try ConfigFile.encode(object)
        }
    }

    /// Sets or removes one `config` value at a scope, keeping every other key in the file.
    func set(_ key: ConfigKey, to value: ConfigValue?, scope: ConfigScope) throws {
        try update { try ConfigFile.setting(key, to: value, scope: scope, in: $0) }
    }

    /// The `config` hierarchy as it is on disk now; an empty one when the file is missing or unreadable.
    func hierarchy() -> ConfigFile {
        FileManager.default.contents(atPath: file.path).flatMap(ConfigFile.read) ?? ConfigFile()
    }

    /// Reads the file, applies `change`, and writes it 0600. Memory changes only after the write, so a failed save
    /// never leaves the two different.
    private func update(_ change: (Data?) throws -> Data) throws {
        let current = FileManager.default.contents(atPath: file.path)
        let updated = try change(current)
        try PrivateFile.write(updated, toPath: file.path)
        config = Self.decode(updated)
    }

    private static func object(_ data: Data?) throws -> [String: Any] {
        guard let data else { return [:] }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw Failure(ConfigFile.unreadableFile)
        }
        return object
    }

    private static func decode(_ data: Data?) -> Config {
        guard let data, let decoded = try? JSONDecoder().decode(Config.self, from: data) else { return Config() }
        return decoded
    }
}

/// Decodes a value, or nil when it does not decode, instead of failing the whole container.
private struct Lenient<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}
