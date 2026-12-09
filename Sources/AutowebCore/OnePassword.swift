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
        searchRanked(items: items, query: query, pageURL: pageURL).map(\.item)
    }

    /// `search` with each item's rank for the page. The picker calls it on every keystroke, so each item is ranked once.
    public static func searchRanked(items: [OnePasswordItem], query: String, pageURL: String?)
        -> [(item: OnePasswordItem, rank: OnePasswordMatchRank)]
    {
        let ranks = items.map { item in pageURL.map { rank(item: item, forPageURL: $0) } ?? OnePasswordMatchRank.none }
        let indices: [Int]
        if query.contains(where: { !$0.isWhitespace }) {
            indices = items.indices.compactMap { index -> (Int, Int)? in
                let item = items[index]
                let texts = [item.title, item.username, item.vault] + item.urls
                    + [([item.title, item.username, item.vault] + item.urls).joined(separator: " ")]
                return texts.compactMap { Fuzzy.score(query, $0) }.max().map { (index, $0) }
            }
            .sorted { a, b in
                if a.1 != b.1 { return a.1 > b.1 }
                if ranks[a.0] != ranks[b.0] { return ranks[a.0] > ranks[b.0] }
                return a.0 < b.0
            }
            .map(\.0)
        } else {
            let matched = items.indices.filter { ranks[$0] != OnePasswordMatchRank.none }.sorted { a, b in
                if ranks[a] != ranks[b] { return ranks[a] > ranks[b] }
                return items[a].title.localizedCaseInsensitiveCompare(items[b].title) == .orderedAscending
            }
            indices = matched + items.indices.filter { ranks[$0] == OnePasswordMatchRank.none }
        }
        return indices.map { (item: items[$0], rank: ranks[$0]) }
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

// MARK: - Autofill policy

/// Where a picked login may go. `op` can wait on Touch ID for many seconds, and the page can move meanwhile, so the
/// fill checks the page again against the address the person saw when they opened the picker.
public enum OnePasswordAutofillPolicy {
    /// `scheme://host:port` with the scheme's default port filled in. nil for anything but an http or https address
    /// with a host (`about:blank`, `file:`, `data:`, a blank tab), which never matches.
    public static func origin(of url: String) -> String? {
        parse(url).map { "\($0.scheme)://\($0.host):\($0.port)" }
    }

    public static func sameOrigin(_ a: String, _ b: String) -> Bool {
        guard let a = origin(of: a) else { return false }
        return a == origin(of: b)
    }

    /// A login iframe may take the login on the page's own site, an equivalent one, or a site of the item. An https
    /// page never hands it to a plain-http frame.
    public static func mayFill(frameURL: String, pageURL: String, item: OnePasswordItem?) -> Bool {
        guard let frame = parse(frameURL) else { return false }
        if parse(pageURL)?.scheme == "https", frame.scheme != "https" { return false }
        let probe = OnePasswordItem(id: "", title: "", vault: "", username: "", urls: [pageURL] + (item?.urls ?? []))
        return OnePasswordMatcher.rank(item: probe, forPageURL: frameURL) != .none
    }

    /// After the username step a page may move to its password step: on the same origin, or on another host of the
    /// same site or of the item (an SSO subdomain). Another site is refused.
    public static func mayContinue(currentURL: String, expectedURL: String, item: OnePasswordItem?) -> Bool {
        sameOrigin(currentURL, expectedURL) || mayFill(frameURL: currentURL, pageURL: expectedURL, item: item)
    }

    private static func parse(_ url: String) -> (scheme: String, host: String, port: Int)? {
        guard let parts = URLComponents(string: url.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host.map(OnePasswordMatcher.normalize), !host.isEmpty else { return nil }
        return (scheme, host, parts.port ?? (scheme == "https" ? 443 : 80))
    }
}

// MARK: - Autofill page scripts

/// The scripts the autofill runs in a frame. `scan` keeps the fields it found under a registry symbol on the frame's
/// global, so later calls reach them without marking the page's DOM; `cleanup` removes it. No script on the normal
/// path holds a password or a code: `Input.insertText` carries the value and `afterInsert` checks only its length.
public enum OnePasswordAutofillScripts {
    static let store = "globalThis[Symbol.for('autoweb.onepassword')]"

    /// Finds visible username, password and code fields in the document and its open shadow roots.
    public static let scan = """
        (() => {
          const inputs = [];
          const walk = (root) => {
            for (const el of root.querySelectorAll('*')) {
              if (el instanceof HTMLInputElement) inputs.push(el);
              if (el.shadowRoot) walk(el.shadowRoot);
            }
          };
          walk(document);
          const visible = (el) => {
            if (el.disabled || el.readOnly) return false;
            const r = el.getBoundingClientRect();
            if (r.width < 2 || r.height < 2) return false;
            const s = getComputedStyle(el);
            return s.visibility !== 'hidden' && s.display !== 'none' && Number(s.opacity) > 0.05;
          };
          const text = (el) => [el.name, el.id, el.getAttribute('autocomplete'), el.placeholder,
            el.getAttribute('aria-label'), el.className].filter(Boolean).join(' ').toLowerCase();
          const shown = inputs.filter(visible);
          const passwords = shown.filter((el) => el.type === 'password');
          const password = passwords.find((el) => !/new-password/.test(el.autocomplete)) || passwords[0];
          const textual = shown.filter((el) => ['text', 'email', 'tel', ''].includes(el.type) || el.type === 'search' && /user|email|login/.test(text(el)));
          const isCode = (el) => el.autocomplete === 'one-time-code'
            || /\\b(otp|totp|2fa|mfa|one[-_ ]?time|verification|security[-_ ]?code|auth(entication)?[-_ ]?code|passcode|token)\\b/.test(text(el))
            || (/code/.test(text(el)) && (el.inputMode === 'numeric' || el.maxLength > 0 && el.maxLength <= 8));
          const boxes = shown.filter((el) => el.maxLength === 1 && ['text', 'tel', 'number', ''].includes(el.type));
          let otp = [];
          if (boxes.length >= 4 && boxes.length <= 8) otp = boxes;
          else { const one = textual.find(isCode) || shown.find((el) => el.type === 'number' && isCode(el)); if (one) otp = [one]; }
          const looksLikeUser = (el) => /username|email/.test(el.autocomplete)
            || el.type === 'email' || /user|login|email|account|identifier|e-mail|signin/.test(text(el));
          const before = (el) => !password || (el.compareDocumentPosition(password) & Node.DOCUMENT_POSITION_FOLLOWING);
          const candidates = textual.filter((el) => !otp.includes(el) && !isCode(el));
          const username = candidates.find((el) => looksLikeUser(el) && before(el))
            || (password ? candidates.filter(before).pop() : undefined);
          \(store) = { username, password, otp };
          const score = (password ? 4 : 0) + (username ? 2 : 0) + (otp.length ? 1 : 0);
          return JSON.stringify({ username: !!username, password: !!password, otp: otp.length, url: location.href, score });
        })()
        """

    /// Focuses the scanned field and selects its text, so the inserted value replaces it.
    public static func focus(_ field: String, index: Int) -> String {
        """
        (() => {
          \(element(field, index: index))
          if (!el || !el.isConnected) return 'false';
          el.scrollIntoView({ block: 'center', inline: 'nearest' });
          el.focus();
          try { el.select(); } catch {}
          let active = document.activeElement;
          while (active && active.shadowRoot && active.shadowRoot.activeElement) active = active.shadowRoot.activeElement;
          return String(active === el);
        })()
        """
    }

    /// After `Input.insertText`: 'ok' when the field holds `expectedLength` UTF-16 units (JavaScript's length), then
    /// marks a secret field for reply redaction and fires `change`. 'mismatch' when a framework threw the text away,
    /// 'missing' when the field left the page.
    public static func afterInsert(_ field: String, index: Int, expectedLength: Int, isSecret: Bool) -> String {
        """
        (() => {
          \(element(field, index: index))
          if (!el || !el.isConnected) return 'missing';
          if (el.value.length !== \(expectedLength) || (\(expectedLength) > 0 && el.value.length === 0)) return 'mismatch';
          \(isSecret ? markSecret : "")
          el.dispatchEvent(new Event('change', { bubbles: true, composed: true }));
          return 'ok';
        })()
        """
    }

    /// Only after `afterInsert` said 'mismatch': sets the value through the native setter and fires `input` and
    /// `change`, so a controlled input's state follows. This one script holds the value.
    public static func fallbackSet(_ field: String, index: Int, value: String, isSecret: Bool) -> String {
        """
        (() => {
          \(element(field, index: index))
          if (!el || !el.isConnected) return 'false';
          const want = \(PageScripts.jsString(value));
          Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(el, want);
          \(isSecret ? markSecret : "")
          el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, inputType: 'insertText', data: want }));
          el.dispatchEvent(new Event('change', { bubbles: true, composed: true }));
          return String(el.value === want);
        })()
        """
    }

    /// Drops the scan's references to the page's fields.
    public static let cleanup = "(() => { delete \(store); return 'true'; })()"

    private static func element(_ field: String, index: Int) -> String {
        let name = PageScripts.jsString(field)
        return "const found = \(store) || {}; const el = \(name) === 'otp' ? (found.otp || [])[\(index)] : found[\(name)];"
    }

    /// The `window.__autoweb` registry of `PageScripts.core`, created in its shape when no command made it yet.
    /// Snapshot and eval replies hide the value of an element in `secrets`.
    private static let markSecret = """
        const w = window.__autoweb || (window.__autoweb = { refs: new Map(), ids: new WeakMap(), next: 0, doc: Math.random().toString(36).slice(2) });
        (w.secrets || (w.secrets = new WeakSet())).add(el);
        """
}

// MARK: - Running op

public enum OnePasswordProcessError: Error, Equatable, Sendable {
    /// The process did not exit within the timeout, in whole seconds.
    case timedOut(seconds: Int)
    case launchFailed(String)
}

/// Runs one child process for `op`. `op` can wait on Touch ID, start helpers that keep its output pipes open, or
/// ignore SIGTERM, so every wait here is bounded: a timeout or the caller's cancellation sends SIGTERM, then SIGKILL
/// after `killGrace`, and `run` returns once the child is gone without waiting on its pipes for more than a moment.
public enum OnePasswordProcess {
    public struct Result: Sendable {
        public let status: Int32
        public let stdout: Data
        public let stderr: Data
    }

    /// How long output may keep arriving after the child exits. A grandchild that inherited the pipes keeps them
    /// open, and its output is not the child's.
    static let drainAfterExit: Duration = .milliseconds(200)

    public static func run(_ binary: URL, _ arguments: [String], timeout: Duration,
                           killGrace: Duration = .seconds(2)) async throws -> Result {
        let child = Child(binary: binary, arguments: arguments, timeout: timeout, killGrace: killGrace)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { child.start($0) }
        } onCancel: {
            child.stop(CancellationError())
        }
    }

    /// One run's state. Pipe callbacks, the termination handler, the timers and cancellation arrive on different
    /// threads, so everything they share is behind `lock`, and the continuation resumes exactly once.
    private final class Child: @unchecked Sendable {
        private let lock = NSLock()
        private let process = Process()
        private let out = Pipe(), err = Pipe()
        private let timeout: Duration, killGrace: Duration
        private var continuation: CheckedContinuation<Result, Error>?
        private var stdout = Data(), stderr = Data()
        private var openPipes = 2
        private var launched = false, exited = false, finished = false
        /// Why the run stops early: a timeout or a cancellation.
        private var stopReason: Error?

        init(binary: URL, arguments: [String], timeout: Duration, killGrace: Duration) {
            (self.timeout, self.killGrace) = (timeout, killGrace)
            process.executableURL = binary
            process.arguments = arguments
            process.standardOutput = out
            process.standardError = err
            process.standardInput = FileHandle.nullDevice
        }

        func start(_ continuation: CheckedContinuation<Result, Error>) {
            lock.lock()
            self.continuation = continuation
            let cancelled = stopReason != nil
            lock.unlock()
            if cancelled { return finish() }

            for (pipe, isOut) in [(out, true), (err, false)] {
                pipe.fileHandleForReading.readabilityHandler = { [self] handle in received(handle.availableData, isOut: isOut) }
            }
            process.terminationHandler = { [self] _ in didExit() }
            do {
                try process.run()
            } catch {
                lock.lock()
                stopReason = OnePasswordProcessError.launchFailed(error.localizedDescription)
                exited = true
                lock.unlock()
                return finish()
            }
            // The parent must not hold the write ends, or the pipes never reach end-of-file.
            try? out.fileHandleForWriting.close()
            try? err.fileHandleForWriting.close()

            lock.lock()
            launched = true
            let early = stopReason
            lock.unlock()
            if let early {
                stop(early, force: true)
            } else {
                let seconds = Int(Self.seconds(timeout).rounded())
                DispatchQueue.global().asyncAfter(deadline: .now() + Self.seconds(timeout)) { [weak self] in
                    self?.stop(OnePasswordProcessError.timedOut(seconds: seconds))
                }
            }
        }

        /// Ends the run early: SIGTERM now, SIGKILL after `killGrace` if the child is still there. `run` throws
        /// `reason` once the child has exited.
        func stop(_ reason: Error, force: Bool = false) {
            lock.lock()
            if !force {
                guard stopReason == nil, !exited else { return lock.unlock() }
                stopReason = reason
            }
            let running = launched && !exited
            lock.unlock()
            guard running else { return }
            process.terminate()
            let pid = process.processIdentifier
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.seconds(killGrace)) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let stillRunning = !self.exited
                self.lock.unlock()
                if stillRunning { kill(pid, SIGKILL) }
            }
        }

        private func received(_ data: Data, isOut: Bool) {
            lock.lock()
            if data.isEmpty {
                (isOut ? out : err).fileHandleForReading.readabilityHandler = nil
                openPipes -= 1
            } else if isOut {
                stdout.append(data)
            } else {
                stderr.append(data)
            }
            let done = exited && openPipes == 0
            lock.unlock()
            if done { finish() }
        }

        private func didExit() {
            lock.lock()
            exited = true
            let done = openPipes == 0
            lock.unlock()
            if done { return finish() }
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.seconds(OnePasswordProcess.drainAfterExit)) { [self] in
                finish()
            }
        }

        private func finish() {
            lock.lock()
            guard !finished, let continuation else { return lock.unlock() }
            finished = true
            self.continuation = nil
            let reason = stopReason
            let result = Result(status: launched ? process.terminationStatus : -1, stdout: stdout, stderr: stderr)
            lock.unlock()
            // The read ends close when this run is freed. Closing them here could race a handler that is reading.
            for pipe in [out, err] { pipe.fileHandleForReading.readabilityHandler = nil }
            process.terminationHandler = nil
            if let reason {
                continuation.resume(throwing: reason)
            } else {
                continuation.resume(returning: result)
            }
        }

        private static func seconds(_ duration: Duration) -> Double {
            let parts = duration.components
            return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        }
    }
}
