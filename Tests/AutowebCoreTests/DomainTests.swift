import Foundation
import Testing
import AutowebCore

@Test func domainNormalizesHostsAndDetectsIPAddresses() {
    #expect(Domain.normalizeHost("APP.GitHub.COM...") == "app.github.com")
    #expect(Domain.normalizeHost("[::1]") == "::1")
    #expect(Domain.normalizeHost("[2001:DB8::1].") == "2001:db8::1")

    #expect(Domain.isIPAddress("192.168.1.5"))
    #expect(Domain.isIPAddress("127.0.0.1"))
    #expect(Domain.isIPAddress("::1"))
    #expect(Domain.isIPAddress("[::1]"))
    #expect(Domain.isIPAddress("fe80::1%en0"))
    #expect(!Domain.isIPAddress("example.com"))
    #expect(!Domain.isIPAddress("localhost"))
    #expect(!Domain.isIPAddress(""))
    #expect(!Domain.isIPAddress("999.999.999.999"))
}

@Test func domainHostMatchesEnforcesDotBoundaries() {
    #expect(Domain.hostMatches("example.com", domain: "example.com"))
    #expect(Domain.hostMatches("sub.example.com", domain: "example.com"))
    #expect(Domain.hostMatches("SUB.EXAMPLE.COM.", domain: ".example.com"))
    #expect(!Domain.hostMatches("notexample.com", domain: "example.com"))
    #expect(!Domain.hostMatches("example.com.evil.net", domain: "example.com"))
    #expect(!Domain.hostMatches("", domain: "example.com"))
    #expect(!Domain.hostMatches("example.com", domain: ""))
}

@Test func domainRegistrableDomainUsesAuthoritativeMultiLabelPSL() {
    let cases: [(String, String)] = [
        ("news.bbc.co.uk", "bbc.co.uk"),
        ("bucket.s3.amazonaws.com", "bucket.s3.amazonaws.com"),
        ("sub.bucket.s3.amazonaws.com", "bucket.s3.amazonaws.com"),
        ("app.up.railway.app", "app.up.railway.app"),
        ("cdn.global.ssl.fastly.net", "cdn.global.ssl.fastly.net"),
        ("shop.myshopify.com", "shop.myshopify.com"),
        ("APP.GitHub.COM.", "github.com"),
        ("localhost", "localhost"),
        ("dev.localhost", "dev.localhost"),
        ("192.168.1.5", "192.168.1.5"),
        ("[::1]", "::1"),
        ("intranet", "intranet"),
    ]
    for (host, expected) in cases {
        #expect(Domain.registrableDomain(of: host) == expected, "\(host)")
    }
}
