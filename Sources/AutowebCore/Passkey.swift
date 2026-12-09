import Darwin
import Foundation

/// One passkey held by Chromium's CDP virtual authenticator (`WebAuthn.addVirtualAuthenticator`). A named profile's
/// passkeys are kept in `<root>/passkeys.json` and given back to its authenticator with `WebAuthn.addCredential`; an
/// ephemeral workspace's live only in its authenticator and go with it.
public struct StoredPasskey: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    /// The profile name of a workspace without a named profile. Such passkeys are never written to disk.
    public static let ephemeralProfile = "ephemeral"

    /// The credential ID, base64url without padding (as WebAuthn and the CLI show it).
    public var id: String
    public var profile: String
    public var rpId: String
    public var userName: String
    public var userDisplayName: String?
    /// Standard base64, as CDP gives it. Empty when the authenticator gave none.
    public var userHandle: String
    /// Standard base64 of the PKCS#8 key, as CDP `WebAuthn.getCredentials` gives it and `WebAuthn.addCredential` takes it.
    public var privateKey: String
    public var signCount: Int
    public var isResidentCredential: Bool
    public var createdAt: Date

    public init(id: String, profile: String, rpId: String, userName: String, userDisplayName: String? = nil,
                userHandle: String, privateKey: String, signCount: Int, isResidentCredential: Bool, createdAt: Date) {
        self.id = id
        self.profile = profile
        self.rpId = rpId
        self.userName = userName
        self.userDisplayName = userDisplayName
        self.userHandle = userHandle
        self.privateKey = privateKey
        self.signCount = signCount
        self.isResidentCredential = isResidentCredential
        self.createdAt = createdAt
    }

    public var isEphemeral: Bool { profile == Self.ephemeralProfile }

    /// One credential from CDP `WebAuthn.getCredentials`. `userName`, `userDisplayName` and `userHandle` are optional
    /// in CDP; nil when `credentialId`, `rpId` or `privateKey` is missing or `credentialId` is not base64.
    public init?(cdpCredential credential: [String: Any], profile: String, createdAt: Date) {
        guard let credentialID = credential["credentialId"] as? String, let id = Self.base64urlFromBase64(credentialID),
              let rpId = credential["rpId"] as? String, !rpId.isEmpty,
              let privateKey = credential["privateKey"] as? String, !privateKey.isEmpty else { return nil }
        let displayName = credential["userDisplayName"] as? String
        self.init(id: id, profile: profile, rpId: rpId, userName: credential["userName"] as? String ?? "",
                  userDisplayName: displayName?.isEmpty == false ? displayName : nil,
                  userHandle: credential["userHandle"] as? String ?? "", privateKey: privateKey,
                  signCount: (credential["signCount"] as? NSNumber)?.intValue ?? 0,
                  isResidentCredential: credential["isResidentCredential"] as? Bool ?? false, createdAt: createdAt)
    }

    /// The `credential` parameter of CDP `WebAuthn.addCredential`. CDP binary fields are standard base64.
    public func cdpCredentialPayload() -> [String: Any] {
        var payload: [String: Any] = [
            "credentialId": Self.base64FromBase64url(id),
            "isResidentCredential": isResidentCredential,
            "rpId": rpId,
            "privateKey": privateKey,
            "signCount": signCount,
        ]
        if !userHandle.isEmpty { payload["userHandle"] = userHandle }
        return payload
    }

    /// One line for `passkey list`. It never includes the private key or the user handle.
    public func publicSummary() -> String {
        let user = userDisplayName.map { "\(userName) (\($0))" } ?? userName
        let created = ISO8601DateFormatter().string(from: createdAt)
        let kind = isResidentCredential ? "discoverable" : "non-discoverable"
        return "\(id)  \(rpId)  user \(user.isEmpty ? "-" : user)  profile \(profile)  \(kind)  signCount \(signCount)  created \(created)"
    }

    /// `print` and string interpolation show the summary, so a log line cannot carry the private key by accident.
    public var description: String { publicSummary() }
    public var debugDescription: String { "StoredPasskey(\(publicSummary()))" }

    public static func base64urlFromBase64(_ text: String) -> String? {
        guard let data = Data(base64Encoded: text) else { return nil }
        return data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func base64FromBase64url(_ text: String) -> String {
        let base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return base64 + String(repeating: "=", count: (4 - base64.count % 4) % 4)
    }
}

/// Reads and writes `<root>/passkeys.json`, a 0600 JSON array of `StoredPasskey`. Each call reads the file again, so
/// two stores on one root never lose each other's changes to a stale copy. A file that exists but cannot be read is
/// refused, never overwritten.
public struct PasskeyStore: Sendable {
    public static let fileName = "passkeys.json"
    /// The shortest ID prefix that `delete` takes.
    public static let minimumPrefixLength = 8

    public let file: URL
    private let lockFile: URL

    public init(root: URL) {
        file = root.appendingPathComponent(Self.fileName)
        lockFile = root.appendingPathComponent(".passkeys.lock")
    }

    /// The passkeys of `profile` (all profiles when nil) for `rpId` (all sites when nil), in the order they were added.
    public func list(profile: String? = nil, rpId: String? = nil) throws -> [StoredPasskey] {
        try load().filter { (profile == nil || $0.profile == profile) && (rpId == nil || $0.rpId == rpId) }
    }

    /// Adds `passkey`, or replaces the one with the same profile and ID (a new sign count after a sign-in). A
    /// replacement keeps the first `createdAt`. Refuses an ephemeral passkey.
    public func upsert(_ passkey: StoredPasskey) throws {
        guard !passkey.profile.isEmpty else { throw Failure("passkey \(passkey.id) for \(passkey.rpId) has no profile") }
        guard !passkey.isEphemeral else { throw Failure("passkeys of profile \(StoredPasskey.ephemeralProfile) are not saved") }
        try POSIXIO.withFileLock(at: lockFile) {
            var all = try load()
            if let index = all.firstIndex(where: { $0.profile == passkey.profile && $0.id == passkey.id }) {
                var updated = passkey
                updated.createdAt = all[index].createdAt
                all[index] = updated
            } else {
                all.append(passkey)
            }
            try save(all)
        }
    }

    /// Deletes the passkey whose ID is `id`, or starts with `id` when that is at least `minimumPrefixLength`
    /// characters, and returns it. `profile` limits the search to one profile. Nil when nothing matches; throws when
    /// the ID or prefix matches more than one passkey.
    @discardableResult
    public func remove(id: String, profile: String? = nil) throws -> StoredPasskey? {
        guard !id.isEmpty else { return nil }
        return try POSIXIO.withFileLock(at: lockFile) {
            var all = try load()
            let inScope = all.indices.filter { profile == nil || all[$0].profile == profile }
            var matches = inScope.filter { all[$0].id == id }
            if matches.isEmpty, id.count >= Self.minimumPrefixLength {
                matches = inScope.filter { all[$0].id.hasPrefix(id) }
            }
            guard !matches.isEmpty else { return nil }
            guard matches.count == 1 else {
                let names = matches.map { "\(all[$0].id) (\(all[$0].rpId), profile \(all[$0].profile))" }.joined(separator: ", ")
                throw Failure("\(id) matches \(matches.count) passkeys: \(names)")
            }
            let removed = all.remove(at: matches[0])
            try save(all)
            return removed
        }
    }

    /// `remove`, as whether anything matched.
    @discardableResult
    public func delete(id: String, profile: String? = nil) throws -> Bool {
        try remove(id: id, profile: profile) != nil
    }

    /// Deletes every passkey of `profile`, for `profile delete`. Returns how many it deleted, and leaves the file
    /// alone when there were none.
    @discardableResult
    public func removeProfile(_ profile: String) throws -> Int {
        try POSIXIO.withFileLock(at: lockFile) {
            let all = try load()
            let kept = all.filter { $0.profile != profile }
            guard kept.count != all.count else { return 0 }
            try save(kept)
            return all.count - kept.count
        }
    }

    private func load() throws -> [StoredPasskey] {
        guard let data = try POSIXIO.readDataOrMissing(at: file) else { return [] }
        do {
            return try Self.decoder.decode([StoredPasskey].self, from: data)
        } catch {
            throw Failure("could not decode \(file.path); autoweb leaves it as it is")
        }
    }

    private func save(_ passkeys: [StoredPasskey]) throws {
        let data: Data
        do {
            data = try Self.encoder.encode(passkeys)
        } catch {
            throw Failure("could not encode passkeys: \(error.localizedDescription)")
        }
        try PrivateFile.write(data, toPath: file.path)
    }

    // Seconds, not ISO 8601: ISO 8601 drops the fraction of a second.
    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }
}
