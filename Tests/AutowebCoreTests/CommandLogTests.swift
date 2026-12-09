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
