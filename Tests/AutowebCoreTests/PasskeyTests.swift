import Foundation
import Testing
import AutowebCore

private let secretKey = "MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgSECRETKEYSECRETKEY"

private func passkey(_ id: String, profile: String = "work", rpId: String = "example.com", userName: String = "alice",
                     signCount: Int = 0, created: TimeInterval = 1_800_000_000) -> StoredPasskey {
    StoredPasskey(id: id, profile: profile, rpId: rpId, userName: userName, userDisplayName: "Alice A",
                  userHandle: "dXNlci0x", privateKey: secretKey, signCount: signCount, isResidentCredential: true,
                  createdAt: Date(timeIntervalSince1970: created))
}

// MARK: - Persistence

@Test func passkeyStoreRoundTripIsPrivate() throws {
    let dir = TempDir("passkey-roundtrip")
    defer { dir.cleanup() }
    let store = PasskeyStore(root: dir.url)
    #expect(store.file == dir.file("passkeys.json"))
    #expect(try store.list().isEmpty)
    let first = passkey("AAAAAAAAAAAA"), second = passkey("BBBBBBBBBBBB", profile: "home", rpId: "github.com")
    try store.upsert(first)
    try store.upsert(second)
    #expect(mode(store.file.path) == 0o600)
    // A second store on the same root reads the file again.
    #expect(try PasskeyStore(root: dir.url).list() == [first, second])
    let entries = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
    #expect(entries == ["passkeys.json", ".passkeys.lock"])
    #expect(mode(dir.file(".passkeys.lock").path) == 0o600)
}

@Test func passkeyStoreWritesSortedKeys() throws {
    let dir = TempDir("passkey-sorted")
    defer { dir.cleanup() }
    let store = PasskeyStore(root: dir.url)
    try store.upsert(passkey("AAAAAAAAAAAA"))
    let text = try String(contentsOf: store.file, encoding: .utf8)
    let keys = ["createdAt", "id", "isResidentCredential", "privateKey", "profile", "rpId", "signCount", "userDisplayName",
                "userHandle", "userName"]
    let positions = try keys.map { try #require(text.range(of: "\"\($0)\"")).lowerBound }
    #expect(positions == positions.sorted())
}

@Test func passkeyStoreRefusesAnUnreadableFile() throws {
    let dir = TempDir("passkey-bad")
    defer { dir.cleanup() }
    let store = PasskeyStore(root: dir.url)
    try Data("not json".utf8).write(to: store.file)
    #expect(throws: Failure.self) { try store.list() }
    #expect(throws: Failure.self) { try store.upsert(passkey("AAAAAAAAAAAA")) }
    #expect(try String(contentsOf: store.file, encoding: .utf8) == "not json")
}

@Test func passkeyStoreRefusesEphemeralAndUnnamedProfiles() throws {
    let dir = TempDir("passkey-ephemeral")
    defer { dir.cleanup() }
    let store = PasskeyStore(root: dir.url)
    #expect(throws: Failure.self) { try store.upsert(passkey("AAAAAAAAAAAA", profile: StoredPasskey.ephemeralProfile)) }
    #expect(throws: Failure.self) { try store.upsert(passkey("AAAAAAAAAAAA", profile: "")) }
    #expect(!FileManager.default.fileExists(atPath: store.file.path))
}

// MARK: - List and upsert

@Test func passkeyStoreFiltersByProfileAndRpId() throws {
    let dir = TempDir("passkey-filter")
    defer { dir.cleanup() }
    let store = PasskeyStore(root: dir.url)
    let a = passkey("AAAAAAAAAAAA", profile: "work", rpId: "example.com")
    let b = passkey("BBBBBBBBBBBB", profile: "work", rpId: "github.com")
    let c = passkey("CCCCCCCCCCCC", profile: "home", rpId: "example.com")
    for p in [a, b, c] { try store.upsert(p) }
    #expect(try store.list(profile: "work") == [a, b])
    #expect(try store.list(rpId: "example.com") == [a, c])
    #expect(try store.list(profile: "home", rpId: "example.com") == [c])
    #expect(try store.list(profile: "home", rpId: "github.com").isEmpty)
    #expect(try store.list(profile: "nobody").isEmpty)
}

@Test func passkeyStoreUpsertUpdatesSignCountAndKeepsCreatedAt() throws {
    let dir = TempDir("passkey-upsert")
    defer { dir.cleanup() }
    let store = PasskeyStore(root: dir.url)
    try store.upsert(passkey("AAAAAAAAAAAA", signCount: 1, created: 1_800_000_000))
    try store.upsert(passkey("AAAAAAAAAAAA", signCount: 5, created: 1_900_000_000))
    let stored = try store.list()
    #expect(stored.count == 1)
    #expect(stored.first?.signCount == 5)
    #expect(stored.first?.createdAt == Date(timeIntervalSince1970: 1_800_000_000))
    // The same ID in another profile is another passkey.
    try store.upsert(passkey("AAAAAAAAAAAA", profile: "home", signCount: 2))
    #expect(try store.list().map(\.profile) == ["work", "home"])
    #expect(try store.list(profile: "work").first?.signCount == 5)
}

@Test func passkeyStoreKeepsFractionalCreatedAt() throws {
    let dir = TempDir("passkey-fraction")
    defer { dir.cleanup() }
    let store = PasskeyStore(root: dir.url)
    try store.upsert(passkey("AAAAAAAAAAAA", created: 1_800_000_000.5))
    #expect(try store.list().first?.createdAt == Date(timeIntervalSince1970: 1_800_000_000.5))
}

// MARK: - Delete

@Test func passkeyStoreDeletesByFullID() throws {
    let dir = TempDir("passkey-delete")
    defer { dir.cleanup() }
    let store = PasskeyStore(root: dir.url)
    try store.upsert(passkey("short"))
    try store.upsert(passkey("BBBBBBBBBBBB"))
    // A full ID shorter than the prefix minimum still matches.
    #expect(try store.delete(id: "short"))
    #expect(try store.list().map(\.id) == ["BBBBBBBBBBBB"])
    #expect(try !store.delete(id: "short"))
    #expect(try !store.delete(id: ""))
}

@Test func passkeyStoreDeletesByUniquePrefix() throws {
    let dir = TempDir("passkey-prefix")
    defer { dir.cleanup() }
    let store = PasskeyStore(root: dir.url)
    try store.upsert(passkey("abcdefgh-one"))
    try store.upsert(passkey("abcdefgh-two"))
    try store.upsert(passkey("zyxwvuts-one"))
    // Too short for a prefix.
    #expect(try !store.delete(id: "zyxwvut"))
    // More than one match.
    #expect(throws: Failure.self) { try store.delete(id: "abcdefgh") }
    #expect(try store.list().count == 3)
    #expect(try store.delete(id: "zyxwvuts"))
    #expect(try store.delete(id: "abcdefgh-t"))
    #expect(try store.list().map(\.id) == ["abcdefgh-one"])
}

@Test func passkeyStoreDeleteLimitsToProfile() throws {
    let dir = TempDir("passkey-delete-profile")
    defer { dir.cleanup() }
    let store = PasskeyStore(root: dir.url)
    try store.upsert(passkey("AAAAAAAAAAAA", profile: "work"))
    try store.upsert(passkey("AAAAAAAAAAAA", profile: "home"))
    // The same ID in two profiles is ambiguous without a profile.
    #expect(throws: Failure.self) { try store.delete(id: "AAAAAAAAAAAA") }
    #expect(try !store.delete(id: "AAAAAAAAAAAA", profile: "other"))
    #expect(try store.delete(id: "AAAAAAAA", profile: "home"))
    #expect(try store.list().map(\.profile) == ["work"])
}

@Test func passkeyStoreRemoveReturnsTheDeletedPasskey() throws {
    let dir = TempDir("passkey-remove")
    defer { dir.cleanup() }
    let store = PasskeyStore(root: dir.url)
    let target = passkey("abcdefgh-one", profile: "work", rpId: "github.com")
    try store.upsert(target)
    try store.upsert(passkey("abcdefgh-two", profile: "work"))
    try store.upsert(passkey("short", profile: "home"))
    // A full ID shorter than the prefix minimum still matches, and the removed passkey comes back whole.
    #expect(try store.remove(id: "short")?.profile == "home")
    // Too short for a prefix, empty, or in another profile: nothing is removed.
    #expect(try store.remove(id: "abcdefg") == nil)
    #expect(try store.remove(id: "") == nil)
    #expect(try store.remove(id: "abcdefgh-one", profile: "home") == nil)
    // More than one match throws and leaves the file as it was.
    #expect(throws: Failure.self) { try store.remove(id: "abcdefgh") }
    #expect(try store.list().count == 2)
    #expect(try store.remove(id: "abcdefgh-o", profile: "work") == target)
    #expect(try store.list().map(\.id) == ["abcdefgh-two"])
    #expect(mode(store.file.path) == 0o600)
}

@Test func passkeyStoreRemovesAProfile() throws {
    let dir = TempDir("passkey-remove-profile")
    defer { dir.cleanup() }
    let store = PasskeyStore(root: dir.url)
    try store.upsert(passkey("AAAAAAAAAAAA", profile: "work"))
    try store.upsert(passkey("BBBBBBBBBBBB", profile: "work", rpId: "github.com"))
    try store.upsert(passkey("CCCCCCCCCCCC", profile: "home"))
    #expect(try store.removeProfile("work") == 2)
    #expect(try store.list().map(\.id) == ["CCCCCCCCCCCC"])
    #expect(try store.removeProfile("work") == 0)
    #expect(mode(store.file.path) == 0o600)
}

// MARK: - CDP conversion

@Test func passkeyCDPPayloadUsesStandardBase64() throws {
    // 0xfb 0xff 0xfe is "-__-" in base64url and "+//+" in base64.
    let p = passkey("-__-")
    let payload = p.cdpCredentialPayload()
    #expect(Set(payload.keys) == ["credentialId", "isResidentCredential", "rpId", "privateKey", "userHandle", "signCount"])
    #expect(payload["credentialId"] as? String == "+//+")
    #expect(payload["isResidentCredential"] as? Bool == true)
    #expect(payload["rpId"] as? String == "example.com")
    #expect(payload["privateKey"] as? String == secretKey)
    #expect(payload["userHandle"] as? String == "dXNlci0x")
    #expect(payload["signCount"] as? Int == 0)
    #expect(JSONSerialization.isValidJSONObject(payload))
}

@Test func passkeyCDPPayloadPadsAndOmitsEmptyUserHandle() {
    var p = passkey("AQ")
    p.userHandle = ""
    let payload = p.cdpCredentialPayload()
    #expect(payload["credentialId"] as? String == "AQ==")
    #expect(payload["userHandle"] == nil)
}

@Test func passkeyFromCDPCredential() throws {
    let created = Date(timeIntervalSince1970: 1_800_000_000)
    let credential: [String: Any] = [
        "credentialId": "+//+AQ==", "isResidentCredential": true, "rpId": "example.com", "privateKey": secretKey,
        "userHandle": "dXNlci0x", "signCount": NSNumber(value: 3), "userName": "alice", "userDisplayName": "Alice A",
    ]
    let p = try #require(StoredPasskey(cdpCredential: credential, profile: "work", createdAt: created))
    #expect(p == StoredPasskey(id: "-__-AQ", profile: "work", rpId: "example.com", userName: "alice", userDisplayName: "Alice A",
                               userHandle: "dXNlci0x", privateKey: secretKey, signCount: 3, isResidentCredential: true,
                               createdAt: created))
    // The payload gives CDP back what it gave.
    #expect(p.cdpCredentialPayload()["credentialId"] as? String == "+//+AQ==")
}

@Test func passkeyFromCDPCredentialWithOptionalFieldsMissing() throws {
    let credential: [String: Any] = ["credentialId": "AQID", "isResidentCredential": false, "rpId": "example.com",
                                     "privateKey": secretKey, "signCount": 0, "userDisplayName": ""]
    let p = try #require(StoredPasskey(cdpCredential: credential, profile: "work", createdAt: Date()))
    #expect(p.userName == "")
    #expect(p.userDisplayName == nil)
    #expect(p.userHandle == "")
    #expect(!p.isResidentCredential)
}

@Test func passkeyFromCDPCredentialRejectsIncompleteInput() {
    let complete: [String: Any] = ["credentialId": "AQID", "rpId": "example.com", "privateKey": secretKey]
    #expect(StoredPasskey(cdpCredential: complete, profile: "work", createdAt: Date()) != nil)
    for key in ["credentialId", "rpId", "privateKey"] {
        var credential = complete
        credential.removeValue(forKey: key)
        #expect(StoredPasskey(cdpCredential: credential, profile: "work", createdAt: Date()) == nil)
    }
    var notBase64 = complete
    notBase64["credentialId"] = "not base64!"
    #expect(StoredPasskey(cdpCredential: notBase64, profile: "work", createdAt: Date()) == nil)
}

// MARK: - Summary

@Test func passkeySummaryNeverShowsThePrivateKey() {
    let p = passkey("AAAAAAAAAAAA", signCount: 7)
    let summary = p.publicSummary()
    #expect(summary.contains("AAAAAAAAAAAA"))
    #expect(summary.contains("example.com"))
    #expect(summary.contains("alice (Alice A)"))
    #expect(summary.contains("profile work"))
    #expect(summary.contains("signCount 7"))
    #expect(summary.contains("2027-01-15T08:00:00Z"))
    for text in [summary, p.description, p.debugDescription, "\(p)", String(describing: p), String(reflecting: p)] {
        #expect(!text.contains(secretKey))
        #expect(!text.contains("SECRETKEY"))
        #expect(!text.contains("privateKey"))
    }
}

@Test func passkeySummaryWithoutUserName() {
    var p = passkey("AAAAAAAAAAAA", userName: "")
    p.userDisplayName = nil
    #expect(p.publicSummary().contains("user -"))
}

@Test func passkeyStoreSerializesConcurrentUpserts() throws {
    let dir = TempDir("passkey-concurrent")
    defer { dir.cleanup() }
    let store = PasskeyStore(root: dir.url)
    final class ErrorBox: @unchecked Sendable {
        let lock = NSLock()
        var firstError: Error?
        func record(_ error: Error) { lock.withLock { if firstError == nil { firstError = error } } }
    }
    let errors = ErrorBox()
    DispatchQueue.concurrentPerform(iterations: 24) { i in
        do {
            try store.upsert(passkey("cred-\(String(format: "%04d", i))", profile: "work", rpId: "example.com"))
        } catch {
            errors.record(error)
        }
    }
    if let err = errors.firstError { throw err }
    let stored = try store.list()
    #expect(stored.count == 24)
    #expect(Set(stored.map(\.id)).count == 24)
}

@Test func passkeyStoreRefusesBrokenSymlink() throws {
    let dir = TempDir("passkey-broken-sym")
    defer { dir.cleanup() }
    let store = PasskeyStore(root: dir.url)
    #expect(symlink(dir.file("missing-target").path, store.file.path) == 0)
    #expect(throws: Failure.self) { try store.list() }
}
