import AutowebCore
import Foundation

/// `<root>/config.json`: the settings autoweb owns. A named profile's proxy lives here and not only in CEF's own
/// preferences, because CEF keeps a persistent profile's proxy on disk: this file decides, and every profile open
/// applies it again.
///
/// The same file holds the `config` hierarchy (`global`, `profiles.<name>`, `workspaces.<name>`) that `ConfigFile`
/// reads. Every write here starts from the file on disk and changes only its own keys, so a profile's proxy or the
/// extension list never wipes a value that `autoweb config set` or the Settings tab wrote.
@MainActor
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
    private(set) var configFile: ConfigFile
    /// True when `config.json` existed on disk (or could not be read) and failed to parse; proxy checks fail closed.
    private(set) var loadFailed: Bool
    /// Called after every write, so an open Settings tab shows what the CLI or the person changed.
    var onChange: (() -> Void)?

    init(file: URL) {
        self.file = file
        // A missing file is a fresh root. A damaged one must not take the app down, but proxy checks fail closed.
        do {
            if let data = try POSIXIO.readDataOrMissing(at: file) {
                if let parsed = ConfigFile.read(data) {
                    self.configFile = parsed
                    self.config = Self.decode(data)
                    self.loadFailed = false
                } else {
                    self.configFile = ConfigFile()
                    self.config = Config()
                    self.loadFailed = true
                }
            } else {
                self.configFile = ConfigFile()
                self.config = Config()
                self.loadFailed = false
            }
        } catch {
            self.configFile = ConfigFile()
            self.config = Config()
            self.loadFailed = true
        }
    }

    var profileNames: [String] { Array(config.profiles.keys) }

    /// A named profile's proxy: its own, else the global one. `direct` on the profile overrides a global proxy.
    func proxy(for profile: String) -> ProxySpec? {
        resolvedProxy(forProfile: profile)
    }

    /// Returns the profile's proxy or fails closed when `config.json` (or this profile's / global proxy) is unreadable.
    func checkedProxy(for profile: String) throws -> ProxySpec? {
        if loadFailed || configFile.hasUnreadableProxy(profile: profile) {
            throw Failure("config.json has an unreadable proxy for profile \(profile); fix or remove it before opening this profile")
        }
        return proxy(for: profile)
    }

    /// The proxy for a workspace and profile: workspace > profile > global. nil is direct or none set.
    func resolvedProxy(forProfile profile: String?, workspace: String? = nil) -> ProxySpec? {
        configFile.resolve(key: .proxy, workspace: workspace, profile: profile).typedValue.proxyValue
    }

    /// `resolvedProxy`, or a failure when a proxy in the lookup chain is unreadable, so nothing goes direct by mistake.
    func checkedProxy(forProfile profile: String?, workspace: String? = nil) throws -> ProxySpec? {
        if loadFailed || configFile.hasUnreadableProxy(workspace: workspace, profile: profile) {
            let scope = workspace.map { "workspace \($0)" } ?? profile.map { "profile \($0)" } ?? "the global scope"
            throw Failure("config.json has an unreadable proxy for \(scope); fix or remove it before opening it")
        }
        return resolvedProxy(forProfile: profile, workspace: workspace)
    }

    /// True when some scope in the chain sets `proxy`, `direct` included; false leaves Chrome's default in place.
    func hasProxySetting(forProfile profile: String?, workspace: String? = nil) -> Bool {
        configFile.resolve(key: .proxy, workspace: workspace, profile: profile).source != .default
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

    /// The cached `config` hierarchy in memory; does no disk I/O.
    func hierarchy() -> ConfigFile {
        configFile
    }

    /// Reads the file, applies `change`, and writes it 0600. Memory changes only after the write, so a failed save
    /// never leaves the two different.
    private func update(_ change: (Data?) throws -> Data) throws {
        let current = try POSIXIO.readDataOrMissing(at: file)
        let updated = try change(current)
        try PrivateFile.write(updated, toPath: file.path)
        config = Self.decode(updated)
        if let parsed = ConfigFile.read(updated) {
            configFile = parsed
            loadFailed = false
        } else {
            configFile = ConfigFile()
            loadFailed = true
        }
        onChange?()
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

// MARK: - config commands

extension Browser {
    func configCommand(_ request: Request) async throws -> Response {
        if request.command == "config list" {
            let (workspace, profile) = try configTarget(request)
            let file = config.hierarchy()
            let lines = ConfigResolver.resolveAll(
                workspace: ScopedConfig(name: workspace, values: file.workspaces[workspace] ?? [:]),
                profile: profile.map { ScopedConfig(name: $0, values: file.profiles[$0] ?? [:]) },
                global: file.global
            ).map(ConfigResolver.formatLine)
            return Response(ok: true, sections: [
                Section("Config", lines.joined(separator: "\n"), format: .lines),
                Section("Scope", "- Workspace: \(workspace)\n- Profile: \(profile ?? "none (ephemeral)")", format: .fields, context: true),
            ])
        }
        let key = try ConfigKey.parse(request.args[0])
        switch request.command {
        case "config get":
            let (workspace, profile) = try configTarget(request)
            let resolved = config.hierarchy().resolve(key: key, workspace: workspace, profile: profile)
            let fields = ["- Source: \(resolved.source)", "- Meaning: \(key.meaning(for: resolved.typedValue))"]
            return Response(ok: true, sections: [.result(resolved.value), Section("Config", fields.joined(separator: "\n"), format: .fields, context: true)])
        case "config set":
            var value = try ConfigValue.validate(key: key, rawValue: request.args[1])
            if case .proxy(var spec?) = value, let password = request.options["proxy-password"] {
                spec.password = password
                value = .proxy(spec)
            }
            let scope = try configScope(request)
            try await applyConfig(key, value, scope: scope)
            return Response(ok: true, sections: [.result("\(key)=\(value.displayValue) for \(scope)")])
        default:
            let scope = try configScope(request)
            try await applyConfig(key, nil, scope: scope)
            return Response(ok: true, sections: [.result("removed \(key) from \(scope)")])
        }
    }

    /// `adblock`, `images`, `autoplay` and `back-forward-cache` take effect on the tabs before this returns, so the
    /// next command's page already follows them.
    func applyConfig(_ key: ConfigKey, _ value: ConfigValue?, scope: ConfigScope) async throws {
        try setConfig(key, value, scope: scope)
        await syncTabs(for: key)
    }

    /// The Settings tab's change to a global value. It returns at once; the tabs follow a moment later.
    func setGlobalConfigFromUI(_ key: ConfigKey, rawValue: String?) throws {
        let value = try rawValue.map { try ConfigValue.validate(key: key, rawValue: $0, requireCompleteProxyCredentials: true) }
        try setConfig(key, value, scope: .global)
        Task { await self.syncTabs(for: key) }
    }

    /// The tab settings a DevTools session enforces, brought to what `key` resolves to now.
    private func syncTabs(for key: ConfigKey) async {
        switch key {
        case .adblock: await syncAdBlock()
        case .images, .autoplay, .backForwardCache: await syncPageConfig()
        default: break
        }
    }

    func removeExtensionFromUI(_ id: String) throws {
        _ = try extensions.remove(id)
    }

    /// What the Settings tab lists: the global values from memory, the extensions and the stored passkeys.
    func settingsState() -> SettingsState {
        SettingsState(
            globalValues: config.hierarchy().global,
            extensions: extensions.records.map {
                SettingsExtensionItem(id: $0.id, name: $0.name, version: $0.version, path: $0.sourcePath)
            },
            passkeys: passkeys.list().map(SettingsPasskeyItem.init))
    }

    /// Writes one setting and applies what takes effect at once: the open profiles' proxies, and the tabs' mute.
    func setConfig(_ key: ConfigKey, _ value: ConfigValue?, scope: ConfigScope) throws {
        if key == .proxy, value != nil, case .workspace(let name) = scope,
           let profile = model.workspace(named: name)?.profileName {
            // A named profile's proxy is one CEF setting for every workspace that shares the profile.
            throw Failure("workspace \(name) uses named profile \(profile), which every workspace on it shares; "
                + "set its proxy with: autoweb config set proxy <url> -p \(profile)")
        }
        try config.set(key, to: value, scope: scope)
        switch key {
        case .proxy:
            switch scope {
            case .global:
                for name in profiles.loadedNames() {
                    if let profile = profiles.loaded(name) { try profiles.apply(config.proxy(for: name), to: profile) }
                }
                for workspace in model.workspaces where workspace.profileName == nil {
                    if let profile = workspace.profile { try profiles.applyEphemeral(workspace: workspace.name, to: profile) }
                }
            case .profile(let name):
                if let profile = profiles.loaded(name) { try profiles.apply(config.proxy(for: name), to: profile) }
            case .workspace(let name):
                if let workspace = model.workspace(named: name), workspace.profileName == nil, let profile = workspace.profile {
                    try profiles.applyEphemeral(workspace: name, to: profile)
                }
            case .default:
                break
            }
        case .backgroundAudio:
            for workspace in model.workspaces {
                let muted = !effectiveConfig(for: workspace).backgroundAudio
                for tab in workspace.tabs where !tab.muteSetByPerson { tab.isMuted = muted }
            }
        default:
            break
        }
    }

    /// The workspace and the profile `config get` and `config list` resolve for: -p, else the open workspace's.
    private func configTarget(_ request: Request) throws -> (workspace: String, profile: String?) {
        if let profile = request.profile { try ProfileStore.checkName(profile) }
        return (request.workspace, request.profile ?? model.workspace(named: request.workspace)?.profileName)
    }

    /// Where `config set` and `config unset` write: --global, else -p's profile, else the workspace.
    private func configScope(_ request: Request) throws -> ConfigScope {
        if request.options["global"] != nil { return .global }
        if let profile = request.profile {
            try ProfileStore.checkName(profile)
            return .profile(profile)
        }
        try WorkspaceName.validate(request.workspace)
        return .workspace(request.workspace)
    }
}
