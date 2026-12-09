import Darwin
import Foundation
import JavaScriptCore
import Testing
import AutowebCore

private func sampleState() -> SavedState {
    let used = Date(timeIntervalSince1970: 1_800_000_000)
    return SavedState(displayedTabID: 2, workspaces: [
        SavedWorkspace(name: "work", profileName: "github", tabs: [
            SavedTab(id: 1, url: "https://example.com/a?token=abc", title: "A",
                     sessionStorage: ["auth": "t0k3n", "quote": "say \"hi\"\n</script>"],
                     thumbnailFile: "1.png", lastUsedAt: used),
            SavedTab(id: 2, url: "https://example.org/", title: "B"),
        ], currentTabID: 2),
        SavedWorkspace(name: "empty", tabs: []),
    ])
}

private func entries(_ dir: TempDir) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
}

// MARK: - Save and load

@Test func savedWorkspacesRoundTripIsPrivate() throws {
    let dir = TempDir("ws-roundtrip")
    defer { dir.cleanup() }
    let file = dir.file("workspaces.json")
    let state = sampleState()
    try SavedWorkspacesStore.save(state, to: file)
    #expect(mode(file.path) == 0o600)
    #expect(SavedWorkspacesStore.load(from: file, logsFolder: dir.file("logs")) == .loaded(state))
    // Saving again replaces the file in place and leaves no temporary file.
    try SavedWorkspacesStore.save(SavedState(workspaces: []), to: file)
    #expect(SavedWorkspacesStore.load(from: file, logsFolder: dir.file("logs")) == .loaded(SavedState(workspaces: [])))
    #expect(entries(dir) == ["workspaces.json"])
}

@Test func savedWorkspacesWritesSortedKeysAndVersion() throws {
    let dir = TempDir("ws-sorted")
    defer { dir.cleanup() }
    let file = dir.file("workspaces.json")
    try SavedWorkspacesStore.save(sampleState(), to: file)
    let text = try String(contentsOf: file, encoding: .utf8)
    let displayed = try #require(text.range(of: "\"displayedTabID\""))
    let version = try #require(text.range(of: "\"version\""))
    let workspaces = try #require(text.range(of: "\"workspaces\""))
    #expect(displayed.lowerBound < version.lowerBound && version.lowerBound < workspaces.lowerBound)
    #expect(text.contains("\"version\" : 1"))
    #expect(text.contains("2027-01-15T08:00:00Z"))
}

@Test func savedWorkspacesSaveTightensLooseFileAndRefusesSymlink() throws {
    let dir = TempDir("ws-perm")
    defer { dir.cleanup() }
    let file = dir.file("workspaces.json")
    FileManager.default.createFile(atPath: file.path, contents: Data("{}".utf8), attributes: [.posixPermissions: 0o644])
    try SavedWorkspacesStore.save(sampleState(), to: file)
    #expect(mode(file.path) == 0o600)

    let link = dir.file("link.json")
    #expect(symlink(dir.file("elsewhere").path, link.path) == 0)
    #expect(throws: Failure.self) { try SavedWorkspacesStore.save(sampleState(), to: link) }
}

@Test func savedWorkspacesMissingFile() {
    let dir = TempDir("ws-missing")
    defer { dir.cleanup() }
    #expect(SavedWorkspacesStore.load(from: dir.file("workspaces.json"), logsFolder: dir.file("logs")) == .missing)
    // Nothing is logged for a first launch.
    #expect(!FileManager.default.fileExists(atPath: dir.file("logs").path))
}

@Test func savedWorkspacesDecodesOptionalFieldsAsNil() throws {
    let dir = TempDir("ws-minimal")
    defer { dir.cleanup() }
    let file = dir.file("workspaces.json")
    try Data(#"{"version":1,"workspaces":[{"name":"w","tabs":[{"id":7,"url":"about:blank","title":""}]}]}"#.utf8).write(to: file)
    let expected = SavedState(workspaces: [SavedWorkspace(name: "w", tabs: [SavedTab(id: 7, url: "about:blank", title: "")])])
    #expect(SavedWorkspacesStore.load(from: file, logsFolder: dir.file("logs")) == .loaded(expected))
}

@Test func savedWorkspacesIgnoresLegacyWorkspaceConfigField() throws {
    let dir = TempDir("ws-legacy-config")
    defer { dir.cleanup() }
    let file = dir.file("workspaces.json")
    try Data(#"{"version":1,"workspaces":[{"name":"work","config":{"adblock":"off"},"tabs":[{"id":3,"url":"https://example.com","title":"Ex"}]}]}"#.utf8)
        .write(to: file)
    let expected = SavedState(workspaces: [
        SavedWorkspace(name: "work", tabs: [SavedTab(id: 3, url: "https://example.com", title: "Ex")]),
    ])
    #expect(SavedWorkspacesStore.load(from: file, logsFolder: dir.file("logs")) == .loaded(expected))
}

// MARK: - Corrupt files

@Test func savedWorkspacesQuarantinesCorruptJSONAndLogs() throws {
    let dir = TempDir("ws-corrupt")
    defer { dir.cleanup() }
    let file = dir.file("workspaces.json")
    let logs = dir.file("logs")
    let bad = Data(#"{"version":1,"workspaces":[{"name":"w","tabs":[{"url":"https://x/?secret=SHH""#.utf8)
    try bad.write(to: file)
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    guard case .corrupt(let path, let reason) = SavedWorkspacesStore.load(from: file, logsFolder: logs, now: now) else {
        Issue.record("expected corrupt")
        return
    }
    #expect(path == dir.file("workspaces.json.bad-2027-01-15T08-00-00Z").path)
    #expect(reason == "invalid JSON")
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == bad)

    let logFile = logs.appendingPathComponent("workspaces.log").path
    #expect(mode(logFile) == 0o600)
    #expect(mode(logs.path) == 0o700)
    let log = try String(contentsOfFile: logFile, encoding: .utf8)
    #expect(log.hasPrefix("2027-01-15T08:00:00Z workspaces.json is corrupt (invalid JSON)"))
    #expect(log.contains(path))
    #expect(!log.contains("SHH"))
}

@Test func savedWorkspacesNeverOverwritesAnEarlierBackup() throws {
    let dir = TempDir("ws-backups")
    defer { dir.cleanup() }
    let file = dir.file("workspaces.json")
    let logs = dir.file("logs")
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var paths: [String] = []
    for content in ["first", "second"] {
        try Data(content.utf8).write(to: file)
        guard case .corrupt(let path, _) = SavedWorkspacesStore.load(from: file, logsFolder: logs, now: now) else {
            Issue.record("expected corrupt")
            return
        }
        paths.append(path)
    }
    #expect(paths == [dir.file("workspaces.json.bad-2027-01-15T08-00-00Z").path,
                      dir.file("workspaces.json.bad-2027-01-15T08-00-00Z-1").path])
    #expect(try String(contentsOfFile: paths[0], encoding: .utf8) == "first")
    #expect(try String(contentsOfFile: paths[1], encoding: .utf8) == "second")
    // One line per quarantine, appended.
    let log = try String(contentsOf: logs.appendingPathComponent("workspaces.log"), encoding: .utf8)
    #expect(log.split(separator: "\n").count == 2)
}

@Test func savedWorkspacesReasonNamesFieldWithoutValues() throws {
    let dir = TempDir("ws-shape")
    defer { dir.cleanup() }
    let file = dir.file("workspaces.json")
    try Data(#"{"version":1,"workspaces":[{"name":"w","tabs":[{"id":"nope","url":"https://x/?secret=SHH","title":"t"}]}]}"#.utf8).write(to: file)
    guard case .corrupt(_, let reason) = SavedWorkspacesStore.load(from: file, logsFolder: dir.file("logs")) else {
        Issue.record("expected corrupt")
        return
    }
    #expect(reason == "wrong type at workspaces[0].tabs[0].id")
}

@Test func savedWorkspacesQuarantinesUnsupportedVersion() throws {
    let dir = TempDir("ws-version")
    defer { dir.cleanup() }
    let file = dir.file("workspaces.json")
    try Data(#"{"version":2,"workspaces":[]}"#.utf8).write(to: file)
    guard case .corrupt(let path, let reason) = SavedWorkspacesStore.load(from: file, logsFolder: dir.file("logs")) else {
        Issue.record("expected corrupt")
        return
    }
    #expect(reason == "unsupported version 2")
    #expect(FileManager.default.fileExists(atPath: path))
    #expect(!FileManager.default.fileExists(atPath: file.path))
}

@Test func savedWorkspacesQuarantinesUnreadableFile() throws {
    let dir = TempDir("ws-unreadable")
    defer { dir.cleanup() }
    // A directory in the file's place cannot be read as data.
    let file = dir.file("workspaces.json")
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
    guard case .corrupt(let path, let reason) = SavedWorkspacesStore.load(from: file, logsFolder: dir.file("logs")) else {
        Issue.record("expected corrupt")
        return
    }
    #expect(reason.hasPrefix("unreadable"))
    #expect(path.contains("workspaces.json.bad-"))
    #expect(!FileManager.default.fileExists(atPath: file.path))
}

@Test func savedWorkspacesBrokenSymlinkIsNotMissing() throws {
    let dir = TempDir("ws-dangling")
    defer { dir.cleanup() }
    let file = dir.file("workspaces.json")
    #expect(symlink(dir.file("gone").path, file.path) == 0)
    guard case .corrupt(let path, _) = SavedWorkspacesStore.load(from: file, logsFolder: dir.file("logs")) else {
        Issue.record("expected corrupt")
        return
    }
    #expect(path.contains("workspaces.json.bad-"))
}

@Test func savedWorkspacesLogRefusesPlantedSymlink() throws {
    let dir = TempDir("ws-logsym")
    defer { dir.cleanup() }
    let logs = dir.file("logs")
    try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: false)
    let victim = dir.file("victim")
    try Data("keep".utf8).write(to: victim)
    #expect(symlink(victim.path, logs.appendingPathComponent("workspaces.log").path) == 0)
    let file = dir.file("workspaces.json")
    try Data("not json".utf8).write(to: file)
    guard case .corrupt = SavedWorkspacesStore.load(from: file, logsFolder: logs) else {
        Issue.record("expected corrupt")
        return
    }
    #expect(try String(contentsOf: victim, encoding: .utf8) == "keep")
}

// MARK: - sessionStorage restore script

/// A JSContext with just enough of `window` for the restore script: top, location.origin and a sessionStorage.
private func browserContext(origin: String, top: Bool = true, existing: [String: String] = [:]) throws -> JSContext {
    let context = try #require(JSContext())
    var thrown: String?
    context.exceptionHandler = { _, value in thrown = value?.toString() }
    let existingJSON = String(data: try JSONSerialization.data(withJSONObject: existing), encoding: .utf8)!
    context.evaluateScript("""
    var map = new Map(Object.entries(\(existingJSON)));
    var window = {
      location: { origin: \(String(data: try JSONSerialization.data(withJSONObject: [origin]), encoding: .utf8)!)[0] },
      sessionStorage: {
        getItem: function (k) { return map.has(k) ? map.get(k) : null; },
        setItem: function (k, v) { map.set(String(k), String(v)); }
      }
    };
    window.top = \(top ? "window" : "{}");
    """)
    #expect(thrown == nil)
    return context
}

private func storage(_ context: JSContext) -> [String: String] {
    let json = context.evaluateScript("JSON.stringify(Array.from(map.entries()))").toString() ?? "[]"
    let pairs = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [[String]] ?? []
    return Dictionary(uniqueKeysWithValues: pairs.map { ($0[0], $0[1]) })
}

/// Compiles `script` without running it, through `new Function`.
private func compiles(_ script: String, in context: JSContext) -> Bool {
    context.setObject(script, forKeyedSubscript: "__source" as NSString)
    return context.evaluateScript("(function () { try { new Function(__source); return true; } catch (e) { return false; } })()").toBool()
}

@Test func sessionStorageRestoreScriptIsValidJavaScript() throws {
    let script = SavedWorkspacesStore.sessionStorageRestoreScript(["a": "1"])
    let context = try #require(JSContext())
    #expect(compiles(script, in: context))
    // Without any window at all it still runs, swallowing the ReferenceError.
    var thrown: JSValue?
    context.exceptionHandler = { _, value in thrown = value }
    context.evaluateScript(script)
    #expect(thrown == nil)
}

@Test func sessionStorageRestoreScriptPopulatesTrickyValues() throws {
    let items = [
        "token": "abc",
        "quote\"key": "it's \"quoted\"\\",
        "html": "</script><script>alert(1)</script>",
        "lines": "a\nb\u{2028}c\u{2029}d",
        "unicode": "日本語 🎉",
        "__proto__": "not a prototype",
        "": "empty key",
    ]
    let context = try browserContext(origin: "https://example.com")
    var thrown: JSValue?
    context.exceptionHandler = { _, value in thrown = value }
    let script = SavedWorkspacesStore.sessionStorageRestoreScript(items)
    #expect(!script.contains("\u{2028}") && !script.contains("\u{2029}"))
    context.evaluateScript(script)
    #expect(thrown == nil)
    #expect(storage(context) == items)
}

@Test func sessionStorageRestoreScriptKeepsKeysThePageAlreadySet() throws {
    let context = try browserContext(origin: "https://example.com", existing: ["a": "page"])
    context.evaluateScript(SavedWorkspacesStore.sessionStorageRestoreScript(["a": "saved", "b": "saved"]))
    #expect(storage(context) == ["a": "page", "b": "saved"])
}

@Test func sessionStorageRestoreScriptChecksOriginAndFrame() throws {
    let items = ["a": "1"]
    let matching = try browserContext(origin: "https://example.com")
    matching.evaluateScript(SavedWorkspacesStore.sessionStorageRestoreScript(items, origin: "https://example.com"))
    #expect(storage(matching) == items)

    let other = try browserContext(origin: "https://evil.example")
    other.evaluateScript(SavedWorkspacesStore.sessionStorageRestoreScript(items, origin: "https://example.com"))
    #expect(storage(other).isEmpty)

    let iframe = try browserContext(origin: "https://example.com", top: false)
    iframe.evaluateScript(SavedWorkspacesStore.sessionStorageRestoreScript(items))
    #expect(storage(iframe).isEmpty)
}

@Test func sessionStorageRestoreScriptOriginCannotBreakOut() throws {
    let context = try browserContext(origin: "x")
    var thrown: JSValue?
    context.exceptionHandler = { _, value in thrown = value }
    let script = SavedWorkspacesStore.sessionStorageRestoreScript(["a": "1"], origin: "\"; map.set('pwned', '1'); \"")
    #expect(compiles(script, in: context))
    context.evaluateScript(script)
    #expect(thrown == nil)
    #expect(storage(context).isEmpty)
}

@Test func sessionStorageRestoreScriptWithNoItemsIsHarmless() throws {
    let context = try browserContext(origin: "https://example.com", existing: ["keep": "1"])
    context.evaluateScript(SavedWorkspacesStore.sessionStorageRestoreScript([:]))
    #expect(storage(context) == ["keep": "1"])
}
