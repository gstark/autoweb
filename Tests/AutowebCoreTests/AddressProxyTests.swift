import Foundation
import Testing
import AutowebCore

@Test func addressInfersSchemes() throws {
    #expect(try Address.url("example.com").absoluteString == "https://example.com")
    #expect(try Address.url("  example.com/a?b=1 ").absoluteString == "https://example.com/a?b=1")
    #expect(try Address.url("localhost:3000/x").absoluteString == "http://localhost:3000/x")
    #expect(try Address.url("app.localhost").absoluteString == "http://app.localhost")
    #expect(try Address.url("192.168.1.5:8080").absoluteString == "http://192.168.1.5:8080")
    #expect(try Address.url("[::1]:8080").absoluteString == "http://[::1]:8080")
    #expect(try Address.url("http://example.com").absoluteString == "http://example.com")
    #expect(try Address.url("about:blank").absoluteString == "about:blank")
    #expect(try Address.url("/tmp/page.html").absoluteString == "file:///tmp/page.html")
    #expect(try Address.url("user:pass@example.com").absoluteString == "https://user:pass@example.com")
    #expect(try Address.url("user:pass@example.com/a?b=1").absoluteString == "https://user:pass@example.com/a?b=1")
    #expect(try Address.url("user:pass@localhost:3000/x").absoluteString == "http://user:pass@localhost:3000/x")
    #expect(try Address.url("user:pass@[::1]:8080").absoluteString == "http://user:pass@[::1]:8080")
    #expect(try Address.url("mailto:alice@example.com").absoluteString == "mailto:alice@example.com")
}

@Test func addressRefusesUnsafeAndEmptyInput() {
    #expect(throws: Failure.self) { try Address.url("") }
    #expect(throws: Failure("javascript: URLs are not allowed; use eval")) { try Address.url("javascript:alert(1)") }
    #expect(throws: Failure.self) { try Address.url("JavaScript:alert(1)") }
    #expect(throws: Failure.self) { try Address.url("data:text/html,<script>") }
    #expect(throws: Failure.self) { try Address.url("data:text/plain,a@b.com") }
}

@Test func originsAndCookieDomains() {
    #expect(Address.webOrigin(scheme: "HTTPS", host: "Example.com", port: 443) == "https://example.com")
    #expect(Address.webOrigin(scheme: "http", host: "::1", port: 8080) == "http://[::1]:8080")
    #expect(Address.webOrigin(scheme: "", host: "x", port: nil) == nil)
    #expect(Address.cookieDomain(".www.x.com", matches: "x.com"))
    #expect(!Address.cookieDomain("dropbox.com", matches: "x.com"))
}

@Test func proxyParsesSupportedSchemes() throws {
    let socks = try ProxySpec.parse("socks5://127.0.0.1:1080")
    #expect(socks.kind == .socks5)
    #expect(socks.cefServerString == "socks5://127.0.0.1:1080")
    #expect(try ProxySpec.parse("socks5h://proxy.example:1080").kind == .socks5)
    #expect(try ProxySpec.parse("http://proxy.example:8080").cefServerString == "http://proxy.example:8080")
    #expect(try ProxySpec.parse("https://proxy.example:8443").cefServerString == "https://proxy.example:8443")
    #expect(try ProxySpec.parse("http://[::1]:3128").cefServerString == "http://[::1]:3128")
}

@Test func proxyCredentialsStayOutOfDescriptions() throws {
    let spec = try ProxySpec.parse("http://bob:s3cret@proxy.example:8080")
    #expect(spec.username == "bob")
    #expect(spec.password == "s3cret")
    #expect(spec.description == "http://bob@proxy.example:8080")
    #expect(!spec.cefServerString.contains("s3cret"))
    #expect(!spec.cefServerString.contains("bob"))
}

@Test func proxyErrorsNeverEchoTheInput() {
    let inputs = ["ftp://bob:pw-123@h:21", "http://bob:pw-123@h", "pw-123", "http://bob:pw-123@h:8080/path", "http://bob:pw-123@h:99999", "socks5://:pw-123@h:1080"]
    for input in inputs {
        do {
            _ = try ProxySpec.parse(input)
            Issue.record("accepted \(input)")
        } catch {
            #expect(!"\(error)".contains("pw-123"), "\(error)")
        }
    }
}

@Test func proxyValidateNeedsPasswordWithUsername() throws {
    let spec = try ProxySpec.parse("socks5://bob@h:1080")
    #expect(throws: Failure.self) { try spec.validate() }
    try spec.validate(complete: false)
}
