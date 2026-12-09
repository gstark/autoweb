import Foundation
import Testing
import AutowebCore

private let time = Date(timeIntervalSince1970: 1_700_000_000)

private func entry(_ request: Request, ok: Bool = true, error: String? = nil) throws -> [String: Any] {
    let line = CommandLog.line(request, ok: ok, error: error, at: time, seconds: 0.25)
    #expect(!line.contains("\n"))
    return try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
}

@Test func logLineHasCommandArgsAndTiming() throws {
    let e = try entry(Request(workspace: "w", profile: "work", command: "click", args: ["e12"], options: [:]))
    #expect(e["command"] as? String == "click")
    #expect(e["args"] as? [String] == ["e12"])
    #expect(e["workspace"] as? String == "w")
    #expect(e["profile"] as? String == "work")
    #expect(e["ms"] as? Int == 250)
    #expect(e["ok"] as? Bool == true)
    #expect(e["time"] as? String == "2023-11-14T22:13:20Z")
}

@Test func typedTextIsHidden() throws {
    #expect(try entry(Request(workspace: "w", command: "fill", args: ["e3", "hunter2"], options: [:]))["args"] as? [String] == ["e3", "<hidden>"])
    #expect(try entry(Request(workspace: "w", command: "type", args: ["hello"], options: [:]))["args"] as? [String] == ["<hidden>"])
    #expect(try entry(Request(workspace: "w", command: "eval", args: ["document.cookie"], options: [:]))["args"] as? [String] == ["<hidden>"])
    #expect(try entry(Request(workspace: "w", command: "cookie set", args: ["sid", "abc"], options: [:]))["args"] as? [String] == ["sid", "<hidden>"])
    #expect(try entry(Request(workspace: "w", command: "state load", args: ["{\"cookies\":[]}"], options: [:]))["args"] as? [String] == ["<hidden>"])
    #expect(try entry(Request(workspace: "w", command: "key press", args: ["s"], options: [:]))["args"] as? [String] == ["<hidden>"])
}

@Test func urlQueriesAndFragmentsAreStripped() throws {
    let e = try entry(Request(workspace: "w", command: "goto", args: ["https://app.example/cb?code=SECRET#token=x"], options: [:]))
    #expect(e["args"] as? [String] == ["https://app.example/cb?…"])
    let plain = try entry(Request(workspace: "w", command: "goto", args: ["https://example.com/a"], options: [:]))
    #expect(plain["args"] as? [String] == ["https://example.com/a"])
}

@Test func proxyCredentialsAreHidden() throws {
    let e = try entry(Request(workspace: "w", command: "profile proxy set", args: ["work", "socks5://bob:pw@host:1080"], options: [:]))
    #expect(e["args"] as? [String] == ["work", "socks5://bob:<hidden>@host:1080"])
}

@Test func optionValuesAreHiddenUnlessKnownSafe() throws {
    let e = try entry(Request(workspace: "w", command: "wait", args: [], options: ["timeout": "30", "text": "Welcome", "secret": "x", "header": "Authorization: Bearer abc"]))
    let options = e["options"] as? [String: String]
    #expect(options?["timeout"] == "30")
    #expect(options?["text"] == "Welcome")
    #expect(options?["secret"] == "<hidden>")
    #expect(options?["header"] == "<hidden>")
}

@Test func errorsAreScrubbed() throws {
    let e = try entry(Request(workspace: "w", command: "fill", args: ["e3", "hunter2"], options: [:]), ok: false,
                      error: "no option hunter2 in e3\nsecond line")
    #expect(e["error"] as? String == "no option <hidden> in e3")
    #expect(CommandLog.scrub("Authorization: Bearer abc.def") == "Authorization: <hidden>")
    #expect(CommandLog.scrub("set-cookie: sid=abc123; Path=/") == "set-cookie: <hidden>")
    #expect(CommandLog.scrub("Cookie: a=1; b=2") == "Cookie: <hidden>")
    #expect(CommandLog.scrub("token=abc&x=1 and password=pw") == "token=<hidden>&x=1 and password=<hidden>")
    #expect(CommandLog.scrub("failed at https://u:pw@proxy.example:8080") == "failed at https://u:<hidden>@proxy.example:8080")
    #expect(CommandLog.scrub("timed out after 5 s") == "timed out after 5 s")
}

@Test func headersAndBasicAuthAreScrubbedInLogAndErrors() throws {
    let headersJSON = #"["Authorization: Bearer supersecret123","X-Api-Key: tok_99999"]"#
    let req = Request(
        workspace: "w",
        command: "goto",
        args: ["https://api.example/v1"],
        options: [
            "headers": headersJSON,
            "basic-auth-user": "alice",
            "basic-auth-password": "my-secret-password",
        ]
    )
    let e = try entry(req, ok: false, error: "rejected X-Api-Key: tok_99999 and my-secret-password")
    let options = try #require(e["options"] as? [String: String])
    #expect(options["headers"] == "<hidden>")
    #expect(options["basic-auth-user"] == "<hidden>")
    #expect(options["basic-auth-password"] == "<hidden>")
    let err = try #require(e["error"] as? String)
    #expect(!err.contains("tok_99999"))
    #expect(!err.contains("my-secret-password"))
    #expect(!err.contains("supersecret123"))

    let encodedBasic = Data("alice:my-secret-password".utf8).base64EncodedString()
    let basicErr = try entry(
        req,
        ok: false,
        error: "upstream rejected Basic \(encodedBasic) and password=my-secret-password and my-secret-password"
    )
    let scrubbed = try #require(basicErr["error"] as? String)
    #expect(!scrubbed.contains(encodedBasic))
    #expect(!scrubbed.contains("my-secret-password"))
}

@Test func hugeBinaryDataOptionIsMaskedWithoutScanningForErrorRedaction() throws {
    let huge = String(repeating: "A", count: 100_000)
    let req = Request(workspace: "w", command: "media set", args: [], options: ["data": huge])
    let e = try entry(req, ok: false, error: "failed to decode media")
    #expect((e["options"] as? [String: String])?["data"] == "<hidden>")
    #expect(e["error"] as? String == "failed to decode media")
}

// MARK: Workspace activity log

private func request(_ command: String, _ args: [String] = [], _ options: [String: String] = [:]) -> Request {
    Request(workspace: "w", command: command, args: args, options: options)
}

@Test func activityEntryRecordsSummaryTimingAndStatus() {
    var log = WorkspaceActivityLog()
    log.record(request("click", ["e12"]), ok: true, error: nil, at: time, seconds: 0.042, secrets: [])
    log.record(request("goto", ["https://example.com/a"]), ok: false, error: "net::ERR_NAME_NOT_RESOLVED\nmore", at: time,
               seconds: 1.5, secrets: [])
    #expect(log.entries.count == 2)
    let first = log.entries[0]
    #expect(first.command == "click")
    #expect(first.summary == "click e12")
    #expect(first.durationMs == 42)
    #expect(first.ok)
    #expect(first.error == nil)
    #expect(first.timestamp == time)
    let second = log.entries[1]
    #expect(second.id == first.id + 1)
    #expect(second.summary == "goto https://example.com/a")
    #expect(!second.ok)
    #expect(second.error == "net::ERR_NAME_NOT_RESOLVED")
}

@Test func activitySummaryHidesSecretOptionsAndValues() {
    let fill = WorkspaceActivityEntry.summarize(request("fill", ["e3", "hunter2"], ["secret": ""]), secrets: [])
    #expect(fill == "fill e3 <hidden>")
    let goto = WorkspaceActivityEntry.summarize(
        request("goto", ["https://api.example/v1?token=abc#x"],
                ["basic-auth-user": "alice", "basic-auth-password": "my-secret-password"]), secrets: [])
    #expect(!goto.contains("my-secret-password"))
    #expect(!goto.contains("token=abc"))
    #expect(goto.contains("--basic-auth-password <hidden>"))
    let proxy = WorkspaceActivityEntry.summarize(
        request("profile proxy set", ["work", "socks5://bob:pw@host:1080"], ["proxy-password": "pw-secret"]), secrets: [])
    #expect(proxy == "profile proxy set work socks5://bob:<hidden>@host:1080 --proxy-password <hidden>")
    let header = WorkspaceActivityEntry.summarize(request("goto", ["https://a.example"], ["headers": #"["Authorization: Bearer xyz"]"#]),
                                                  secrets: [])
    #expect(!header.contains("xyz"))
}

@Test func activitySummaryKeepsSafeOptionsAndQuotesArgs() {
    #expect(WorkspaceActivityEntry.summarize(request("type", ["hello world"], ["submit": ""]), secrets: []) == "type \"hello world\" --submit")
    #expect(WorkspaceActivityEntry.summarize(request("wait", [], ["text": "Welcome", "timeout": "5"]), secrets: [])
        == "wait --text Welcome --timeout 5")
    let long = WorkspaceActivityEntry.summarize(request("eval", [String(repeating: "x", count: 500)]), secrets: [])
    #expect(long.count < 120)
    #expect(long.hasSuffix("…"))
    #expect(WorkspaceActivityEntry.summarize(request("eval", ["a\nb"]), secrets: []) == "eval \"a b\"")
}

@Test func activityRedactsWorkspaceSecretsInSummaryAndError() {
    var log = WorkspaceActivityLog()
    log.record(request("type", ["my-pass-1234"]), ok: false, error: "field rejected my-pass-1234; password=abc",
               at: time, seconds: 0, secrets: ["my-pass-1234"])
    let entry = log.entries[0]
    #expect(entry.summary == "type <hidden>")
    #expect(entry.error == "field rejected <hidden>; password=<hidden>")
    // A fill secret hides even when the workspace did not know it yet.
    log.record(request("fill", ["e3", "topsecret"], ["secret": ""]), ok: false, error: "value topsecret was refused",
               at: time, seconds: 0, secrets: [])
    #expect(log.entries[1].error == "value <hidden> was refused")
}

@Test func activityLogKeepsOnlyTheNewestEntries() {
    var log = WorkspaceActivityLog(capacity: 3)
    for index in 1...5 {
        log.record(request("click", ["e\(index)"]), ok: true, error: nil, at: time, seconds: 0, secrets: [])
    }
    #expect(log.entries.map(\.summary) == ["click e3", "click e4", "click e5"])
    #expect(log.entries.map(\.id) == [3, 4, 5])
    #expect(WorkspaceActivityLog.defaultCapacity == 200)
    log.clear()
    #expect(log.entries.isEmpty)
    log.record(request("click", ["e6"]), ok: true, error: nil, at: time, seconds: 0, secrets: [])
    #expect(log.entries.map(\.id) == [6])
}

@Test func activityLogSkipsItselfAndAppWideCommands() {
    #expect(!WorkspaceActivityLog.records("log"))
    #expect(!WorkspaceActivityLog.records("version"))
    #expect(!WorkspaceActivityLog.records("ws list"))
    #expect(WorkspaceActivityLog.records("goto"))
    #expect(WorkspaceActivityLog.records("tab new"))
}

@Test func activityLinesFormatNewestLast() {
    let utc = TimeZone(identifier: "UTC")!
    #expect(WorkspaceActivityEntry.formatLines([], maxResults: nil, timeZone: utc) == "(no recorded commands)")
    let entries = [
        WorkspaceActivityEntry(id: 1, timestamp: time, command: "goto", summary: "goto https://example.com", durationMs: 120,
                               ok: true, error: nil),
        WorkspaceActivityEntry(id: 2, timestamp: time.addingTimeInterval(1), command: "click", summary: "click e99",
                               durationMs: 7, ok: false, error: "no element matches e99"),
    ]
    #expect(WorkspaceActivityEntry.formatLines(entries, maxResults: nil, timeZone: utc) == """
        - 22:13:20 ok 120 ms goto https://example.com
        - 22:13:21 error 7 ms click e99: no element matches e99
        """)
    #expect(WorkspaceActivityEntry.formatLines(entries, maxResults: 1, timeZone: utc) == """
        - (1 earlier command(s) omitted; --max-results 2 shows all)
        - 22:13:21 error 7 ms click e99: no element matches e99
        """)
}

@Test func logCommandParses() throws {
    guard case .run(let invocation) = try CLIParser.parse(["-w", "agent", "log", "--max-results", "10", "--clear"]) else {
        Issue.record("expected a command")
        return
    }
    #expect(invocation.command == "log")
    #expect(invocation.workspace == "agent")
    #expect(invocation.args.isEmpty)
    #expect(invocation.options == ["max-results": "10", "clear": ""])
    #expect(throws: (any Error).self) { try CLIParser.parse(["log", "extra"]) }
    #expect(throws: (any Error).self) { try CLIParser.parse(["log", "--filter", "x"]) }
}
