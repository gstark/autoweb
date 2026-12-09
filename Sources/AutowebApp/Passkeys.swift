import AutowebCore
import Foundation

/// Manages per-tab CDP `WebAuthn` virtual authenticators backed by `PasskeyStore`.
///
/// Each attached tab receives a CTAP2 internal virtual authenticator with automatic user presence and
/// user verification. Named profiles seed their stored passkeys on attach and persist newly created or
/// updated credentials back to `passkeys.json` (0600); ephemeral workspaces stay in memory only.
@MainActor
final class PasskeyManager {
    let store: PasskeyStore
    private var authenticators: [Int: String] = [:]

    init(file: URL) {
        let root = file.hasDirectoryPath ? file : file.deletingLastPathComponent()
        self.store = PasskeyStore(root: root)
    }

    /// Enables CDP `WebAuthn` on `tab`, creates a virtual authenticator, and seeds existing passkeys for `profileName`.
    func attach(tab: Tab, profileName: String) async throws {
        _ = try await tab.cdp.send("WebAuthn.enable", ["enableUI": false])
        let options: JSONObject = [
            "protocol": "ctap2",
            "transport": "internal",
            "hasResidentKey": true,
            "hasUserVerification": true,
            "isUserVerified": true,
            "automaticPresenceSimulation": true,
        ]
        let reply = try await tab.cdp.send("WebAuthn.addVirtualAuthenticator", ["options": options])
        guard let authenticatorID = reply["authenticatorId"] as? String, !authenticatorID.isEmpty else {
            throw Failure("WebAuthn.addVirtualAuthenticator returned no authenticatorId")
        }
        authenticators[tab.id] = authenticatorID

        guard profileName != StoredPasskey.ephemeralProfile, !profileName.isEmpty else { return }
        let existing = try store.list(profile: profileName)
        for passkey in existing {
            _ = try await tab.cdp.send("WebAuthn.addCredential", [
                "authenticatorId": authenticatorID,
                "credential": passkey.cdpCredentialPayload(),
            ])
        }
    }

    /// Reads credentials from `tab`'s virtual authenticator and persists any new or updated ones to `store`.
    func syncFromTab(_ tab: Tab, profileName: String) async {
        guard profileName != StoredPasskey.ephemeralProfile, !profileName.isEmpty else { return }
        guard let authenticatorID = authenticators[tab.id] else { return }
        guard let reply = try? await tab.cdp.send("WebAuthn.getCredentials", ["authenticatorId": authenticatorID], timeout: .seconds(3)),
              let rawCredentials = reply["credentials"] as? [JSONObject] else {
            return
        }

        let existing = (try? store.list(profile: profileName)) ?? []
        let existingByID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        let now = Date()

        for raw in rawCredentials {
            guard var incoming = StoredPasskey(cdpCredential: raw, profile: profileName, createdAt: now) else {
                continue
            }
            if let current = existingByID[incoming.id] {
                // `WebAuthn.addCredential` does not carry `userName` or `userDisplayName`, so preserve stored metadata.
                if incoming.userName.isEmpty { incoming.userName = current.userName }
                if incoming.userDisplayName == nil { incoming.userDisplayName = current.userDisplayName }
                incoming.createdAt = current.createdAt
                if incoming == current { continue }
            }
            try? store.upsert(incoming)
        }
    }

    /// Takes a deleted passkey out of the virtual authenticators of `tabs`, so the next sync cannot bring it back.
    func removeFromAuthenticators(_ passkey: StoredPasskey, tabs: [Tab]) async {
        let credentialID = StoredPasskey.base64FromBase64url(passkey.id)
        for tab in tabs {
            guard let authenticatorID = authenticators[tab.id] else { continue }
            _ = try? await tab.cdp.send("WebAuthn.removeCredential",
                                        ["authenticatorId": authenticatorID, "credentialId": credentialID], timeout: .seconds(3))
        }
    }

    /// Stops tracking the virtual authenticator for a closed or detached tab.
    func detach(tabID: Int) {
        authenticators.removeValue(forKey: tabID)
    }

    /// Lists stored passkeys, optionally filtered to one profile.
    func list(profile: String? = nil) -> [StoredPasskey] {
        (try? store.list(profile: profile)) ?? []
    }

    /// Deletes the single passkey matching `idPrefix` (within `profile`, if given) and returns it.
    func delete(idPrefix: String, profile: String? = nil) throws -> StoredPasskey {
        let candidates = try store.list(profile: profile)
        var matches = candidates.filter { $0.id == idPrefix }
        if matches.isEmpty, idPrefix.count >= PasskeyStore.minimumPrefixLength {
            matches = candidates.filter { $0.id.hasPrefix(idPrefix) }
        }
        guard !matches.isEmpty else {
            if idPrefix.count < PasskeyStore.minimumPrefixLength {
                throw Failure("no passkey matches '\(idPrefix)' (prefixes must be at least \(PasskeyStore.minimumPrefixLength) characters)")
            }
            throw Failure("no passkey matches '\(idPrefix)'")
        }
        guard matches.count == 1 else {
            let names = matches.map { "\($0.id) (\($0.rpId), profile \($0.profile))" }.joined(separator: ", ")
            throw Failure("\(idPrefix) matches \(matches.count) passkeys: \(names)")
        }
        let target = matches[0]
        guard try store.delete(id: target.id, profile: target.profile) else {
            throw Failure("no passkey matches '\(idPrefix)'")
        }
        return target
    }
}
