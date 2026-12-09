import CEFBridge
import Foundation

// Hands out one AWProfile per spec, so every browser opened on the same spec shares its cookies and storage.
// A spec is persistent:<name> (on disk at <cache root>/profile-<name>) or ephemeral:<name> (in memory; the name
// only tells profiles apart).
final class ProfileStore {
    // Chrome's profile manager only opens a profile that is a direct child of root_cache_path, so persistent
    // profiles sit beside Chrome's own Default directory. The profile- prefix keeps them apart from Chrome's names.
    private let cacheRoot: URL
    private var profiles: [String: AWProfile] = [:]

    init(cacheRoot: URL) {
        self.cacheRoot = cacheRoot
    }

    static func isValidName(_ name: String) -> Bool {
        name.wholeMatch(of: #/[a-z0-9][a-z0-9-]{0,31}/#) != nil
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
        let profile: AWProfile
        if parts[0] == "persistent" {
            let path = cacheRoot.appending(path: "profile-\(name)")
            profile = AWProfile.persistent(cachePath: path.path)
        } else {
            profile = AWProfile.ephemeral()
        }
        profiles[spec] = profile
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
