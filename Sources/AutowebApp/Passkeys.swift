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
    /// Passkeys deleted while their removal from the open tabs is still under way, as "<profile>\0<id>". A sync in
    /// that window would read them from an authenticator and write them back.
    private var pendingDeletions: Set<String> = []
    /// Called when passkeys.json gains, changes or loses a passkey.
    var onChange: (() -> Void)?

    init(file: URL) {
        let root = file.hasDirectoryPath ? file : file.deletingLastPathComponent()
        self.store = PasskeyStore(root: root)
    }

    /// Enables CDP `WebAuthn` on `tab`, creates a virtual authenticator, and seeds existing passkeys for `profileName`.
    func attach(tab: Tab, profileName: String) async throws {
        let cdp = try tab.loadedSession().cdp
        _ = try await cdp.send("WebAuthn.enable", ["enableUI": false])
        let options: JSONObject = [
            "protocol": "ctap2",
            "transport": "internal",
            "hasResidentKey": true,
            "hasUserVerification": true,
            "isUserVerified": true,
            "automaticPresenceSimulation": true,
        ]
        let reply = try await cdp.send("WebAuthn.addVirtualAuthenticator", ["options": options])
        guard let authenticatorID = reply["authenticatorId"] as? String, !authenticatorID.isEmpty else {
            throw Failure("WebAuthn.addVirtualAuthenticator returned no authenticatorId")
        }
        authenticators[tab.id] = authenticatorID

        guard profileName != StoredPasskey.ephemeralProfile, !profileName.isEmpty else { return }
        let existing = try store.list(profile: profileName)
        for passkey in existing {
            _ = try await cdp.send("WebAuthn.addCredential", [
                "authenticatorId": authenticatorID,
                "credential": passkey.cdpCredentialPayload(),
            ])
        }
    }

    /// Reads credentials from `tab`'s virtual authenticator and persists any new or updated ones to `store`.
    func syncFromTab(_ tab: Tab, profileName: String) async {
        guard profileName != StoredPasskey.ephemeralProfile, !profileName.isEmpty else { return }
        guard let authenticatorID = authenticators[tab.id], let cdp = tab.session?.cdp else { return }
        guard let reply = try? await cdp.send("WebAuthn.getCredentials", ["authenticatorId": authenticatorID], timeout: .seconds(3)),
              let rawCredentials = reply["credentials"] as? [JSONObject] else {
            return
        }

        let existing = (try? store.list(profile: profileName)) ?? []
        let existingByID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        let now = Date()
        var changed = false

        for raw in rawCredentials {
            guard var incoming = StoredPasskey(cdpCredential: raw, profile: profileName, createdAt: now),
                  !pendingDeletions.contains(Self.deletionKey(profile: profileName, id: incoming.id)) else {
                continue
            }
            if let current = existingByID[incoming.id] {
                // `WebAuthn.addCredential` does not carry `userName` or `userDisplayName`, so preserve stored metadata.
                if incoming.userName.isEmpty { incoming.userName = current.userName }
                if incoming.userDisplayName == nil { incoming.userDisplayName = current.userDisplayName }
                incoming.createdAt = current.createdAt
                if incoming == current { continue }
            }
            if (try? store.upsert(incoming)) != nil { changed = true }
        }
        if changed { onChange?() }
    }

    func beginPendingDeletion(_ passkey: StoredPasskey) {
        pendingDeletions.insert(Self.deletionKey(profile: passkey.profile, id: passkey.id))
    }

    func finishPendingDeletion(_ passkey: StoredPasskey) {
        pendingDeletions.remove(Self.deletionKey(profile: passkey.profile, id: passkey.id))
    }

    private static func deletionKey(profile: String, id: String) -> String { "\(profile)\0\(id)" }

    /// Takes a deleted passkey out of the virtual authenticators of `tabs`, so the next sync cannot bring it back.
    func removeFromAuthenticators(_ passkey: StoredPasskey, tabs: [Tab]) async {
        let credentialID = StoredPasskey.base64FromBase64url(passkey.id)
        for tab in tabs {
            guard let authenticatorID = authenticators[tab.id], let cdp = tab.session?.cdp else { continue }
            _ = try? await cdp.send("WebAuthn.removeCredential",
                                        ["authenticatorId": authenticatorID, "credentialId": credentialID], timeout: .seconds(3))
        }
    }

    /// Stops tracking the virtual authenticator of a tab that closed or unloaded: it went with the browser.
    func detach(tabID: Int) {
        authenticators.removeValue(forKey: tabID)
    }

    /// Lists stored passkeys, optionally filtered to one profile.
    func list(profile: String? = nil) -> [StoredPasskey] {
        (try? store.list(profile: profile)) ?? []
    }

    /// Deletes the single passkey matching `idPrefix` (within `profile`, if given) and returns it.
    func delete(idPrefix: String, profile: String? = nil) throws -> StoredPasskey {
        if let removed = try store.remove(id: idPrefix, profile: profile) {
            onChange?()
            return removed
        }
        if idPrefix.count < PasskeyStore.minimumPrefixLength {
            throw Failure("no passkey matches '\(idPrefix)' (prefixes must be at least \(PasskeyStore.minimumPrefixLength) characters)")
        }
        throw Failure("no passkey matches '\(idPrefix)'")
    }
}

/// `passkey list` and `passkey delete`, over the passkeys `PasskeyManager` keeps in `<root>/passkeys.json`.
extension Browser {
    /// Copies new and changed passkeys out of the virtual authenticators of every named profile's loaded tabs.
    func syncPasskeys(_ workspaces: [Workspace]? = nil) async {
        for workspace in workspaces ?? model.workspaces {
            guard let profile = workspace.profileName else { continue }
            for tab in workspace.tabs where tab.isAttached && !tab.isClosed {
                await passkeys.syncFromTab(tab, profileName: profile)
            }
        }
    }

    /// Deletes a stored passkey and takes it out of the open tabs' authenticators too: left there, the next sync
    /// would write it back to passkeys.json. Syncs that run meanwhile skip it.
    @discardableResult
    func deletePasskey(id: String, profile: String?) async throws -> StoredPasskey {
        let deleted = try passkeys.delete(idPrefix: id, profile: profile)
        passkeys.beginPendingDeletion(deleted)
        defer { passkeys.finishPendingDeletion(deleted) }
        await forgetInOpenTabs(deleted)
        return deleted
    }

    /// Takes a passkey deleted from passkeys.json out of the authenticators of its profile's open tabs.
    func forgetInOpenTabs(_ deleted: StoredPasskey) async {
        let tabs = model.workspaces.filter { $0.profileName == deleted.profile }.flatMap(\.tabs)
        await passkeys.removeFromAuthenticators(deleted, tabs: tabs)
    }

    func passkey(_ request: Request) async throws -> Response {
        if let profile = request.profile { try ProfileStore.checkName(profile) }
        // -p's profile, else the open workspace's named one, else every profile.
        let profile = request.profile ?? model.workspace(named: request.workspace)?.profileName
        await syncPasskeys()
        if request.command == "passkey delete" {
            let deleted = try await deletePasskey(id: request.args[0], profile: profile)
            return Response(ok: true, sections: [.result("deleted passkey \(deleted.publicSummary())")])
        }
        let stored = try passkeys.store.list(profile: profile, rpId: request.options["rp"])
        let scope = profile.map { "profile \($0)" } ?? "any profile"
        let lines = stored.map { "- " + $0.publicSummary() }
        return Response(ok: true, sections: [
            Section("Passkeys", lines.isEmpty ? "no passkeys for \(scope)" : lines.joined(separator: "\n"), format: .lines),
        ])
    }
}
