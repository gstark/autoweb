import AutowebCore
import CEFBridge
import Foundation

// Hands out one AWProfile per spec, so every browser opened on the same spec shares its cookies and storage.
// A spec is persistent:<name> (on disk at <cache root>/profile-<name>) or ephemeral:<name> (in memory; the name
// only tells profiles apart). Workspaces ask for named persistent profiles with named(_:).
final class ProfileStore {
    // Chrome's profile manager only opens a profile that is a direct child of root_cache_path, so persistent
    // profiles sit beside Chrome's own Default directory. The profile- prefix keeps them apart from Chrome's names.
    let cacheRoot: URL
    let config: ConfigStore
    private var profiles: [String: AWProfile] = [:]

    init(cacheRoot: URL, config: ConfigStore) {
        self.cacheRoot = cacheRoot
        self.config = config
    }

    static func isValidName(_ name: String) -> Bool {
        name.wholeMatch(of: #/[a-z0-9][a-z0-9-]{0,31}/#) != nil
    }

    static func checkName(_ name: String) throws {
        guard isValidName(name) else {
            throw Failure("a profile name is 1 to 32 lowercase letters, digits or dashes, starting with a letter or digit; not '\(name)'")
        }
    }

    func directory(of name: String) -> URL {
        cacheRoot.appending(path: "profile-\(name)")
    }

    /// The shared profile for `name`, with config.json's proxy applied again: CEF may still hold a proxy on disk that
    /// was removed since, and it must never route a request.
    func named(_ name: String) throws -> AWProfile {
        try Self.checkName(name)
        let profile = persistent(name)
        try apply(config.proxy(for: name), to: profile)
        return profile
    }

    /// The open profile for `name`, if one is loaded.
    func loaded(_ name: String) -> AWProfile? {
        profiles["persistent:\(name)"]
    }

    /// Forgets the loaded profile, so a later open starts from what is on disk.
    func drop(_ name: String) {
        profiles["persistent:\(name)"] = nil
    }

    /// Names with a directory on disk.
    func namesOnDisk() -> [String] {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: cacheRoot.path)) ?? []
        return entries.compactMap { entry in
            guard entry.hasPrefix("profile-") else { return nil }
            let name = String(entry.dropFirst("profile-".count))
            return Self.isValidName(name) ? name : nil
        }
    }

    func apply(_ proxy: ProxySpec?, to profile: AWProfile) throws {
        var message: NSString?
        if !profile.setProxyServer(proxy?.cefServerString, error: &message) {
            throw Failure((message as String?) ?? "CEF refused the proxy")
        }
    }

    func profile(for spec: String) throws -> AWProfile {
        if let existing = profiles[spec] {
            return existing
        }
        let parts = spec.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, ["persistent", "ephemeral"].contains(parts[0]) else {
            throw AutowebError("a profile is persistent:<name> or ephemeral:<name>, not '\(spec)'")
        }
        let name = parts[1]
        guard Self.isValidName(name) else {
            throw AutowebError("a profile name matches [a-z0-9][a-z0-9-]{0,31}, not '\(name)'")
        }
        if parts[0] == "persistent" {
            let profile = persistent(name)
            try apply(config.proxy(for: name), to: profile)
            return profile
        }
        let profile = AWProfile.ephemeral()
        profiles[spec] = profile
        return profile
    }

    private func persistent(_ name: String) -> AWProfile {
        let key = "persistent:\(name)"
        if let existing = profiles[key] {
            return existing
        }
        let profile = AWProfile.persistent(cachePath: directory(of: name).path)
        profiles[key] = profile
        return profile
    }
}

// Its description is what a control reply or log line shows.
struct AutowebError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}
