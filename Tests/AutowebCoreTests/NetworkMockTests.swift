import Testing
import AutowebCore

@Test func networkMockPlainPatternMatchesAsSubstring() {
    let mock = NetworkMock(pattern: "/api/users")
    #expect(mock.matches("https://app.example/api/users"))
    #expect(mock.matches("https://app.example/api/users?page=2"))
    #expect(mock.matches("http://other.example/v1/api/users/7"))
    #expect(!mock.matches("https://app.example/api/user"))
    // A dot is a dot, not a regex wildcard.
    #expect(NetworkMock(pattern: "a.js").matches("https://x.example/a.js"))
    #expect(!NetworkMock(pattern: "a.js").matches("https://x.example/abjs"))
}

@Test func networkMockGlobWithSchemeMatchesTheWholeURL() {
    let mock = NetworkMock(pattern: "https://api.example/*")
    #expect(mock.matches("https://api.example/"))
    #expect(mock.matches("https://api.example/v1/items?x=1"))
    #expect(!mock.matches("http://api.example/v1"))
    #expect(!mock.matches("https://cdn.example/https://api.example/v1"))

    let exact = NetworkMock(pattern: "https://api.example/v?/items")
    #expect(exact.matches("https://api.example/v2/items"))
    #expect(!exact.matches("https://api.example/v2/items/7"))
    #expect(!exact.matches("https://api.example/v10/items"))
}

@Test func networkMockGlobWithLeadingStarMatchesTheEnd() {
    let mock = NetworkMock(pattern: "*.png")
    #expect(mock.matches("https://x.example/logo.png"))
    #expect(!mock.matches("https://x.example/logo.png?v=2"))
    #expect(!mock.matches("https://x.example/logo.pngx"))
    #expect(!mock.matches("https://x.example/logoXpng"))
}

@Test func networkMockOtherGlobsMatchAnywhere() {
    let mock = NetworkMock(pattern: "api/v?/")
    #expect(mock.matches("https://x.example/api/v2/users"))
    #expect(mock.matches("https://x.example/api/v3/"))
    #expect(!mock.matches("https://x.example/api/v22/users"))

    let trailing = NetworkMock(pattern: "/static/*")
    #expect(trailing.matches("https://x.example/static/app.js"))
    #expect(trailing.matches("https://x.example/a/static/b"))
    #expect(!trailing.matches("https://x.example/stat/app.js"))

    // Regex characters in a glob stay literal.
    let literal = NetworkMock(pattern: "q=(a+b)*")
    #expect(literal.matches("https://x.example/?q=(a+b)c"))
    #expect(!literal.matches("https://x.example/?q=aab"))
}

@Test func networkMockStage() {
    let header = NetworkMock.Header(name: "X-Test", value: "1")
    #expect(!NetworkMock(pattern: "a", body: "hi").isResponseStage)
    #expect(!NetworkMock(pattern: "a", status: 404).isResponseStage)
    #expect(!NetworkMock(pattern: "a", contentType: "text/html").isResponseStage)
    #expect(!NetworkMock(pattern: "a", body: "hi", headers: [header]).isResponseStage)
    #expect(NetworkMock(pattern: "a", headers: [header]).isResponseStage)
    #expect(NetworkMock(pattern: "a", removeHeaders: ["content-security-policy"]).isResponseStage)
    #expect(NetworkMock(pattern: "a", status: 500, removeHeaders: ["x"]).isResponseStage)
    // A mock with nothing to change answers 200 with an empty body.
    #expect(!NetworkMock(pattern: "a").isResponseStage)
}

@Test func networkMockSummary() {
    let header = NetworkMock.Header(name: "X-Test", value: "1")
    #expect(NetworkMock(pattern: "/api").summary == "- /api => 200")
    #expect(NetworkMock(pattern: "/api", status: 404, body: "nope", contentType: "text/plain", headers: [header]).summary
        == "- /api => 404, text/plain, 4 bytes, +1 header(s)")
    #expect(NetworkMock(pattern: "*.js", headers: [header, header]).summary == "- *.js [response] => +2 header(s)")
    #expect(NetworkMock(pattern: "*.js", status: 201, removeHeaders: ["a", "b"]).summary
        == "- *.js [response] => status 201, remove a, b")
    #expect(NetworkMock(pattern: "x", body: "héllo").summary == "- x => 200, 6 bytes")
}

@Test func networkMockEquality() {
    let header = NetworkMock.Header(name: "X", value: "1")
    #expect(NetworkMock(pattern: "*.js", headers: [header]) == NetworkMock(pattern: "*.js", headers: [header]))
    #expect(NetworkMock(pattern: "*.js") != NetworkMock(pattern: "*.css"))
    #expect(NetworkMock(pattern: "a", status: 200) != NetworkMock(pattern: "a", status: 201))
    #expect(NetworkMock(pattern: "a", removeHeaders: ["x"]) != NetworkMock(pattern: "a", removeHeaders: ["y"]))
}
