import AutowebCore
import CEFBridge
import Foundation

// Hands out one AWProfile per spec, so every browser opened on the same spec shares its cookies and storage.
// A spec is persistent:<name> (on disk at <cache root>/profile-<name>) or ephemeral:<name> (in memory; the name
// only tells profiles apart). Workspaces ask for named persistent profiles with named(_:).
@MainActor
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
    /// was removed since, and it must never route a request. Fails closed if `config.json` has an unreadable proxy.
    func named(_ name: String) throws -> AWProfile {
        try Self.checkName(name)
        let proxy = try config.checkedProxy(for: name)
        let profile = persistent(name)
        try apply(proxy, to: profile)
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
            throw Failure("a profile is persistent:<name> or ephemeral:<name>, not '\(spec)'")
        }
        let name = parts[1]
        guard Self.isValidName(name) else {
            throw Failure("a profile name matches [a-z0-9][a-z0-9-]{0,31}, not '\(name)'")
        }
        if parts[0] == "persistent" {
            let proxy = try config.checkedProxy(for: name)
            let profile = persistent(name)
            try apply(proxy, to: profile)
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

// MARK: - Profile commands

extension Browser {
    private func users(of profile: String) -> [Workspace] {
        model.workspaces.filter { $0.profileName == profile }
    }

    func profileLines() -> String {
        let names = Set(config.profileNames + profiles.namesOnDisk() + model.workspaces.compactMap(\.profileName))
        guard !names.isEmpty else { return "no named profiles" }
        return names.sorted().map { name in
            let open = users(of: name).map(\.name)
            let state = open.isEmpty ? "not open" : "open in \(open.joined(separator: ", "))"
            // ProxySpec.description never holds the password.
            let proxy = config.proxy(for: name).map { "proxy \($0.description)" } ?? "direct"
            return "- \(name): \(state), \(proxy)"
        }.joined(separator: "\n")
    }

    func deleteProfile(_ name: String) async throws -> Response {
        try ProfileStore.checkName(name)
        guard !deleting.contains(name) else { throw Failure("profile \(name) is already being deleted") }
        let open = users(of: name).map(\.name)
        guard open.isEmpty else {
            throw Failure("profile \(name) is open in workspace \(open.joined(separator: ", ")); close it first (autoweb ws close \(open[0]))")
        }
        let directory = profiles.directory(of: name)
        let onDisk = FileManager.default.fileExists(atPath: directory.path)
        let configured = config.profileNames.contains(name)
        let hasPasskeys = !passkeys.list(profile: name).isEmpty
        guard onDisk || configured || hasPasskeys || profiles.loaded(name) != nil else {
            throw Failure("there is no profile named \(name)")
        }
        // The passkeys go first: they hold private keys, and an unreadable passkeys.json stops the delete before
        // anything else of the profile is gone.
        try passkeys.store.removeProfile(name)
        if configured { try config.removeProfile(name) }
        deleting.insert(name)
        defer { deleting.remove(name) }
        if profiles.loaded(name) != nil {
            profiles.drop(name)
            // Chrome writes a profile's preferences and cache index when CEF lets go of it, a moment after the last
            // reference goes. Deleting before that leaves a half-written profile behind.
            try? await Task.sleep(for: Self.profileReleaseDelay)
        }
        if FileManager.default.fileExists(atPath: directory.path) {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {
                throw Failure("could not delete \(directory.path): \(error.localizedDescription)")
            }
        }
        return Response(ok: true, sections: [.result("deleted profile \(name)")])
    }

    func setProxy(_ name: String, url: String, password: String?) throws -> Response {
        try ProfileStore.checkName(name)
        var proxy = try ProxySpec.parse(url)
        if let password { proxy.password = password }
        try proxy.validate()
        try config.setProxy(proxy, for: name)
        if let profile = profiles.loaded(name) {
            try profiles.apply(proxy, to: profile)
        }
        return Response(ok: true, sections: [.result("profile \(name) uses proxy \(proxy.description)")])
    }

    func unsetProxy(_ name: String) throws -> Response {
        try ProfileStore.checkName(name)
        let had = config.proxy(for: name) != nil
        try config.setProxy(nil, for: name)
        if let profile = profiles.loaded(name) {
            try profiles.apply(nil, to: profile)
        }
        return Response(ok: true, sections: [.result(had ? "profile \(name) goes direct" : "profile \(name) had no proxy; it goes direct")])
    }
}
