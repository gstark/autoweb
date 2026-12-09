import Foundation

/// One Login item from `op item list --categories Login --format json`. It holds no secret: the list output has none.
public struct OnePasswordItem: Sendable, Codable, Equatable {
    public var id: String
    public var title: String
    public var vault: String
    /// The `additional_information` that `op` shows for a Login, which is its username.
    public var username: String
    /// Every `urls[].href`, the primary one first.
    public var urls: [String]

    public init(id: String, title: String, vault: String, username: String, urls: [String]) {
        self.id = id
        self.title = title
        self.vault = vault
        self.username = username
        self.urls = urls
    }
}

/// The secret fields of one item from `op item get`. Printing it never shows the password or the one-time code.
public struct OnePasswordSecret: Sendable, Codable, Equatable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    public var username: String
    public var password: String
    /// The current one-time code, or the `otpauth://` URI when `op` gave no code.
    public var otp: String?

    public init(username: String, password: String, otp: String?) {
        self.username = username
        self.password = password
        self.otp = otp
    }

    public var description: String {
        "OnePasswordSecret(username: \(username), password: <hidden>, otp: \(otp == nil ? "nil" : "<hidden>"))"
    }

    public var debugDescription: String { description }

    /// `dump` and the debugger read a mirror, so the mirror hides the secrets too.
    public var customMirror: Mirror {
        Mirror(self, children: ["username": username, "password": "<hidden>", "otp": otp == nil ? "nil" : "<hidden>"])
    }
}

/// How well an item's URL fits the page, best highest.
public enum OnePasswordMatchRank: Int, Comparable, Sendable, Codable {
    case none = 0
    case equivalentDomain = 1
    /// The same registrable domain (eTLD+1).
    case sameSite = 2
    /// The page host is a subdomain of the item host.
    case subdomain = 3
    case exactHost = 4

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

public enum OnePasswordParser {
    private struct ListedItem: Decodable {
        struct Vault: Decodable { var name: String? }
        struct Link: Decodable {
            var href: String?
            var primary: Bool?
        }
        var id: String
        var title: String?
        var vault: Vault?
        var additional_information: String?
        var urls: [Link]?
    }

    private struct Field: Decodable {
        var id: String?
        var type: String?
        var purpose: String?
        var label: String?
        var value: String?
        var totp: String?
    }

    private struct FullItem: Decodable { var fields: [Field]? }

    /// Parses `op item list --categories Login --format json`.
    public static func parseItemList(_ data: Data) throws -> [OnePasswordItem] {
        let listed: [ListedItem]
        do { listed = try JSONDecoder().decode([ListedItem].self, from: data) } catch {
            throw Failure("cannot read the 1Password item list: \(error.localizedDescription)")
        }
        return listed.map { item in
            let links = (item.urls ?? []).filter { !($0.href ?? "").isEmpty }
            let ordered = links.filter { $0.primary == true } + links.filter { $0.primary != true }
            return OnePasswordItem(
                id: item.id, title: item.title ?? "", vault: item.vault?.name ?? "",
                username: item.additional_information ?? "", urls: ordered.compactMap(\.href))
        }
    }

    /// Parses `op item get <id> --format json --reveal` (an item with `fields`), or the output of
    /// `op item get <id> --fields username,password --format json --reveal` (an array of fields, or one field).
    public static func parseItemSecrets(_ data: Data) throws -> OnePasswordSecret {
        let decoder = JSONDecoder()
        let fields: [Field]
        if let array = try? decoder.decode([Field].self, from: data) {
            fields = array
        } else if let item = try? decoder.decode(FullItem.self, from: data), let itemFields = item.fields {
            fields = itemFields
        } else if let field = try? decoder.decode(Field.self, from: data), field.value != nil || field.totp != nil {
            fields = [field]
        } else {
            throw Failure("cannot read the 1Password item")
        }

        func find(_ purpose: String, _ name: String) -> Field? {
            fields.first { $0.purpose?.uppercased() == purpose && $0.value != nil }
                ?? fields.first { ($0.id?.lowercased() == name || $0.label?.lowercased() == name) && $0.value != nil }
        }
        guard let password = find("PASSWORD", "password")?.value else {
            throw Failure("the 1Password item has no password")
        }
        let otpField = fields.first { field in
            let type = field.type?.uppercased()
            return type == "OTP" || type == "TOTP" || field.totp != nil
        }
        let otp = otpField.flatMap { $0.totp ?? $0.value }.flatMap { $0.isEmpty ? nil : $0 }
        return OnePasswordSecret(username: find("USERNAME", "username")?.value ?? "", password: password, otp: otp)
    }
}

public enum OnePasswordMatcher {
    /// Public suffixes of more than one label, from the Public Suffix List. Not the full list: a host under a suffix
    /// left out here gets its last two labels as its registrable domain.
    static let multiLabelSuffixes: Set<String> = [
        // Country second-level domains.
        "co.uk", "org.uk", "ac.uk", "gov.uk", "me.uk", "ltd.uk", "plc.uk", "net.uk", "sch.uk", "nhs.uk",
        "com.au", "net.au", "org.au", "edu.au", "gov.au", "asn.au", "id.au",
        "co.nz", "org.nz", "net.nz", "ac.nz", "govt.nz", "geek.nz",
        "co.jp", "ne.jp", "or.jp", "ac.jp", "go.jp", "gr.jp", "ad.jp",
        "co.kr", "or.kr", "ne.kr", "ac.kr", "go.kr",
        "com.br", "net.br", "org.br", "gov.br",
        "com.cn", "net.cn", "org.cn", "gov.cn", "edu.cn",
        "com.hk", "org.hk", "net.hk", "edu.hk", "gov.hk",
        "com.tw", "org.tw", "net.tw", "edu.tw", "gov.tw",
        "com.sg", "org.sg", "net.sg", "edu.sg", "gov.sg",
        "co.in", "net.in", "org.in", "firm.in", "gen.in", "ind.in", "ac.in", "gov.in",
        "co.za", "org.za", "net.za", "gov.za", "ac.za",
        "co.il", "org.il", "net.il", "ac.il", "gov.il",
        "com.mx", "org.mx", "net.mx", "gob.mx", "edu.mx",
        "com.ar", "com.tr", "com.ua", "com.my", "com.ph", "com.pk", "com.sa", "com.eg", "com.ng", "com.co",
        "com.pe", "com.vn", "com.bd", "com.np", "com.qa", "com.kw", "com.lb", "com.gh", "com.ec", "com.uy",
        "com.ve", "com.do", "com.gt", "com.pr", "com.cy", "com.mt", "co.id", "co.th", "co.ke", "co.tz", "co.ug",
        "co.zw", "co.ma", "co.ve", "co.cr", "or.at", "co.at", "ac.at", "gv.at", "com.pl", "net.pl", "org.pl",
        "com.ru", "net.ru", "org.ru", "com.es", "org.es", "com.pt", "com.gr", "com.ro", "com.hr",
        // Hosting platforms where each customer gets a subdomain.
        "github.io", "githubusercontent.com", "gitlab.io", "pages.dev", "workers.dev", "vercel.app", "now.sh",
        "netlify.app", "netlify.com", "herokuapp.com", "herokussl.com", "appspot.com", "web.app",
        "firebaseapp.com", "blogspot.com", "cloudfront.net", "amazonaws.com", "s3.amazonaws.com",
        "elasticbeanstalk.com", "azurewebsites.net", "azurestaticapps.net", "cloudapp.net", "trafficmanager.net",
        "fly.dev", "onrender.com", "up.railway.app", "railway.app", "glitch.me", "repl.co", "ngrok.io",
        "ngrok-free.app", "myshopify.com", "wixsite.com", "squarespace.com", "readthedocs.io", "surge.sh",
        "deno.dev", "fastly.net", "global.ssl.fastly.net", "edgeapp.net",
    ]

    /// Domain groups that share one account, after Apple's `shared-credentials` list and common real-world sets.
    static let equivalentGroups: [[String]] = [
        ["google.com", "youtube.com", "gmail.com", "googlemail.com", "android.com", "blogger.com", "google.co.uk",
         "google.ca", "google.de", "google.fr", "google.com.au", "google.co.jp", "google.co.in", "youtu.be"],
        ["amazon.com", "amazon.co.uk", "amazon.ca", "amazon.de", "amazon.fr", "amazon.it", "amazon.es",
         "amazon.co.jp", "amazon.com.au", "amazon.in", "amazon.com.mx", "amazon.com.br", "audible.com",
         "audible.co.uk", "audible.de", "imdb.com", "twitch.tv", "wholefoodsmarket.com", "primevideo.com",
         "goodreads.com", "aws.com"],
        ["apple.com", "icloud.com", "me.com", "mac.com"],
        ["microsoft.com", "live.com", "outlook.com", "hotmail.com", "office.com", "office365.com",
         "microsoftonline.com", "xbox.com", "msn.com", "skype.com", "bing.com", "onedrive.com", "azure.com",
         "microsoft365.com"],
        ["meta.com", "facebook.com", "instagram.com", "threads.net", "threads.com", "messenger.com", "oculus.com",
         "whatsapp.com", "fb.com"],
        ["github.com", "github.dev"],
        ["atlassian.com", "atlassian.net", "jira.com", "bitbucket.org", "trello.com", "statuspage.io"],
        ["paypal.com", "venmo.com", "paypal.me"],
        ["x.com", "twitter.com"],
        ["reddit.com", "redd.it"],
        ["stackoverflow.com", "stackexchange.com", "serverfault.com", "superuser.com", "askubuntu.com",
         "mathoverflow.net", "stackapps.com"],
        ["ebay.com", "ebay.co.uk", "ebay.de", "ebay.ca", "ebay.com.au", "ebay.fr", "ebay.it"],
        ["steampowered.com", "steamcommunity.com", "steamgames.com"],
        ["epicgames.com", "unrealengine.com", "fortnite.com"],
        ["adobe.com", "behance.net"],
        ["wordpress.com", "wp.com"],
        ["discord.com", "discordapp.com", "discord.gg"],
        ["zoom.us", "zoom.com"],
        ["playstation.com", "sonyentertainmentnetwork.com"],
        ["ea.com", "origin.com"],
        ["ubisoft.com", "ubi.com"],
        ["yahoo.com", "aol.com"],
    ]

    static let groupOfDomain: [String: Int] = {
        var map: [String: Int] = [:]
        for (index, group) in equivalentGroups.enumerated() { for domain in group { map[domain] = index } }
        return map
    }()

    /// The registrable domain (eTLD+1) of a host: `news.bbc.co.uk` → `bbc.co.uk`. IP addresses, `localhost` and
    /// one-label hosts stay whole.
    public static func registrableDomain(of host: String) -> String {
        let host = normalize(host)
        if isAddress(host) || host == "localhost" || host.hasSuffix(".localhost") { return host }
        let labels = host.split(separator: ".").map(String.init)
        guard labels.count > 2 else { return host }
        // The longest listed suffix wins: `bucket.s3.amazonaws.com` is under `s3.amazonaws.com`.
        for take in stride(from: labels.count - 1, through: 2, by: -1) {
            let suffix = labels.suffix(take).joined(separator: ".")
            if multiLabelSuffixes.contains(suffix) {
                return labels.suffix(take + 1).joined(separator: ".")
            }
        }
        return labels.suffix(2).joined(separator: ".")
    }

    /// Whether two hosts belong to one equivalent-domains group.
    public static func areEquivalent(_ a: String, _ b: String) -> Bool {
        let siteA = registrableDomain(of: a), siteB = registrableDomain(of: b)
        guard let groupA = groupOfDomain[siteA], let groupB = groupOfDomain[siteB] else { return false }
        return groupA == groupB
    }

    /// The best rank of any of the item's URLs for the page.
    public static func rank(item: OnePasswordItem, forPageURL pageURL: String) -> OnePasswordMatchRank {
        guard let pageHost = host(of: pageURL) else { return OnePasswordMatchRank.none }
        return item.urls.compactMap(host(of:)).map { rank(itemHost: $0, pageHost: pageHost) }.max() ?? OnePasswordMatchRank.none
    }

    /// The items that match the page, best rank first, then by title.
    public static func matchedItems(from items: [OnePasswordItem], forPageURL pageURL: String)
        -> [(item: OnePasswordItem, rank: OnePasswordMatchRank)]
    {
        items.map { (item: $0, rank: rank(item: $0, forPageURL: pageURL)) }
            .filter { $0.rank != OnePasswordMatchRank.none }
            .sorted { a, b in
                if a.rank != b.rank { return a.rank > b.rank }
                return a.item.title.localizedCaseInsensitiveCompare(b.item.title) == .orderedAscending
            }
    }

    /// With an empty query: the items that match the page (best first), then the rest in their order. With a query:
    /// the items whose title, username, vault or a URL fuzzy-match it, best first; equal scores put page matches first.
    public static func search(items: [OnePasswordItem], query: String, pageURL: String?) -> [OnePasswordItem] {
        let ranks = items.map { item in pageURL.map { rank(item: item, forPageURL: $0) } ?? OnePasswordMatchRank.none }
        guard query.contains(where: { !$0.isWhitespace }) else {
            guard let pageURL else { return items }
            let matched = matchedItems(from: items, forPageURL: pageURL).map(\.item)
            return matched + items.indices.filter { ranks[$0] == OnePasswordMatchRank.none }.map { items[$0] }
        }
        return items.indices.compactMap { index -> (Int, Int)? in
            let item = items[index]
            let texts = [item.title, item.username, item.vault] + item.urls
                + [([item.title, item.username, item.vault] + item.urls).joined(separator: " ")]
            let best = texts.compactMap { Fuzzy.score(query, $0) }.max()
            return best.map { (index, $0) }
        }
        .sorted { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            if ranks[a.0] != ranks[b.0] { return ranks[a.0] > ranks[b.0] }
            return a.0 < b.0
        }
        .map { items[$0.0] }
    }

    static func rank(itemHost: String, pageHost: String) -> OnePasswordMatchRank {
        let item = stripWWW(itemHost), page = stripWWW(pageHost)
        if item == page { return .exactHost }
        if isAddress(item) || isAddress(page) { return OnePasswordMatchRank.none }
        if page.hasSuffix("." + item) { return .subdomain }
        if registrableDomain(of: item) == registrableDomain(of: page) { return .sameSite }
        if areEquivalent(item, page) { return .equivalentDomain }
        return OnePasswordMatchRank.none
    }

    /// The host of a full URL or of a bare `github.com/login`; nil when there is none.
    static func host(of text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let url = URLComponents(string: text.contains("://") ? text : "https://" + text)
        guard let host = url?.host, !host.isEmpty else { return nil }
        return normalize(host)
    }

    static func normalize(_ host: String) -> String {
        var host = host.lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        while host.hasSuffix(".") { host.removeLast() }
        return host
    }

    static func stripWWW(_ host: String) -> String {
        host.hasPrefix("www.") && host.split(separator: ".").count > 2 ? String(host.dropFirst(4)) : host
    }

    static func isAddress(_ host: String) -> Bool {
        host.contains(":") || (!host.isEmpty && host.allSatisfy { $0.isNumber || $0 == "." })
    }
}
