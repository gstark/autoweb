import Foundation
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
