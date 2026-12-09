import Foundation
import JavaScriptCore
import Testing
import AutowebCore

private func item(_ title: String, _ urls: [String], username: String = "", vault: String = "Personal") -> OnePasswordItem {
    OnePasswordItem(id: title.lowercased(), title: title, vault: vault, username: username, urls: urls)
}

// MARK: Parsing

@Test func onePasswordParsesItemList() throws {
    let json = """
    [
      {"id": "abc123", "title": "GitHub", "version": 4,
       "vault": {"id": "v1", "name": "Personal", "content_version": 30},
       "category": "LOGIN", "last_edited_by": "U1", "created_at": "2024-01-02T03:04:05Z",
       "updated_at": "2024-05-06T07:08:09Z", "additional_information": "octocat",
       "urls": [{"label": "website", "href": "https://gist.github.com"},
                {"label": "website", "primary": true, "href": "https://github.com/login"}]},
      {"id": "def456", "title": "No URLs", "vault": {"id": "v2", "name": "Work"}, "category": "LOGIN"}
    ]
    """
    let items = try OnePasswordParser.parseItemList(Data(json.utf8))
    #expect(items == [
        OnePasswordItem(id: "abc123", title: "GitHub", vault: "Personal", username: "octocat",
                        urls: ["https://github.com/login", "https://gist.github.com"]),
        OnePasswordItem(id: "def456", title: "No URLs", vault: "Work", username: "", urls: []),
    ])
    #expect(try OnePasswordParser.parseItemList(Data("[]".utf8)).isEmpty)
    #expect(throws: Failure.self) { try OnePasswordParser.parseItemList(Data("not json".utf8)) }
    #expect(throws: Failure.self) { try OnePasswordParser.parseItemList(Data(#"{"id": "x"}"#.utf8)) }
}

@Test func onePasswordParsesFullItemSecrets() throws {
    let json = """
    {"id": "abc123", "title": "GitHub", "vault": {"id": "v1", "name": "Personal"}, "category": "LOGIN",
     "fields": [
       {"id": "notesPlain", "type": "STRING", "purpose": "NOTES", "label": "notesPlain", "reference": "op://x"},
       {"id": "username", "type": "STRING", "purpose": "USERNAME", "label": "username", "value": "octocat"},
       {"id": "password", "type": "CONCEALED", "purpose": "PASSWORD", "label": "password", "value": "hunter2",
        "password_details": {"strength": "TERRIBLE"}},
       {"id": "TOTP_abc", "section": {"id": "add more"}, "type": "OTP", "label": "one-time password",
        "value": "otpauth://totp/GitHub:octocat?secret=JBSWY3DPEHPK3PXP", "totp": "123456"}
     ]}
    """
    let secret = try OnePasswordParser.parseItemSecrets(Data(json.utf8))
    #expect(secret == OnePasswordSecret(username: "octocat", password: "hunter2", otp: "123456"))
}

@Test func onePasswordParsesFieldsArrayAndSingleField() throws {
    let array = """
    [{"id": "username", "type": "STRING", "purpose": "USERNAME", "label": "username", "value": "me@example.com"},
     {"id": "password", "type": "CONCEALED", "purpose": "PASSWORD", "label": "password", "value": "s3cret"}]
    """
    #expect(try OnePasswordParser.parseItemSecrets(Data(array.utf8))
        == OnePasswordSecret(username: "me@example.com", password: "s3cret", otp: nil))

    // A field without `purpose` is found by its label; an OTP without `totp` falls back to its URI.
    let labeled = """
    [{"id": "a", "type": "STRING", "label": "Username", "value": "bob"},
     {"id": "b", "type": "CONCEALED", "label": "Password", "value": "pw"},
     {"id": "c", "type": "OTP", "label": "one-time password", "value": "otpauth://totp/x?secret=ABC"}]
    """
    #expect(try OnePasswordParser.parseItemSecrets(Data(labeled.utf8))
        == OnePasswordSecret(username: "bob", password: "pw", otp: "otpauth://totp/x?secret=ABC"))

    let single = #"{"id": "password", "type": "CONCEALED", "purpose": "PASSWORD", "label": "password", "value": "only"}"#
    #expect(try OnePasswordParser.parseItemSecrets(Data(single.utf8))
        == OnePasswordSecret(username: "", password: "only", otp: nil))
}

@Test func onePasswordRefusesItemsWithoutPassword() {
    let noPassword = #"[{"id": "username", "purpose": "USERNAME", "label": "username", "value": "me"}]"#
    #expect(throws: Failure("the 1Password item has no password")) {
        try OnePasswordParser.parseItemSecrets(Data(noPassword.utf8))
    }
    #expect(throws: Failure.self) { try OnePasswordParser.parseItemSecrets(Data("garbage".utf8)) }
    #expect(throws: Failure.self) { try OnePasswordParser.parseItemSecrets(Data(#"{"id": "x"}"#.utf8)) }
}

@Test func onePasswordSecretNeverPrintsSecrets() throws {
    let secret = OnePasswordSecret(username: "octocat", password: "hunter2", otp: "123456")
    let texts = [
        secret.description, secret.debugDescription, "\(secret)", String(describing: secret),
        String(reflecting: secret), { var out = ""; dump(secret, to: &out); return out }(),
    ]
    for text in texts {
        #expect(!text.contains("hunter2"))
        #expect(!text.contains("123456"))
        #expect(text.contains("octocat"))
        #expect(text.contains("<hidden>"))
    }
    #expect(!"\(OnePasswordSecret(username: "u", password: "p", otp: nil))".contains("otp: <hidden>"))

    // Codable keeps the real values: the secret must cross the wire to fill the form.
    let decoded = try JSONDecoder().decode(OnePasswordSecret.self, from: JSONEncoder().encode(secret))
    #expect(decoded == secret)
}

// MARK: Registrable domains

@Test func onePasswordRegistrableDomains() {
    let cases: [(String, String)] = [
        ("github.com", "github.com"),
        ("app.github.com", "github.com"),
        ("a.b.c.example.com", "example.com"),
        ("news.bbc.co.uk", "bbc.co.uk"),
        ("bbc.co.uk", "bbc.co.uk"),
        ("shop.example.com.au", "example.com.au"),
        ("www.example.co.jp", "example.co.jp"),
        ("x.y.example.co.nz", "example.co.nz"),
        ("store.example.com.br", "example.com.br"),
        ("alice.github.io", "alice.github.io"),
        ("docs.alice.github.io", "alice.github.io"),
        ("my-app.pages.dev", "my-app.pages.dev"),
        ("preview.my-app.vercel.app", "my-app.vercel.app"),
        ("site.netlify.app", "site.netlify.app"),
        ("app.herokuapp.com", "app.herokuapp.com"),
        ("d111.cloudfront.net", "d111.cloudfront.net"),
        ("bucket.s3.amazonaws.com", "bucket.s3.amazonaws.com"),
        ("ec2-1-2-3-4.amazonaws.com", "ec2-1-2-3-4.amazonaws.com"),
        ("app.azurewebsites.net", "app.azurewebsites.net"),
        ("APP.GitHub.COM.", "github.com"),
        ("localhost", "localhost"),
        ("app.localhost", "app.localhost"),
        ("192.168.1.5", "192.168.1.5"),
        ("::1", "::1"),
        ("[::1]", "::1"),
        ("intranet", "intranet"),
        ("co.uk", "co.uk"),
    ]
    for (host, expected) in cases {
        #expect(OnePasswordMatcher.registrableDomain(of: host) == expected, "\(host)")
    }
}

@Test func onePasswordEquivalentDomains() {
    #expect(OnePasswordMatcher.areEquivalent("google.com", "youtube.com"))
    #expect(OnePasswordMatcher.areEquivalent("accounts.google.com", "www.youtube.com"))
    #expect(OnePasswordMatcher.areEquivalent("mail.gmail.com", "google.com"))
    #expect(OnePasswordMatcher.areEquivalent("amazon.com", "audible.com"))
    #expect(OnePasswordMatcher.areEquivalent("www.amazon.co.uk", "imdb.com"))
    #expect(OnePasswordMatcher.areEquivalent("apple.com", "icloud.com"))
    #expect(OnePasswordMatcher.areEquivalent("login.live.com", "office.com"))
    #expect(OnePasswordMatcher.areEquivalent("microsoft.com", "outlook.com"))
    #expect(OnePasswordMatcher.areEquivalent("meta.com", "facebook.com"))
    #expect(OnePasswordMatcher.areEquivalent("instagram.com", "threads.net"))
    #expect(OnePasswordMatcher.areEquivalent("x.com", "twitter.com"))
    #expect(OnePasswordMatcher.areEquivalent("paypal.com", "venmo.com"))
    #expect(OnePasswordMatcher.areEquivalent("bitbucket.org", "id.atlassian.com"))
    #expect(OnePasswordMatcher.areEquivalent("stackoverflow.com", "superuser.com"))
    #expect(OnePasswordMatcher.areEquivalent("reddit.com", "redd.it"))

    #expect(!OnePasswordMatcher.areEquivalent("google.com", "apple.com"))
    #expect(!OnePasswordMatcher.areEquivalent("example.com", "example.org"))
    #expect(!OnePasswordMatcher.areEquivalent("google.com", "google.com.evil.example"))
}

// MARK: Ranking

@Test func onePasswordRanksEachKindOfMatch() {
    let page = "https://app.github.com/login?return=/"
    #expect(OnePasswordMatcher.rank(item: item("a", ["https://app.github.com/"]), forPageURL: page) == .exactHost)
    #expect(OnePasswordMatcher.rank(item: item("b", ["https://github.com"]), forPageURL: page) == .subdomain)
    #expect(OnePasswordMatcher.rank(item: item("c", ["https://gist.github.com"]), forPageURL: page) == .sameSite)
    #expect(OnePasswordMatcher.rank(item: item("d", ["https://github.dev"]), forPageURL: page) == .equivalentDomain)
    #expect(OnePasswordMatcher.rank(item: item("e", ["https://gitlab.com"]), forPageURL: page) == OnePasswordMatchRank.none)
    #expect(OnePasswordMatcher.rank(item: item("f", []), forPageURL: page) == OnePasswordMatchRank.none)

    // A deeper item host does not match a shallower page host as a subdomain, only as the same site.
    #expect(OnePasswordMatcher.rank(item: item("g", ["https://app.github.com"]), forPageURL: "https://github.com")
        == .sameSite)
    // `www.` is the same host.
    #expect(OnePasswordMatcher.rank(item: item("h", ["www.github.com"]), forPageURL: "https://github.com/x")
        == .exactHost)
    // Two customers of one hosting platform are not the same site.
    #expect(OnePasswordMatcher.rank(item: item("i", ["https://bob.github.io"]), forPageURL: "https://alice.github.io")
        == OnePasswordMatchRank.none)
    // A suffix that is not on a label boundary does not match.
    #expect(OnePasswordMatcher.rank(item: item("j", ["x.com"]), forPageURL: "https://dropbox.com")
        == OnePasswordMatchRank.none)
    // A blank page has no host.
    #expect(OnePasswordMatcher.rank(item: item("k", ["github.com"]), forPageURL: "about:blank")
        == OnePasswordMatchRank.none)
}

@Test func onePasswordRanksOrderAndUseTheBestURL() {
    #expect(OnePasswordMatchRank.exactHost > .subdomain)
    #expect(OnePasswordMatchRank.subdomain > .sameSite)
    #expect(OnePasswordMatchRank.sameSite > .equivalentDomain)
    #expect(OnePasswordMatchRank.equivalentDomain > OnePasswordMatchRank.none)
    let many = item("many", ["https://youtube.com", "https://example.com", "accounts.google.com"])
    #expect(OnePasswordMatcher.rank(item: many, forPageURL: "https://accounts.google.com/signin") == .exactHost)
    #expect(OnePasswordMatcher.rank(item: many, forPageURL: "https://mail.google.com") == .sameSite)
}

@Test func onePasswordHandlesBareHostnamesAndOddURLs() {
    let page = "https://github.com/login"
    #expect(OnePasswordMatcher.rank(item: item("a", ["github.com"]), forPageURL: page) == .exactHost)
    #expect(OnePasswordMatcher.rank(item: item("b", ["github.com/login"]), forPageURL: page) == .exactHost)
    #expect(OnePasswordMatcher.rank(item: item("c", ["  GitHub.com  "]), forPageURL: page) == .exactHost)
    #expect(OnePasswordMatcher.rank(item: item("d", ["http://github.com:8080/x"]), forPageURL: page) == .exactHost)
    #expect(OnePasswordMatcher.rank(item: item("e", ["", "not a url ::"]), forPageURL: page)
        == OnePasswordMatchRank.none)
    #expect(OnePasswordMatcher.rank(item: item("f", ["github.com"]), forPageURL: "github.com") == .exactHost)
    #expect(OnePasswordMatcher.rank(item: item("g", ["http://localhost:3000"]), forPageURL: "http://localhost:4000/")
        == .exactHost)
    #expect(OnePasswordMatcher.rank(item: item("h", ["http://192.168.1.5"]), forPageURL: "http://192.168.1.5/x")
        == .exactHost)
    #expect(OnePasswordMatcher.rank(item: item("i", ["http://10.0.0.1"]), forPageURL: "http://192.168.1.5/x")
        == OnePasswordMatchRank.none)
    #expect(OnePasswordMatcher.rank(item: item("j", ["http://[::1]:8080"]), forPageURL: "http://[::1]/")
        == .exactHost)
}

@Test func onePasswordSortsMatchedItemsByRankThenTitle() {
    let items = [
        item("Zeta Google", ["google.com"]),
        item("YouTube", ["youtube.com"]),
        item("Alpha Google", ["accounts.google.com"]),
        item("Gmail exact", ["https://mail.google.com"]),
        item("Unrelated", ["example.com"]),
        item("beta google", ["google.com"]),
    ]
    let matched = OnePasswordMatcher.matchedItems(from: items, forPageURL: "https://mail.google.com/u/0")
    #expect(matched.map(\.item.title) == ["Gmail exact", "beta google", "Zeta Google", "Alpha Google", "YouTube"])
    #expect(matched.map(\.rank) == [.exactHost, .subdomain, .subdomain, .sameSite, .equivalentDomain])
}

// MARK: Search

@Test func onePasswordSearchWithoutQueryPutsPageMatchesFirst() {
    let items = [
        item("Unrelated", ["example.com"]),
        item("YouTube", ["youtube.com"]),
        item("Other", ["example.org"]),
        item("Google", ["google.com"]),
    ]
    #expect(OnePasswordMatcher.search(items: items, query: "", pageURL: "https://google.com").map(\.title)
        == ["Google", "YouTube", "Unrelated", "Other"])
    #expect(OnePasswordMatcher.search(items: items, query: "   ", pageURL: "https://google.com").map(\.title)
        == ["Google", "YouTube", "Unrelated", "Other"])
    #expect(OnePasswordMatcher.search(items: items, query: "", pageURL: nil) == items)
    #expect(OnePasswordMatcher.search(items: [], query: "", pageURL: "https://google.com").isEmpty)
}

@Test func onePasswordSearchFuzzyMatchesEveryField() {
    let items = [
        item("GitHub", ["https://github.com"], username: "octocat", vault: "Personal"),
        item("Bank", ["https://bank.example"], username: "alice@example.com", vault: "Finance"),
        item("Work Mail", ["https://mail.corp.example"], username: "alice", vault: "Work"),
    ]
    #expect(OnePasswordMatcher.search(items: items, query: "gh", pageURL: nil).map(\.title).first == "GitHub")
    #expect(OnePasswordMatcher.search(items: items, query: "octocat", pageURL: nil).map(\.title).first == "GitHub")
    #expect(OnePasswordMatcher.search(items: items, query: "finance", pageURL: nil).map(\.title) == ["Bank"])
    #expect(OnePasswordMatcher.search(items: items, query: "corp.example", pageURL: nil).map(\.title) == ["Work Mail"])
    #expect(Set(OnePasswordMatcher.search(items: items, query: "alice", pageURL: nil).map(\.title))
        == ["Bank", "Work Mail"])
    // Words can come from different fields.
    #expect(OnePasswordMatcher.search(items: items, query: "bank finance", pageURL: nil).map(\.title) == ["Bank"])
    #expect(OnePasswordMatcher.search(items: items, query: "zzzz", pageURL: nil).isEmpty)
}

@Test func onePasswordSearchBreaksScoreTiesWithThePageMatch() {
    let items = [
        item("Login", ["https://example.com"]),
        item("Login", ["https://github.com"]),
    ]
    #expect(OnePasswordMatcher.search(items: items, query: "login", pageURL: nil).map(\.urls) ==
        [["https://example.com"], ["https://github.com"]])
    #expect(OnePasswordMatcher.search(items: items, query: "login", pageURL: "https://github.com/x").map(\.urls) ==
        [["https://github.com"], ["https://example.com"]])
}

@Test func onePasswordSearchRankedRanksEachItemOnceAndKeepsSearchOrder() {
    let items = [
        item("Unrelated", ["example.com"]),
        item("YouTube", ["youtube.com"]),
        item("zeta", ["google.com"]),
        item("Alpha", ["https://mail.google.com"]),
        item("beta", ["google.com"]),
    ]
    let page = "https://mail.google.com/u/0"
    let ranked = OnePasswordMatcher.searchRanked(items: items, query: "", pageURL: page)
    #expect(ranked.map(\.item.title) == ["Alpha", "beta", "zeta", "YouTube", "Unrelated"])
    #expect(ranked.map(\.rank) == [.exactHost, .subdomain, .subdomain, .equivalentDomain, OnePasswordMatchRank.none])
    #expect(ranked.map(\.item) == OnePasswordMatcher.search(items: items, query: "", pageURL: page))

    let typed = OnePasswordMatcher.searchRanked(items: items, query: "google", pageURL: page)
    #expect(typed.map(\.item) == OnePasswordMatcher.search(items: items, query: "google", pageURL: page))
    #expect(typed.allSatisfy { $0.rank == OnePasswordMatcher.rank(item: $0.item, forPageURL: page) })

    let noPage = OnePasswordMatcher.searchRanked(items: items, query: "", pageURL: nil)
    #expect(noPage.map(\.item) == items)
    #expect(noPage.allSatisfy { $0.rank == OnePasswordMatchRank.none })
}

// MARK: Autofill origin policy

@Test func onePasswordAutofillOriginNormalizesSchemeHostAndPort() {
    typealias Policy = OnePasswordAutofillPolicy
    #expect(Policy.origin(of: "https://Example.COM/login?x=1") == "https://example.com:443")
    #expect(Policy.origin(of: "https://example.com:443/a") == "https://example.com:443")
    #expect(Policy.origin(of: "http://example.com/a") == "http://example.com:80")
    #expect(Policy.origin(of: "http://127.0.0.1:8123/login") == "http://127.0.0.1:8123")
    #expect(Policy.origin(of: "http://[::1]:8080/") == "http://::1:8080")
    #expect(Policy.origin(of: "https://example.com./x") == "https://example.com:443")
    for blank in ["", "about:blank", "about:srcdoc", "file:///etc/passwd", "data:text/html,hi", "not a url", "javascript:alert(1)"] {
        #expect(Policy.origin(of: blank) == nil, "\(blank)")
    }
}

@Test func onePasswordAutofillMainFrameMustKeepTheExactOrigin() {
    typealias Policy = OnePasswordAutofillPolicy
    let expected = "https://app.example.com/login"
    #expect(Policy.sameOrigin("https://app.example.com/login?step=2#x", expected))
    #expect(!Policy.sameOrigin("http://app.example.com/login", expected))
    #expect(!Policy.sameOrigin("https://app.example.com:8443/login", expected))
    #expect(!Policy.sameOrigin("https://evil.example.com/login", expected))
    #expect(!Policy.sameOrigin("https://example.com/login", expected))
    #expect(!Policy.sameOrigin("about:blank", "about:blank"))
    #expect(!Policy.sameOrigin("", ""))
    #expect(!Policy.sameOrigin("file:///a", "file:///a"))
}

@Test func onePasswordAutofillFramesNeedTheSiteOrAnItemURL() {
    typealias Policy = OnePasswordAutofillPolicy
    let page = "https://www.example.com/account"
    let sso = item("Example", ["https://auth.example-sso.net/login"])
    #expect(Policy.mayFill(frameURL: "https://login.example.com/frame", pageURL: page, item: nil))
    #expect(Policy.mayFill(frameURL: "https://auth.example-sso.net/embed", pageURL: page, item: sso))
    #expect(!Policy.mayFill(frameURL: "https://auth.example-sso.net/embed", pageURL: page, item: nil))
    #expect(!Policy.mayFill(frameURL: "https://evil.test/phish", pageURL: page, item: sso))
    #expect(!Policy.mayFill(frameURL: "about:blank", pageURL: page, item: sso))
    // An https page never sends a login into a plain-http frame of its own site.
    #expect(!Policy.mayFill(frameURL: "http://login.example.com/frame", pageURL: page, item: nil))
}

@Test func onePasswordAutofillSecondStepAllowsTheSiteButNotAnotherSite() {
    typealias Policy = OnePasswordAutofillPolicy
    let expected = "https://www.example.com/login"
    let okta = item("Example", ["https://example.okta.com"])
    #expect(Policy.mayContinue(currentURL: "https://www.example.com/login/password", expectedURL: expected, item: okta))
    #expect(Policy.mayContinue(currentURL: "https://accounts.example.com/pw", expectedURL: expected, item: okta))
    #expect(Policy.mayContinue(currentURL: "https://example.okta.com/signin", expectedURL: expected, item: okta))
    #expect(!Policy.mayContinue(currentURL: "https://evil.test/login", expectedURL: expected, item: okta))
    #expect(!Policy.mayContinue(currentURL: "about:blank", expectedURL: expected, item: okta))
    #expect(!Policy.mayContinue(currentURL: "http://www.example.com/login/password", expectedURL: expected, item: okta))
}

// MARK: Autofill page scripts

/// A JavaScriptCore page with just enough DOM for the autofill scripts: an input class with a native `value` setter,
/// events, and the scan's store holding `username`, `password` and two OTP boxes.
private final class AutofillPage {
    let context: JSContext
    private(set) var exception: String?

    init() throws {
        context = try #require(JSContext())
        context.exceptionHandler = { [weak self] _, value in self?.exception = value?.toString() }
        context.evaluateScript("""
            var window = globalThis;
            class Event { constructor(type, init) { this.type = type; Object.assign(this, init || {}); } }
            class InputEvent extends Event {}
            class HTMLInputElement {
              constructor(name) { this.name = name; this._value = ''; this.isConnected = true; this.events = []; }
              dispatchEvent(event) { this.events.push(event.type); return true; }
            }
            Object.defineProperty(HTMLInputElement.prototype, 'value', {
              configurable: true,
              get() { return this._value; },
              set(v) { this._value = String(v); },
            });
            var fields = { username: new HTMLInputElement('username'), password: new HTMLInputElement('password'),
                           otp: [new HTMLInputElement('otp0'), new HTMLInputElement('otp1')] };
            globalThis[Symbol.for('autoweb.onepassword')] = fields;
            """)
    }

    @discardableResult
    func run(_ script: String) -> String? {
        context.evaluateScript(script)?.toString()
    }
}

@Test func onePasswordAutofillScriptsParse() throws {
    let page = try AutofillPage()
    // `false && (...)` parses each script without running it.
    for script in [OnePasswordAutofillScripts.scan, OnePasswordAutofillScripts.focus("password", index: 0),
                   OnePasswordAutofillScripts.afterInsert("otp", index: 1, expectedLength: 1, isSecret: true),
                   OnePasswordAutofillScripts.fallbackSet("password", index: 0, value: "x", isSecret: true),
                   OnePasswordAutofillScripts.cleanup] {
        #expect(page.run("false && \(script)") == "false")
        #expect(page.exception == nil, "\(page.exception ?? "")")
    }
}

@Test func onePasswordAfterInsertMarksSecretsWithoutTheValue() throws {
    let page = try AutofillPage()
    page.run("fields.password._value = 'hunter2-\u{e9}'")
    let script = OnePasswordAutofillScripts.afterInsert("password", index: 0, expectedLength: "hunter2-\u{e9}".utf16.count,
                                                        isSecret: true)
    #expect(!script.contains("hunter2"))
    #expect(page.run(script) == "ok")
    #expect(page.run("window.__autoweb.secrets.has(fields.password)") == "true")
    #expect(page.run("fields.password.events.join(',')") == "change")
    // The registry keeps the shape PageScripts.core expects.
    #expect(page.run("window.__autoweb.refs instanceof Map && window.__autoweb.ids instanceof WeakMap") == "true")

    page.run("fields.username._value = 'alice'")
    #expect(page.run(OnePasswordAutofillScripts.afterInsert("username", index: 0, expectedLength: 5, isSecret: false)) == "ok")
    #expect(page.run("window.__autoweb.secrets.has(fields.username)") == "false")

    page.run("fields.otp[1]._value = '7'")
    #expect(page.run(OnePasswordAutofillScripts.afterInsert("otp", index: 1, expectedLength: 1, isSecret: true)) == "ok")
    #expect(page.run("window.__autoweb.secrets.has(fields.otp[1]) && !window.__autoweb.secrets.has(fields.otp[0])") == "true")
    #expect(page.exception == nil, "\(page.exception ?? "")")
}

@Test func onePasswordAfterInsertReportsAMismatchOrAMissingField() throws {
    let page = try AutofillPage()
    // A framework threw the inserted text away.
    #expect(page.run(OnePasswordAutofillScripts.afterInsert("password", index: 0, expectedLength: 7, isSecret: true)) == "mismatch")
    #expect(page.run("window.__autoweb === undefined || !window.__autoweb.secrets || !window.__autoweb.secrets.has(fields.password)") == "true")
    #expect(page.run("fields.password.events.length") == "0")
    page.run("fields.password.isConnected = false")
    #expect(page.run(OnePasswordAutofillScripts.afterInsert("password", index: 0, expectedLength: 0, isSecret: true)) == "missing")
    #expect(page.run(OnePasswordAutofillScripts.afterInsert("otp", index: 5, expectedLength: 1, isSecret: true)) == "missing")
    #expect(page.exception == nil, "\(page.exception ?? "")")
}

@Test func onePasswordFallbackSetEscapesTheValueAndMarksIt() throws {
    let page = try AutofillPage()
    let tricky = "a\"b'c\\d</script>\u{2028}e\u{2029}f`${x}`"
    let script = OnePasswordAutofillScripts.fallbackSet("password", index: 0, value: tricky, isSecret: true)
    #expect(!script.contains("\u{2028}"))
    #expect(!script.contains("\u{2029}"))
    #expect(page.run(script) == "true")
    #expect(page.run("fields.password.value") == tricky)
    #expect(page.run("fields.password.events.join(',')") == "input,change")
    #expect(page.run("window.__autoweb.secrets.has(fields.password)") == "true")
    page.run("fields.username.isConnected = false")
    #expect(page.run(OnePasswordAutofillScripts.fallbackSet("username", index: 0, value: "u", isSecret: false)) == "false")
    #expect(page.exception == nil, "\(page.exception ?? "")")
}

@Test func onePasswordCleanupRemovesTheScanStore() throws {
    let page = try AutofillPage()
    #expect(page.run("Symbol.for('autoweb.onepassword') in globalThis") == "true")
    #expect(page.run(OnePasswordAutofillScripts.cleanup) == "true")
    #expect(page.run("Symbol.for('autoweb.onepassword') in globalThis") == "false")
    // Twice is harmless: cleanup runs for every frame the fill scanned, whatever happened.
    #expect(page.run(OnePasswordAutofillScripts.cleanup) == "true")
    #expect(page.run(OnePasswordAutofillScripts.focus("password", index: 0)) == "false")
    #expect(page.exception == nil, "\(page.exception ?? "")")
}

// MARK: Running op

/// A throwaway shell script and a folder for the pid files it writes.
private struct ScratchScript {
    let dir: URL
    let url: URL

    init(_ body: String) throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("aw-op-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("op")
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    func pid(_ name: String) -> pid_t? {
        (try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8))
            .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    func waitForPID(_ name: String) async -> pid_t? {
        for _ in 0..<100 {
            if let pid = pid(name) { return pid }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    func remove() { try? FileManager.default.removeItem(at: dir) }
}

private func isAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

@Test func onePasswordProcessReturnsOutputAndStatus() async throws {
    let script = try ScratchScript("echo \"out $1\"; echo err >&2; exit 3")
    defer { script.remove() }
    let result = try await OnePasswordProcess.run(script.url, ["one"], timeout: .seconds(10))
    #expect(result.status == 3)
    #expect(String(decoding: result.stdout, as: UTF8.self) == "out one\n")
    #expect(String(decoding: result.stderr, as: UTF8.self) == "err\n")
}

@Test func onePasswordProcessReportsALaunchFailure() async throws {
    let missing = URL(fileURLWithPath: "/nonexistent/aw-op-\(UUID().uuidString)")
    await #expect(throws: OnePasswordProcessError.self) {
        try await OnePasswordProcess.run(missing, [], timeout: .seconds(5))
    }
}

@Test func onePasswordProcessKillsAChildThatIgnoresTerminate() async throws {
    let script = try ScratchScript("""
        trap '' TERM
        echo $$ > "$(dirname "$0")/pid"
        while :; do /bin/sleep 0.05; done
        """)
    defer { script.remove() }
    let start = ContinuousClock.now
    await #expect(throws: OnePasswordProcessError.timedOut(seconds: 1)) {
        try await OnePasswordProcess.run(script.url, [], timeout: .milliseconds(1000), killGrace: .milliseconds(200))
    }
    let elapsed = ContinuousClock.now - start
    #expect(elapsed < .seconds(3), "took \(elapsed)")
    let pid = try #require(script.pid("pid"))
    #expect(!isAlive(pid))
}

@Test func onePasswordProcessDoesNotWaitForAGrandchildHoldingStdout() async throws {
    let script = try ScratchScript("""
        /bin/sleep 30 &
        echo $! > "$(dirname "$0")/grandchild"
        echo hi
        exit 0
        """)
    defer { script.remove() }
    let start = ContinuousClock.now
    let result = try await OnePasswordProcess.run(script.url, [], timeout: .seconds(10))
    let elapsed = ContinuousClock.now - start
    if let grandchild = script.pid("grandchild") { kill(grandchild, SIGKILL) }
    #expect(result.status == 0)
    #expect(String(decoding: result.stdout, as: UTF8.self) == "hi\n")
    #expect(elapsed < .seconds(2), "took \(elapsed)")
}

@Test func onePasswordProcessTimesOutWhileAGrandchildHoldsStdout() async throws {
    let script = try ScratchScript("""
        /bin/sleep 30 &
        echo $! > "$(dirname "$0")/grandchild"
        echo $$ > "$(dirname "$0")/pid"
        wait
        """)
    defer { script.remove() }
    let start = ContinuousClock.now
    await #expect(throws: OnePasswordProcessError.timedOut(seconds: 0)) {
        try await OnePasswordProcess.run(script.url, [], timeout: .milliseconds(300), killGrace: .milliseconds(200))
    }
    let elapsed = ContinuousClock.now - start
    if let grandchild = script.pid("grandchild") { kill(grandchild, SIGKILL) }
    #expect(elapsed < .seconds(2), "took \(elapsed)")
    #expect(!isAlive(try #require(script.pid("pid"))))
}

@Test func onePasswordProcessCancellationKillsTheChild() async throws {
    let script = try ScratchScript("""
        echo $$ > "$(dirname "$0")/pid"
        exec /bin/sleep 30
        """)
    defer { script.remove() }
    let task = Task { try await OnePasswordProcess.run(script.url, [], timeout: .seconds(30), killGrace: .milliseconds(200)) }
    let pid = try #require(await script.waitForPID("pid"))
    let start = ContinuousClock.now
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(ContinuousClock.now - start < .seconds(2))
    #expect(!isAlive(pid))
}

@Test func onePasswordProcessCancelledBeforeItStartsNeverRuns() async throws {
    let script = try ScratchScript("echo ran > \"$(dirname \"$0\")/ran\"")
    defer { script.remove() }
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await OnePasswordProcess.run(script.url, [], timeout: .seconds(5))
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    try await Task.sleep(for: .milliseconds(200))
    #expect(!FileManager.default.fileExists(atPath: script.dir.appendingPathComponent("ran").path))
}
