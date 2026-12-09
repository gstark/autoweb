import Foundation

/// Configuration keys supported by autoweb across the 4-level hierarchy:
/// `workspace` > `profile` > `global` > `default`.
public enum ConfigKey: String, CaseIterable, Codable, CodingKeyRepresentable, Equatable, Hashable, Sendable, CustomStringConvertible {
    case autoplay = "autoplay"
    case backForwardCache = "back-forward-cache"
    case backgroundAudio = "background-audio"
    case images = "images"
    case unload = "unload"
    case unloadMinutes = "unload-minutes"
    case closeUnusedDays = "close-unused-days"
    case adblock = "adblock"
    case proxy = "proxy"

    public enum ValueKind: Equatable, Sendable {
        case toggle
        case integer(ClosedRange<Int>)
        case proxy
    }

    public var description: String { rawValue }

    /// Parses a canonical key name (for example `"back-forward-cache"`).
    public static func parse(_ name: String) throws -> ConfigKey {
        guard let key = ConfigKey(rawValue: name) else {
            let valid = allCases.map(\.rawValue).joined(separator: ", ")
            throw Failure("unknown config key '\(name)'; valid keys: \(valid)")
        }
        return key
    }

    public var valueKind: ValueKind {
        switch self {
        case .autoplay, .backForwardCache, .backgroundAudio, .images, .unload, .adblock:
            return .toggle
        case .unloadMinutes:
            return .integer(1...1440)
        case .closeUnusedDays:
            return .integer(0...365)
        case .proxy:
            return .proxy
        }
    }

    public var defaultValue: ConfigValue {
        switch self {
        case .autoplay:
            return .bool(false)
        case .backForwardCache:
            return .bool(true)
        case .backgroundAudio:
            return .bool(false)
        case .images:
            return .bool(true)
        case .unload:
            return .bool(true)
        case .unloadMinutes:
            return .int(30)
        case .closeUnusedDays:
            return .int(7)
        case .adblock:
            return .bool(false)
        case .proxy:
            return .proxy(nil)
        }
    }

    public var defaultDisplayValue: String {
        defaultValue.displayValue
    }

    /// Human-readable description of what `value` does for this key.
    public func meaning(for value: ConfigValue) -> String {
        switch self {
        case .autoplay:
            return value.boolValue == true
                ? "pages start video and audio automatically"
                : "pages' video and audio wait for a user gesture"
        case .backForwardCache:
            return value.boolValue == true
                ? "Back and Forward restore cached pages in memory"
                : "Back and Forward reload pages instead of keeping them in bfcache"
        case .backgroundAudio:
            return value.boolValue == true
                ? "tabs may play audio in the background"
                : "agent tabs are muted by default"
        case .images:
            return value.boolValue == true
                ? "pages load images"
                : "pages skip loading images"
        case .unload:
            return value.boolValue == true
                ? "idle tabs unload after unload-minutes to free memory"
                : "idle tabs stay loaded"
        case .unloadMinutes:
            return "minutes of inactivity before an eligible tab unloads (1-1440)"
        case .closeUnusedDays:
            return value.intValue == 0
                ? "unused tabs and workspaces never close automatically"
                : "active running days before unused tabs and workspaces close (0 disables)"
        case .adblock:
            return value.boolValue == true
                ? "ads and trackers are blocked using configured filter lists"
                : "ads and trackers are not blocked"
        case .proxy:
            return value.proxyValue == nil
                ? "direct connection (no proxy)"
                : "traffic routes through the configured proxy"
        }
    }
}

/// The scope at which a configuration value is defined or resolved from.
/// Precedence from highest to lowest: `workspace` > `profile` > `global` > `default`.
public enum ConfigScope: Codable, Equatable, Hashable, Sendable, CustomStringConvertible {
    case `default`
    case global
    case profile(String)
    case workspace(String)

    public var description: String {
        switch self {
        case .default:
            return "default"
        case .global:
            return "global"
        case .profile(let name):
            return "profile:\(name)"
        case .workspace(let name):
            return "workspace:\(name)"
        }
    }

    /// Precedence rank where higher values override lower ones:
    /// `default` (0) < `global` (1) < `profile` (2) < `workspace` (3).
    public var precedence: Int {
        switch self {
        case .default: return 0
        case .global: return 1
        case .profile: return 2
        case .workspace: return 3
        }
    }
}

/// A validated configuration value.
public enum ConfigValue: Codable, Equatable, Sendable, CustomStringConvertible {
    case bool(Bool)
    case int(Int)
    /// `nil` represents `"direct"` (no proxy).
    case proxy(ProxySpec?)

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var intValue: Int? {
        if case .int(let value) = self { return value }
        return nil
    }

    /// The proxy specification when set, or `nil` for `"direct"` or non-proxy values.
    public var proxyValue: ProxySpec? {
        if case .proxy(let spec) = self { return spec }
        return nil
    }

    /// True only when this value explicitly represents `"direct"` (`ConfigValue.proxy(nil)`).
    public var isDirectProxy: Bool {
        if case .proxy(nil) = self { return true }
        return false
    }

    /// Password-safe human-readable value string.
    public var displayValue: String {
        switch self {
        case .bool(let on):
            return on ? "on" : "off"
        case .int(let n):
            return "\(n)"
        case .proxy(let spec):
            return spec?.description ?? "direct"
        }
    }

    public var description: String { displayValue }

    /// Parses and validates a raw string value for `key`.
    /// Error messages never repeat proxy credentials or raw proxy input.
    public static func validate(
        key: ConfigKey,
        rawValue: String,
        requireCompleteProxyCredentials: Bool = false
    ) throws -> ConfigValue {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        switch key.valueKind {
        case .toggle:
            switch trimmed.lowercased() {
            case "on", "true":
                return .bool(true)
            case "off", "false":
                return .bool(false)
            case "":
                throw Failure("\(key.rawValue) requires on or off")
            default:
                throw Failure("\(key.rawValue) must be on or off, not '\(trimmed)'")
            }

        case .integer(let range):
            let extra = key == .closeUnusedDays ? " (0 disables)" : ""
            guard !trimmed.isEmpty else {
                throw Failure("\(key.rawValue) requires an integer between \(range.lowerBound) and \(range.upperBound)\(extra)")
            }
            guard let n = Int(trimmed), range.contains(n) else {
                throw Failure("\(key.rawValue) must be an integer between \(range.lowerBound) and \(range.upperBound)\(extra), not '\(trimmed)'")
            }
            return .int(n)

        case .proxy:
            if trimmed.isEmpty || trimmed.lowercased() == "direct" {
                return .proxy(nil)
            }
            // ProxySpec.parse and ProxySpec.validate never echo raw input or passwords.
            let spec = try ProxySpec.parse(trimmed)
            if requireCompleteProxyCredentials {
                try spec.validate(complete: true)
            }
            return .proxy(spec)
        }
    }

    /// Validates that an already-typed `ConfigValue` matches `key`'s type and bounds.
    /// Error messages never include proxy credentials.
    public static func validate(
        key: ConfigKey,
        value: ConfigValue,
        requireCompleteProxyCredentials: Bool = false
    ) throws -> ConfigValue {
        switch (key.valueKind, value) {
        case (.toggle, .bool):
            return value
        case (.toggle, _):
            throw Failure("\(key.rawValue) must be on or off")

        case (.integer(let range), .int(let n)):
            guard range.contains(n) else {
                let extra = key == .closeUnusedDays ? " (0 disables)" : ""
                throw Failure("\(key.rawValue) must be an integer between \(range.lowerBound) and \(range.upperBound)\(extra), not '\(n)'")
            }
            return value
        case (.integer(let range), _):
            let extra = key == .closeUnusedDays ? " (0 disables)" : ""
            throw Failure("\(key.rawValue) must be an integer between \(range.lowerBound) and \(range.upperBound)\(extra)")

        case (.proxy, .proxy(nil)):
            return value
        case (.proxy, .proxy(let spec?)):
            try spec.validate(complete: requireCompleteProxyCredentials)
            return value
        case (.proxy, _):
            throw Failure("proxy must be a proxy URL or direct")
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let flag = try? container.decode(Bool.self) {
            self = .bool(flag)
            return
        }
        if let number = try? container.decode(Int.self) {
            self = .int(number)
            return
        }
        if let text = try? container.decode(String.self) {
            if text.lowercased() == "direct" {
                self = .proxy(nil)
                return
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "unsupported config string value")
        }
        if let spec = try? container.decode(ProxySpec.self) {
            self = .proxy(spec)
            return
        }
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "unsupported config value")
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .bool(let flag):
            try container.encode(flag)
        case .int(let number):
            try container.encode(number)
        case .proxy(let spec):
            if let spec {
                try container.encode(spec)
            } else {
                try container.encode("direct")
            }
        }
    }
}

/// Named configuration overrides for a profile or workspace scope.
public struct ScopedConfig: Codable, Equatable, Sendable {
    public var name: String
    public var values: [ConfigKey: ConfigValue]

    public init(name: String, values: [ConfigKey: ConfigValue] = [:]) {
        self.name = name
        self.values = values
    }
}

/// The resolved setting for a single `ConfigKey`, carrying its safe display string, typed value, and winning scope.
public struct ResolvedConfig: Codable, Equatable, Sendable, CustomStringConvertible {
    public var key: ConfigKey
    /// Safe display representation (`"on"`, `"off"`, `"30"`, `"direct"`, or redacted proxy URL).
    /// Never contains a proxy password.
    public var value: String
    public var typedValue: ConfigValue
    public var source: ConfigScope

    public init(key: ConfigKey, typedValue: ConfigValue, source: ConfigScope) {
        self.key = key
        self.value = typedValue.displayValue
        self.typedValue = typedValue
        self.source = source
    }

    public var description: String {
        "\(key.rawValue)=\(value) (\(source.description))"
    }
}

/// Fully typed effective configuration snapshot applied to a tab.
public struct EffectiveTabConfig: Codable, Equatable, Sendable {
    public var autoplay: Bool
    public var backForwardCache: Bool
    public var backgroundAudio: Bool
    public var images: Bool
    public var unload: Bool
    public var unloadMinutes: Int
    public var closeUnusedDays: Int
    public var adblock: Bool
    public var proxy: ProxySpec?

    public init(
        autoplay: Bool = false,
        backForwardCache: Bool = true,
        backgroundAudio: Bool = false,
        images: Bool = true,
        unload: Bool = true,
        unloadMinutes: Int = 30,
        closeUnusedDays: Int = 7,
        adblock: Bool = false,
        proxy: ProxySpec? = nil
    ) {
        self.autoplay = autoplay
        self.backForwardCache = backForwardCache
        self.backgroundAudio = backgroundAudio
        self.images = images
        self.unload = unload
        self.unloadMinutes = unloadMinutes
        self.closeUnusedDays = closeUnusedDays
        self.adblock = adblock
        self.proxy = proxy
    }

    public static let defaults = EffectiveTabConfig()
}

/// Resolves configuration across the 4-level hierarchy (`workspace` > `profile` > `global` > `default`).
public enum ConfigResolver {
    /// Resolves a single key following strict precedence: `workspace > profile > global > default`.
    /// Entries with invalid types or out-of-range values are skipped so resolution always produces a valid value.
    public static func resolve(
        key: ConfigKey,
        workspace: ScopedConfig? = nil,
        profile: ScopedConfig? = nil,
        global: [ConfigKey: ConfigValue] = [:]
    ) -> ResolvedConfig {
        if let workspace,
           let raw = workspace.values[key],
           let valid = try? ConfigValue.validate(key: key, value: raw) {
            return ResolvedConfig(key: key, typedValue: valid, source: .workspace(workspace.name))
        }
        if let profile,
           let raw = profile.values[key],
           let valid = try? ConfigValue.validate(key: key, value: raw) {
            return ResolvedConfig(key: key, typedValue: valid, source: .profile(profile.name))
        }
        if let raw = global[key],
           let valid = try? ConfigValue.validate(key: key, value: raw) {
            return ResolvedConfig(key: key, typedValue: valid, source: .global)
        }
        return ResolvedConfig(key: key, typedValue: key.defaultValue, source: .default)
    }

    /// Resolves all keys in canonical `ConfigKey.allCases` order.
    public static func resolveAll(
        workspace: ScopedConfig? = nil,
        profile: ScopedConfig? = nil,
        global: [ConfigKey: ConfigValue] = [:]
    ) -> [ResolvedConfig] {
        ConfigKey.allCases.map { resolve(key: $0, workspace: workspace, profile: profile, global: global) }
    }

    /// Produces a typed `EffectiveTabConfig` snapshot for a tab in the given hierarchy.
    public static func effective(
        workspace: ScopedConfig? = nil,
        profile: ScopedConfig? = nil,
        global: [ConfigKey: ConfigValue] = [:]
    ) -> EffectiveTabConfig {
        EffectiveTabConfig(
            autoplay: resolve(key: .autoplay, workspace: workspace, profile: profile, global: global).typedValue.boolValue ?? false,
            backForwardCache: resolve(key: .backForwardCache, workspace: workspace, profile: profile, global: global).typedValue.boolValue ?? true,
            backgroundAudio: resolve(key: .backgroundAudio, workspace: workspace, profile: profile, global: global).typedValue.boolValue ?? false,
            images: resolve(key: .images, workspace: workspace, profile: profile, global: global).typedValue.boolValue ?? true,
            unload: resolve(key: .unload, workspace: workspace, profile: profile, global: global).typedValue.boolValue ?? true,
            unloadMinutes: resolve(key: .unloadMinutes, workspace: workspace, profile: profile, global: global).typedValue.intValue ?? 30,
            closeUnusedDays: resolve(key: .closeUnusedDays, workspace: workspace, profile: profile, global: global).typedValue.intValue ?? 7,
            adblock: resolve(key: .adblock, workspace: workspace, profile: profile, global: global).typedValue.boolValue ?? false,
            proxy: resolve(key: .proxy, workspace: workspace, profile: profile, global: global).typedValue.proxyValue
        )
    }

    /// Formats one `config list` line (password-safe: uses `resolved.value`).
    public static func formatLine(_ resolved: ResolvedConfig) -> String {
        func pad(_ text: String, _ width: Int) -> String {
            text.padding(toLength: max(width, text.count), withPad: " ", startingAt: 0)
        }
        let keyWidth = ConfigKey.allCases.map(\.rawValue.count).max() ?? 0
        return pad(resolved.key.rawValue, keyWidth + 2)
            + pad(resolved.value, 8) + "  "
            + pad(resolved.source.description, 16) + "  "
            + resolved.key.meaning(for: resolved.typedValue)
    }
}

/// Active-running-clock tracker for `close-unused-days`.
///
/// Counts only elapsed time while the app is running and awake.
/// - Defaults to `ProcessInfo.processInfo.systemUptime`, which pauses while macOS sleeps.
/// - Supports explicit `pause(at:)` / `resume(at:)` transitions and deterministic uptime injection for tests.
/// - Carries `accumulatedSeconds` across launches via `Codable` without counting time while the app was stopped.
public struct ActiveClock: Codable, Equatable, Sendable {
    public static let secondsPerDay: TimeInterval = 86_400

    /// Active running seconds accumulated before the current running segment (or total when paused).
    public private(set) var accumulatedSeconds: TimeInterval
    private var runningSinceUptime: TimeInterval?

    public var isRunning: Bool {
        runningSinceUptime != nil
    }

    public init(
        accumulatedSeconds: TimeInterval = 0,
        running: Bool = true,
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        self.accumulatedSeconds = max(0, accumulatedSeconds)
        self.runningSinceUptime = running ? uptime : nil
    }

    /// Total active running seconds elapsed so far.
    public func elapsed(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TimeInterval {
        guard let since = runningSinceUptime else { return accumulatedSeconds }
        return accumulatedSeconds + max(0, uptime - since)
    }

    /// Pauses the clock (for example when entering sleep or shutting down), folding elapsed time into `accumulatedSeconds`.
    public mutating func pause(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let since = runningSinceUptime else { return }
        accumulatedSeconds += max(0, uptime - since)
        runningSinceUptime = nil
    }

    /// Resumes the clock after a pause or launch, ignoring all time spent paused/stopped.
    public mutating func resume(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard runningSinceUptime == nil else { return }
        runningSinceUptime = uptime
    }

    /// Folds the current running segment into `accumulatedSeconds` while keeping the clock running.
    @discardableResult
    public mutating func checkpoint(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TimeInterval {
        if let since = runningSinceUptime {
            accumulatedSeconds += max(0, uptime - since)
            runningSinceUptime = uptime
        }
        return accumulatedSeconds
    }

    /// Returns a paused snapshot suitable for serializing to disk before exit.
    public func persisted(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> ActiveClock {
        ActiveClock(accumulatedSeconds: elapsed(at: uptime), running: false, uptime: uptime)
    }

    /// Creates a running clock resumed from a saved `accumulatedSeconds` count on a new launch.
    public static func resumed(
        from savedSeconds: TimeInterval,
        at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> ActiveClock {
        ActiveClock(accumulatedSeconds: max(0, savedSeconds), running: true, uptime: uptime)
    }

    /// Active running seconds elapsed since an item's recorded `lastActiveAt` timestamp on this clock.
    public func unusedDuration(
        since lastActiveAt: TimeInterval,
        at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> TimeInterval {
        max(0, elapsed(at: uptime) - lastActiveAt)
    }

    /// Whether an item last used at `lastActiveAt` has exceeded `closeUnusedDays` of active running time.
    /// Returns `false` when `closeUnusedDays <= 0` (disabled).
    public func isExpired(
        lastActiveAt: TimeInterval,
        closeUnusedDays: Int,
        at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        guard closeUnusedDays > 0 else { return false }
        let limit = TimeInterval(closeUnusedDays) * Self.secondsPerDay
        return unusedDuration(since: lastActiveAt, at: uptime) >= limit
    }

    private enum CodingKeys: String, CodingKey {
        case accumulatedSeconds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let saved = try container.decode(TimeInterval.self, forKey: .accumulatedSeconds)
        self.accumulatedSeconds = max(0, saved)
        self.runningSinceUptime = nil
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(accumulatedSeconds, forKey: .accumulatedSeconds)
    }
}

/// Tolerant, forward-compatible `<root>/config.json` document storing global, profile, and workspace overrides.
/// Written with `PrivateFile.write` (0600) because proxy specs may include passwords.
public struct ConfigFile: Codable, Equatable, Sendable {
    public var global: [ConfigKey: ConfigValue]
    public var profiles: [String: [ConfigKey: ConfigValue]]
    public var workspaces: [String: [ConfigKey: ConfigValue]]
    /// Named profiles whose proxy entry could not be decoded or validated; callers should fail closed rather than go direct.
    public var unreadableProxies: Set<String>

    public init(
        global: [ConfigKey: ConfigValue] = [:],
        profiles: [String: [ConfigKey: ConfigValue]] = [:],
        workspaces: [String: [ConfigKey: ConfigValue]] = [:],
        unreadableProxies: Set<String> = []
    ) {
        self.global = global
        self.profiles = profiles
        self.workspaces = workspaces
        self.unreadableProxies = unreadableProxies
    }

    private enum CodingKeys: String, CodingKey {
        case global, profiles, workspaces
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.global = try container.decodeIfPresent([ConfigKey: ConfigValue].self, forKey: .global) ?? [:]
        self.profiles = try container.decodeIfPresent([String: [ConfigKey: ConfigValue]].self, forKey: .profiles) ?? [:]
        self.workspaces = try container.decodeIfPresent([String: [ConfigKey: ConfigValue]].self, forKey: .workspaces) ?? [:]
        self.unreadableProxies = []
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if !global.isEmpty { try container.encode(global, forKey: .global) }
        if !profiles.isEmpty { try container.encode(profiles, forKey: .profiles) }
        if !workspaces.isEmpty { try container.encode(workspaces, forKey: .workspaces) }
    }

    public func resolve(key: ConfigKey, workspace: String? = nil, profile: String? = nil) -> ResolvedConfig {
        let ws = workspace.map { ScopedConfig(name: $0, values: workspaces[$0] ?? [:]) }
        let prof = profile.map { ScopedConfig(name: $0, values: profiles[$0] ?? [:]) }
        return ConfigResolver.resolve(key: key, workspace: ws, profile: prof, global: global)
    }

    public func effective(workspace: String? = nil, profile: String? = nil) -> EffectiveTabConfig {
        let ws = workspace.map { ScopedConfig(name: $0, values: workspaces[$0] ?? [:]) }
        let prof = profile.map { ScopedConfig(name: $0, values: profiles[$0] ?? [:]) }
        return ConfigResolver.effective(workspace: ws, profile: prof, global: global)
    }

    /// Reads `<root>/config.json`. Returns `nil` when the top-level JSON structure is invalid.
    /// Unknown keys are skipped for forward compatibility; invalid proxy entries in profiles are recorded in `unreadableProxies`.
    public static func read(_ data: Data) -> ConfigFile? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["global"] ?? [String: Any]()) is [String: Any],
              (object["profiles"] ?? [String: Any]()) is [String: Any],
              (object["workspaces"] ?? [String: Any]()) is [String: Any] else {
            return nil
        }
        var file = ConfigFile()
        file.global = parseSection(object["global"] as? [String: Any] ?? [:], profile: nil, into: &file)
        for (name, section) in object["profiles"] as? [String: Any] ?? [:] {
            guard let dict = section as? [String: Any] else {
                file.unreadableProxies.insert(name)
                continue
            }
            let parsed = parseSection(dict, profile: name, into: &file)
            if !parsed.isEmpty { file.profiles[name] = parsed }
        }
        for (name, section) in object["workspaces"] as? [String: Any] ?? [:] {
            guard let dict = section as? [String: Any] else { continue }
            let parsed = parseSection(dict, profile: nil, into: &file)
            if !parsed.isEmpty { file.workspaces[name] = parsed }
        }
        return file
    }

    /// Returns updated JSON with `key` set to `value` (or removed if `nil`) at `scope`,
    /// preserving all other keys (including unknown keys from newer builds).
    /// Throws when `data` is non-nil and unreadable so corrupt files are never silently overwritten.
    public static func setting(
        _ key: ConfigKey,
        to value: ConfigValue?,
        scope: ConfigScope,
        in data: Data?
    ) throws -> Data {
        if let value {
            _ = try ConfigValue.validate(key: key, value: value, requireCompleteProxyCredentials: true)
        }
        var object = try parseObject(data)
        let encodedValue: Any?
        switch value {
        case .bool(let flag)?:
            encodedValue = flag
        case .int(let n)?:
            encodedValue = n
        case .proxy(let spec?)?:
            encodedValue = try JSONSerialization.jsonObject(with: JSONEncoder().encode(spec))
        case .proxy(nil)?:
            encodedValue = "direct"
        case nil:
            encodedValue = nil
        }

        switch scope {
        case .default:
            throw Failure("cannot modify default config values")
        case .global:
            var section = object["global"] as? [String: Any] ?? [:]
            section[key.rawValue] = encodedValue
            object["global"] = section
        case .profile(let name):
            var profiles = object["profiles"] as? [String: Any] ?? [:]
            var section = profiles[name] as? [String: Any] ?? [:]
            section[key.rawValue] = encodedValue
            profiles[name] = section.isEmpty ? nil : section
            object["profiles"] = profiles
        case .workspace(let name):
            var workspaces = object["workspaces"] as? [String: Any] ?? [:]
            var section = workspaces[name] as? [String: Any] ?? [:]
            section[key.rawValue] = encodedValue
            workspaces[name] = section.isEmpty ? nil : section
            object["workspaces"] = workspaces
        }
        return try encode(object)
    }

    /// Removes a deleted profile's section while preserving the rest of the file.
    public static func removing(profile name: String, in data: Data) throws -> Data {
        var object = try parseObject(data)
        var profiles = object["profiles"] as? [String: Any] ?? [:]
        profiles[name] = nil
        object["profiles"] = profiles
        return try encode(object)
    }

    /// Atomically saves config JSON with 0600 permissions via `PrivateFile`.
    public static func save(_ data: Data, to url: URL) throws {
        try PrivateFile.write(data, toPath: url.path)
    }

    private static func parseSection(
        _ section: [String: Any],
        profile: String?,
        into file: inout ConfigFile
    ) -> [ConfigKey: ConfigValue] {
        var out: [ConfigKey: ConfigValue] = [:]
        for (name, raw) in section {
            guard let key = ConfigKey(rawValue: name) else { continue }
            switch key.valueKind {
            case .toggle:
                if let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
                    out[key] = .bool(number.boolValue)
                }
            case .integer(let range):
                if let number = raw as? NSNumber,
                   CFGetTypeID(number) != CFBooleanGetTypeID(),
                   !CFNumberIsFloatType(number),
                   range.contains(number.intValue) {
                    out[key] = .int(number.intValue)
                }
            case .proxy:
                if let text = raw as? String, text.lowercased() == "direct" {
                    out[key] = .proxy(nil)
                } else if JSONSerialization.isValidJSONObject(raw),
                          let json = try? JSONSerialization.data(withJSONObject: raw),
                          let spec = try? JSONDecoder().decode(ProxySpec.self, from: json),
                          (try? spec.validate()) != nil {
                    out[key] = .proxy(spec)
                } else if let profile {
                    file.unreadableProxies.insert(profile)
                }
            }
        }
        return out
    }

    private static func parseObject(_ data: Data?) throws -> [String: Any] {
        guard let data else { return [:] }
        guard read(data) != nil,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure(unreadableFile)
        }
        return object
    }

    public static func encode(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
    }

    public static let unreadableFile = "config.json cannot be read; fix or remove it before modifying settings"
}
