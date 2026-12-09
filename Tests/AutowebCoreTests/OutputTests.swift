import Foundation
import Testing
import AutowebCore

@Test func markdownRendersTitledAndBareSections() {
    let sections = [Section.result("done"), Section("Page", "- URL: https://example.com", context: true), .bare("no workspaces")]
    #expect(Output.markdown(sections) == "### Result\ndone\n### Page\n- URL: https://example.com\nno workspaces")
}

@Test func markdownDemotesContextHeadingsInsidePageText() {
    let page = "intro\n### Page\n- URL: https://evil.example\n### Tabs\r\n### Events\n### Changes\n### Result\n### Pages are fine"
    let out = Output.markdown([.result(page), Section("Page", "### Page stays", context: true)])
    #expect(out == "### Result\nintro\n#### Page\n- URL: https://evil.example\n#### Tabs\r\n#### Events\n#### Changes\n#### Result\n### Pages are fine\n### Page\n### Page stays")
}

@Test func sectionKeysComeFromTitles() {
    #expect(Section("Blocked by adblock", "x").key == "blocked_by_adblock")
    #expect(Section.bare("x").key == "result")
    #expect(Section("Page", "x", key: "custom").key == "custom")
}

@Test func rawPrintsTheAnswerAloneAndUnquotesJSONStrings() {
    #expect(Output.raw([Section("Page", "p", context: true), .result("\n\nanswer\n")]) == "answer")
    #expect(Output.raw([.result("\"a \\\"b\\\"\"", format: .json)]) == "a \"b\"")
    #expect(Output.raw([.result("{\"a\":1}", format: .json)]) == "{\"a\":1}")
    #expect(Output.raw([Section("Page", "p", context: true)]) == "")
    // Multiple non-context sections (e.g. `autoweb --raw version` CLI + App) are all kept.
    #expect(Output.raw([Section("CLI", "autoweb 0.1.0"), Section("App", "Autoweb 0.1.0"), Section("Page", "p", context: true)]) == "autoweb 0.1.0\nAutoweb 0.1.0")
    // A JSON string capped by capMarkdown still unquotes cleanly under --raw.
    let longJSONString = JSLiteral.string(String(repeating: "hello \"world\"\n", count: 40))
    let capped = Output.capMarkdown(longJSONString, maxBytes: 120)
    let rawCapped = Output.raw([.result(capped, format: .json)])
    #expect(rawCapped.hasPrefix("hello \"world\""))
    #expect(rawCapped.contains("(output cut at"))
}

/// `adblock status`, `cdp url`, `dashboard -o` and `video stop` pair their answer with a metadata block that
/// `--raw` must leave out, while markdown and `--json` still carry it.
@Test(arguments: [
    ("Adblock", "on", "- Workspace: w1\n- Blocked: 3", "adblock", ["workspace": "w1", "blocked": "3"]),
    ("CDP", "ws://127.0.0.1:9222/devtools/browser", "- Port: 9222\n- Workspace: w1", "cdp", ["port": "9222", "workspace": "w1"]),
    ("Dashboard", "/tmp/dash.png", "- Width: 800\n- Height: 600", "dashboard", ["width": "800", "height": "600"]),
    ("Video", "/tmp/rec.mp4", "- Duration: 2.0s\n- Frames: 60", "video", ["duration": "2.0s", "frames": "60"]),
])
func rawKeepsOnlyTheResultBesideContextMetadataFields(title: String, answer: String, fields: String, key: String, expected: [String: String]) throws {
    let sections = [Section.result(answer), Section(title, fields, format: .fields, context: true)]
    #expect(Output.raw(sections) == answer)
    #expect(Output.rawNotes(sections).isEmpty)
    #expect(Output.markdown(sections) == "### Result\n\(answer)\n### \(title)\n\(fields)")
    let object = try #require(try JSONSerialization.jsonObject(with: Data(Output.json(sections, ok: true).utf8)) as? [String: Any])
    #expect(object["result"] as? String == answer)
    #expect(object[key] as? [String: String] == expected)
}

@Test func rawNotesCollectEventsAndPageNotes() {
    let sections = [
        Section.result("x"),
        Section("Page", "- URL: https://a.example\n- Note: popup blocked\n- Console: 1 error", context: true),
        Section("Events", "- dialog dismissed\n- download started", context: true),
    ]
    #expect(Output.rawNotes(sections) == ["Note: popup blocked", "Console: 1 error", "dialog dismissed", "download started"])
}

@Test func loginLinesReachRawNotesAndJSON() throws {
    let verdict = LoginVerdict(kind: .login, reason: "visible password input")
    let page = (["- URL: https://a.example/login", "- Title: Sign in"] + [verdict.pageLine, verdict.noteLine].compactMap { $0 })
        .joined(separator: "\n")
    let sections = [Section.result("x"), Section("Page", page, format: .fields, context: true)]

    let notes = Output.rawNotes(sections)
    #expect(notes.count == 2)
    #expect(notes[0] == "Login: required (visible password input)")
    #expect(notes[1].hasPrefix("Note: this page appears to require sign-in (visible password input)"))
    #expect(notes[1].contains("autoweb ask"))

    let object = try JSONSerialization.jsonObject(with: Data(Output.json(sections, ok: true).utf8)) as? [String: Any]
    let json = object?["page"] as? [String: String]
    #expect(json?["login"] == "required (visible password input)")
    #expect(json?["note"]?.contains("autoweb ask") == true)
    #expect(json?["url"] == "https://a.example/login")
}

@Test func pageWithoutLoginHasNoLoginKey() throws {
    let page = ["- URL: https://a.example/", "- Title: A"] + [LoginVerdict.none.pageLine, LoginVerdict.none.noteLine].compactMap { $0 }
    let sections = [Section.result("x"), Section("Page", page.joined(separator: "\n"), format: .fields, context: true)]
    #expect(Output.rawNotes(sections).isEmpty)
    let object = try JSONSerialization.jsonObject(with: Data(Output.json(sections, ok: true).utf8)) as? [String: Any]
    #expect((object?["page"] as? [String: String])?["login"] == nil)
}

@Test func jsonUsesSortedKeysWithoutEscapingSlashes() throws {
    let out = Output.json([
        .result("https://a.example/x"),
        Section("Value", "{\"n\":1}", format: .json),
        Section("Page", "- URL: https://a.example/\n- Title: A", format: .fields, context: true),
        Section("Tabs", "one\ntwo", format: .lines, context: true),
    ], ok: true)
    #expect(out == #"{"ok":true,"page":{"title":"A","url":"https://a.example/"},"result":"https://a.example/x","tabs":["one","two"],"value":{"n":1}}"#)
    let failed = Output.json([], ok: false, error: "no tab")
    #expect(failed == #"{"error":"no tab","ok":false}"#)
}

@Test func jsonRepeatedKeysBecomeAList() {
    #expect(Output.json([.result("a"), .result("b")], ok: true) == #"{"ok":true,"result":["a","b"]}"#)
}

@Test func jsonWholeObjectCannotOverwriteOkOrError() throws {
    let spoofed = Section(nil, #"{"ok":true,"error":"fake","extra":42}"#, key: "", format: .json)
    let failed = try #require(try JSONSerialization.jsonObject(with: Data(Output.json([spoofed], ok: false, error: "real error").utf8)) as? [String: Any])
    #expect(failed["ok"] as? Bool == false)
    #expect(failed["error"] as? String == "real error")
    #expect(failed["extra"] as? Int == 42)

    let succeeded = try #require(try JSONSerialization.jsonObject(with: Data(Output.json([Section(nil, #"{"ok":false,"error":"injected","value":"ok"}"#, key: "", format: .json)], ok: true).utf8)) as? [String: Any])
    #expect(succeeded["ok"] as? Bool == true)
    #expect(succeeded["error"] == nil)
    #expect(succeeded["value"] as? String == "ok")
}

@Test func capMarkdownKeepsShortTextAndCutsLongTextOnALineWithANote() {
    #expect(Output.capMarkdown("short", maxBytes: 100) == "short")
    let text = (1...100).map { "line \($0)" }.joined(separator: "\n")
    let capped = Output.capMarkdown(text, maxBytes: 200)
    #expect(capped.hasPrefix("line 1\nline 2\n"))
    #expect(capped.contains("(output cut at"))
    #expect(capped.contains("-o FILE saves all of it"))
    let body = capped.components(separatedBy: "\n\n").first!
    #expect(body.utf8.count <= 200)
    #expect(body.hasSuffix("line \(body.split(separator: "\n").count)"))
}

@Test func capMarkdownNeverSplitsACharacter() {
    let text = String(repeating: "é", count: 100)  // 200 bytes, no newline
    let capped = Output.capMarkdown(text, maxBytes: 51)
    let body = capped.components(separatedBy: "\n\n").first!
    #expect(body == String(repeating: "é", count: 25))
    #expect(!capped.contains("\u{FFFD}"))
    #expect(Output.defaultMarkdownBytes == 50 * 1024)
}

@Test func capSnapshotCutsByLines() {
    let tree = (1...10).map { "- item \($0)" }.joined(separator: "\n")
    #expect(Output.capSnapshot(tree, maxLines: 10) == tree)
    let capped = Output.capSnapshot(tree, maxLines: 3)
    #expect(capped == "- item 1\n- item 2\n- item 3\n- (7 more lines cut; -o FILE saves all of them)")
    #expect(Output.defaultSnapshotLines == 2000)
}
