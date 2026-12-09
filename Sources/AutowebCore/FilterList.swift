import Foundation

/// The kind of load a request is, as Chromium reports it. `document` is the top frame: the page the person or an agent
/// opens. A filter without a type never blocks it; only an explicit `$document` filter does.
public enum FilterResourceType: String, CaseIterable, Sendable {
    case document, subdocument, stylesheet, script, image, font, xmlhttprequest, media, websocket, ping, other

    var bit: UInt16 {
        switch self {
        case .document: 1 << 0
        case .subdocument: 1 << 1
        case .stylesheet: 1 << 2
        case .script: 1 << 3
        case .image: 1 << 4
        case .font: 1 << 5
        case .xmlhttprequest: 1 << 6
        case .media: 1 << 7
        case .websocket: 1 << 8
        case .ping: 1 << 9
        case .other: 1 << 10
        }
    }
}

/// A compiled EasyList / uBlock Origin network filter list. Takes `||host^` anchors, `|` start and end anchors, `*`
/// and `^`, `@@` exceptions, and the options for party, resource type, `$domain=` and `$important`. Skips comments,
/// cosmetic filters, regex filters and any filter with an option it does not know, so an unsupported filter never
/// blocks more than its list meant.
///
/// Lookup is indexed: a host-anchored filter sits under its host, any other under one whole word of its pattern that
/// every matching URL must contain. A check reads only the buckets for the request's host suffixes and URL words.
public struct FilterList: Sendable {
    /// Blocking filters taken from the lists.
    public private(set) var ruleCount = 0
    /// `@@` exception filters taken from the lists.
    public private(set) var exceptionCount = 0

    private var blocks = RuleIndex()
    private var importantBlocks = RuleIndex()
    private var exceptions = RuleIndex()
    /// `@@...$document` exceptions: pages on which nothing is blocked.
    private var pageExceptions = RuleIndex()
    private var seen: Set<String> = []

    public init() {}

    public init(_ text: String) {
        add(text)
    }

    public init(lists: [String]) {
        lists.forEach { add($0) }
    }

    /// The built-in list: common ad and tracker hosts, so blocking works before a full list is downloaded.
    public static let builtIn = FilterList(defaultRules)

    /// Adds every filter in a list. A filter seen before, in this list or an earlier one, is not counted twice.
    public mutating func add(_ text: String) {
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("!"), !line.hasPrefix("["), seen.insert(line).inserted,
                  let (rule, exception) = Self.parse(line) else { continue }
            if exception {
                exceptions.insert(rule)
                if rule.types & FilterResourceType.document.bit != 0 { pageExceptions.insert(rule) }
                exceptionCount += 1
            } else {
                if rule.important { importantBlocks.insert(rule) } else { blocks.insert(rule) }
                ruleCount += 1
            }
        }
    }

    /// Whether to cancel a request. `pageURL` is the top frame's address; nil for a top-level navigation.
    /// An `@@...$document` exception for the page wins over everything; `$important` wins over other exceptions.
    public func shouldBlock(url: String, pageURL: String?, resourceType: FilterResourceType) -> Bool {
        guard let request = FilterRequest(url: url, pageURL: pageURL, type: resourceType) else { return false }
        if !pageExceptions.isEmpty, let page = pageURL ?? (resourceType == .document ? url : nil),
           let pageRequest = FilterRequest(url: page, pageURL: nil, type: .document), pageExceptions.matches(pageRequest) {
            return false
        }
        if importantBlocks.matches(request) { return true }
        return blocks.matches(request) && !exceptions.matches(request)
    }

    // MARK: Parsing

    static let typeOptions: [String: FilterResourceType] = [
        "document": .document, "doc": .document, "subdocument": .subdocument, "frame": .subdocument,
        "stylesheet": .stylesheet, "css": .stylesheet, "script": .script, "image": .image, "font": .font,
        "xmlhttprequest": .xmlhttprequest, "xhr": .xmlhttprequest, "media": .media, "websocket": .websocket,
        "ping": .ping, "beacon": .ping, "other": .other, "object": .other,
    ]
    /// What a filter without a type applies to: every load but the top frame.
    static let defaultTypes = FilterResourceType.allCases.reduce(UInt16(0)) { $0 | $1.bit } & ~FilterResourceType.document.bit
    static let allTypes = FilterResourceType.allCases.reduce(UInt16(0)) { $0 | $1.bit }
    /// Markers of cosmetic, scriptlet and HTML filters, which act on the page rather than on requests.
    static let cosmeticMarkers = ["##", "#@#", "#?#", "#$#", "#%#", "#@?#", "#@$#", "#@%#", "$$", "$@$"]

    /// A filter and whether it is an exception; nil for a filter this engine does not apply.
    static func parse(_ line: String) -> (NetworkRule, Bool)? {
        guard !cosmeticMarkers.contains(where: line.contains), !line.contains(where: \.isWhitespace) else { return nil }
        var text = Substring(line)
        let exception = text.hasPrefix("@@")
        if exception { text = text.dropFirst(2) }
        var rule = NetworkRule()
        var pattern = text
        if let dollar = text.lastIndex(of: "$") {
            pattern = text[..<dollar]
            var positive: UInt16 = 0, negative: UInt16 = 0
            for option in text[text.index(after: dollar)...].split(separator: ",", omittingEmptySubsequences: false) {
                let name = option.prefix { $0 != "=" }.lowercased()
                switch name {
                case "third-party", "3p", "~first-party", "~1p": rule.party = .third
                case "~third-party", "~3p", "first-party", "1p": rule.party = .first
                case "important": rule.important = true
                case "all": positive |= allTypes
                case "domain", "from":
                    guard option.count > name.count + 1, parseDomains(option.dropFirst(name.count + 1), into: &rule) else { return nil }
                default:
                    if name.hasPrefix("~"), let type = typeOptions[String(name.dropFirst())] {
                        negative |= type.bit
                    } else if let type = typeOptions[name] {
                        positive |= type.bit
                    } else {
                        return nil
                    }
                }
            }
            rule.types = (positive == 0 ? defaultTypes : positive) & ~negative
            guard rule.types != 0 else { return nil }
        }
        if exception && rule.important { return nil }
        // /.../ is a regular expression.
        if pattern.count > 2, pattern.hasPrefix("/"), pattern.hasSuffix("/") { return nil }
        if pattern.hasPrefix("||") {
            rule.anchor = .host
            pattern = pattern.dropFirst(2)
        } else if pattern.hasPrefix("|") {
            rule.anchor = .start
            pattern = pattern.dropFirst()
        }
        if pattern.hasSuffix("|") {
            rule.endAnchor = true
            pattern = pattern.dropLast()
        }
        if rule.anchor == .none { pattern = pattern.drop { $0 == "*" } }
        if !rule.endAnchor { while pattern.hasSuffix("*") { pattern = pattern.dropLast() } }
        // A bare `*` blocks everything; it takes a site list to mean something.
        guard !pattern.isEmpty || rule.anchor != .none || rule.endAnchor || !rule.include.isEmpty else { return nil }
        guard pattern.allSatisfy(\.isASCII) else { return nil }
        rule.pattern = Array(pattern.lowercased().utf8)
        return (rule, exception)
    }

    /// `a.com|~b.com`. Rejects entities (`example.*`) and empty entries.
    static func parseDomains(_ list: Substring, into rule: inout NetworkRule) -> Bool {
        for entry in list.split(separator: "|", omittingEmptySubsequences: false) {
            let negated = entry.hasPrefix("~")
            let site = (negated ? entry.dropFirst() : entry).lowercased()
            guard !site.isEmpty, !site.hasSuffix(".*"), !site.contains("*"), !site.contains("/") else { return false }
            if negated { rule.exclude.append(site) } else { rule.include.append(site) }
        }
        return true
    }

    /// Well-known two-label public suffixes, so `a.co.uk` and `b.co.uk` count as different sites. Not the full
    /// public suffix list: a site under a rarer suffix can look first-party to a neighbor under the same suffix.
    static let twoLabelSuffixes: Set<String> = [
        "co.uk", "org.uk", "ac.uk", "gov.uk", "me.uk", "ltd.uk", "plc.uk", "com.au", "net.au", "org.au", "edu.au",
        "gov.au", "co.nz", "org.nz", "co.jp", "ne.jp", "or.jp", "ac.jp", "co.kr", "or.kr", "com.br", "net.br",
        "com.cn", "net.cn", "org.cn", "com.hk", "com.tw", "com.sg", "com.my", "co.in", "net.in", "org.in", "co.id",
        "co.za", "com.mx", "com.ar", "com.tr", "com.ua", "co.il", "co.th", "com.vn", "com.ph", "com.pk", "com.sa",
        "com.eg", "com.ng", "com.co", "com.pe", "github.io", "herokuapp.com", "vercel.app", "netlify.app",
        "pages.dev", "workers.dev", "web.app", "firebaseapp.com", "appspot.com", "blogspot.com", "cloudfront.net",
        "azurewebsites.net",
    ]

    /// The registrable part of a host (`news.bbc.co.uk` → `bbc.co.uk`); an IP address stays whole.
    static func site(of host: String) -> Substring {
        if host.hasPrefix("[") || host.allSatisfy({ $0.isNumber || $0 == "." }) { return Substring(host) }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count > 2 else { return Substring(host) }
        let lastTwo = labels.suffix(2).joined(separator: ".")
        let keep = twoLabelSuffixes.contains(lastTwo) ? 3 : 2
        let start = labels[labels.count - keep].startIndex
        return host[start...]
    }

    // MARK: Built-in list

    /// Hosts that serve ads or tracking and little else, as EasyList and EasyPrivacy block them.
    public static let defaultRules = """
    ! autoweb built-in list: ad and tracker hosts, used until `adblock update` fetches EasyList and EasyPrivacy.
    ! Ad networks and exchanges
    ||doubleclick.net^
    ||googlesyndication.com^
    ||googleadservices.com^
    ||adservice.google.com^
    ||amazon-adsystem.com^
    ||adnxs.com^
    ||adsrvr.org^
    ||criteo.com^
    ||criteo.net^
    ||taboola.com^
    ||outbrain.com^
    ||rubiconproject.com^
    ||pubmatic.com^
    ||openx.net^
    ||casalemedia.com^
    ||indexww.com^
    ||advertising.com^
    ||bidswitch.net^
    ||smartadserver.com^
    ||adform.net^
    ||teads.tv^
    ||3lift.com^
    ||sharethrough.com^
    ||lijit.com^
    ||sonobi.com^
    ||gumgum.com^
    ||33across.com^
    ||yieldmo.com^
    ||media.net^
    ||serving-sys.com^
    ||spotxchange.com^
    ||springserve.com^
    ||zedo.com^
    ||popads.net^
    ||propellerads.com^
    ||adcolony.com^
    ||moatads.com^
    ||adsafeprotected.com^
    ||doubleverify.com^
    ! Trackers and analytics
    ||google-analytics.com^
    ||googletagmanager.com^$third-party
    ||scorecardresearch.com^
    ||quantserve.com^
    ||demdex.net^
    ||omtrdc.net^
    ||krxd.net^
    ||bluekai.com^
    ||mathtag.com^
    ||rlcdn.com^
    ||agkn.com^
    ||exelator.com^
    ||everesttech.net^
    ||hotjar.com^$third-party
    ||clarity.ms^$third-party
    ||bat.bing.com^
    ||ads-twitter.com^
    ||analytics.twitter.com^
    ||connect.facebook.net^*/fbevents.js
    ||facebook.com/tr^$third-party
    ||static.chartbeat.com^
    ||mixpanel.com^$third-party
    ||segment.io^$third-party
    ! Ad paths on any host
    /pagead/js/adsbygoogle.js
    /pagead/conversion.js
    """
}

// MARK: - Rules

struct NetworkRule: Sendable {
    enum Anchor: Sendable { case none, start, host }
    enum Party: Sendable { case first, third }

    /// Lowercase bytes; `*` is any run of characters and `^` a separator or the end of the address.
    var pattern: [UInt8] = []
    var anchor = Anchor.none
    var endAnchor = false
    var types = FilterList.defaultTypes
    var party: Party?
    /// `$domain=` sites the page must be on, and sites it must not be on.
    var include: [String] = []
    var exclude: [String] = []
    var important = false

    static let star = UInt8(ascii: "*"), caret = UInt8(ascii: "^")

    /// The host a `||host^` filter names in full, so it can sit under that host. Nil when the host is cut short
    /// (`||ads.exam`) or has a wildcard.
    var indexHost: String? {
        guard anchor == .host else { return nil }
        let end = pattern.firstIndex { !Self.isHostByte($0) } ?? pattern.count
        guard end > 0 else { return nil }
        if end == pattern.count { return endAnchor ? String(decoding: pattern[..<end], as: UTF8.self) : nil }
        guard [Self.caret, UInt8(ascii: "/"), UInt8(ascii: ":")].contains(pattern[end]) else { return nil }
        return String(decoding: pattern[..<end], as: UTF8.self)
    }

    /// The longest whole word of the pattern that every matching URL must contain as a whole word; nil when the
    /// pattern has none. Common words lose to any other.
    var indexToken: String? {
        var best: (score: Int, token: String)?
        var i = 0
        while i < pattern.count {
            guard Self.isWordByte(pattern[i]) else { i += 1; continue }
            let start = i
            while i < pattern.count, Self.isWordByte(pattern[i]) { i += 1 }
            let leftOK = start == 0 ? anchor != .none : pattern[start - 1] != Self.star
            let rightOK = i == pattern.count ? endAnchor : pattern[i] != Self.star
            guard leftOK, rightOK else { continue }
            let token = String(decoding: pattern[start..<i], as: UTF8.self)
            let score = (RuleIndex.commonTokens.contains(token) ? 0 : 1000) + token.count
            if score > best?.score ?? -1 { best = (score, token) }
        }
        return best?.token
    }

    func matches(_ request: FilterRequest, hostOffset: Int? = nil) -> Bool {
        guard types & request.typeBit != 0 else { return false }
        if let party, (party == .third) != request.thirdParty { return false }
        if !include.isEmpty || !exclude.isEmpty {
            if let page = request.pageHost {
                if exclude.contains(where: { FilterRequest.host(page, isOn: $0) }) { return false }
                if !include.isEmpty && !include.contains(where: { FilterRequest.host(page, isOn: $0) }) { return false }
            } else if !include.isEmpty {
                return false
            }
        }
        let bytes = request.bytes
        switch anchor {
        case .none: return wildcard(bytes, from: 0, floating: true)
        case .start: return wildcard(bytes, from: 0, floating: false)
        case .host:
            if let hostOffset { return wildcard(bytes, from: hostOffset, floating: false) }
            return request.labelStarts.contains { wildcard(bytes, from: $0, floating: false) }
        }
    }

    /// Matches the pattern at `from`, or anywhere after it when `floating`. One-star backtracking: linear in practice.
    private func wildcard(_ s: [UInt8], from start: Int, floating: Bool) -> Bool {
        var p = 0, i = start
        var back = floating, backP = 0, backI = start
        while true {
            if p == pattern.count {
                if !endAnchor || i == s.count { return true }
            } else {
                let c = pattern[p]
                if c == Self.star {
                    back = true; backP = p + 1; backI = i; p += 1
                    continue
                }
                if i < s.count, c == Self.caret ? Self.isSeparator(s[i]) : c == s[i] {
                    p += 1; i += 1
                    continue
                }
                // ^ also matches the end of the address.
                if i == s.count, c == Self.caret {
                    p += 1
                    continue
                }
            }
            guard back, backI < s.count else { return false }
            backI += 1; i = backI; p = backP
        }
    }

    static func isWordByte(_ b: UInt8) -> Bool {
        (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z")) || (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
    }

    static func isHostByte(_ b: UInt8) -> Bool { isWordByte(b) || b == UInt8(ascii: "-") || b == UInt8(ascii: ".") }

    /// Anything but a letter, digit, `_`, `-`, `.` or `%`.
    static func isSeparator(_ b: UInt8) -> Bool {
        !(isWordByte(b) || (b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z")) || b == UInt8(ascii: "_")
            || b == UInt8(ascii: "-") || b == UInt8(ascii: ".") || b == UInt8(ascii: "%") || b >= 0x80)
    }
}

struct RuleIndex: Sendable {
    private var byHost: [String: [NetworkRule]] = [:]
    private var byToken: [String: [NetworkRule]] = [:]
    private var generic: [NetworkRule] = []

    /// Words in nearly every URL: a filter keyed on one would be checked against nearly every request.
    static let commonTokens: Set<String> = ["http", "https", "www", "com", "net", "org", "js", "html", "php", "cdn", "static"]

    var isEmpty: Bool { byHost.isEmpty && byToken.isEmpty && generic.isEmpty }

    mutating func insert(_ rule: NetworkRule) {
        if let host = rule.indexHost {
            byHost[host, default: []].append(rule)
        } else if let token = rule.indexToken {
            byToken[token, default: []].append(rule)
        } else {
            generic.append(rule)
        }
    }

    func matches(_ request: FilterRequest) -> Bool {
        if !byHost.isEmpty {
            for start in request.labelStarts {
                let suffix = String(decoding: request.bytes[start..<request.hostEnd], as: UTF8.self)
                if let rules = byHost[suffix], rules.contains(where: { $0.matches(request, hostOffset: start) }) { return true }
            }
        }
        if !byToken.isEmpty {
            for token in request.tokens {
                if let rules = byToken[token], rules.contains(where: { $0.matches(request) }) { return true }
            }
        }
        return generic.contains { $0.matches(request) }
    }
}

// MARK: - Requests

struct FilterRequest {
    /// The lowercased URL.
    let bytes: [UInt8]
    let hostEnd: Int
    /// Where the host and each of its parent domains start: `a.b.com` gives the offsets of `a.`, `b.` and `com`.
    let labelStarts: [Int]
    let tokens: Set<String>
    let typeBit: UInt16
    let pageHost: String?
    let thirdParty: Bool

    /// Nil for an address that is not http, https, ws or wss: nothing else goes to an ad server.
    init?(url: String, pageURL: String?, type: FilterResourceType) {
        let bytes = Array(url.lowercased().utf8)
        guard let (hostStart, hostEnd) = Self.hostRange(bytes) else { return nil }
        let host = String(decoding: bytes[hostStart..<hostEnd], as: UTF8.self)
        self.bytes = bytes
        self.hostEnd = hostEnd
        var starts = [hostStart]
        if bytes[hostStart] != UInt8(ascii: "[") {
            for i in hostStart..<hostEnd where bytes[i] == UInt8(ascii: ".") && i + 1 < hostEnd { starts.append(i + 1) }
        }
        labelStarts = starts
        var tokens: Set<String> = []
        var i = 0
        while i < bytes.count {
            guard NetworkRule.isWordByte(bytes[i]) else { i += 1; continue }
            let start = i
            while i < bytes.count, NetworkRule.isWordByte(bytes[i]) { i += 1 }
            tokens.insert(String(decoding: bytes[start..<i], as: UTF8.self))
        }
        self.tokens = tokens
        typeBit = type.bit
        pageHost = pageURL.flatMap { page in
            let pageBytes = Array(page.lowercased().utf8)
            return Self.hostRange(pageBytes).map { String(decoding: pageBytes[$0.0..<$0.1], as: UTF8.self) }
        }
        thirdParty = pageHost.map { FilterList.site(of: $0) != FilterList.site(of: host) } ?? false
    }

    /// The host's byte range: after `scheme://` and any `user@`, before the port, path, query or fragment.
    static func hostRange(_ b: [UInt8]) -> (Int, Int)? {
        guard let colon = b.firstIndex(of: UInt8(ascii: ":")) else { return nil }
        let scheme = String(decoding: b[..<colon], as: UTF8.self)
        guard ["http", "https", "ws", "wss"].contains(scheme), b.count > colon + 2,
              b[colon + 1] == UInt8(ascii: "/"), b[colon + 2] == UInt8(ascii: "/") else { return nil }
        let authorityStart = colon + 3
        let authorityEnd = b[authorityStart...].firstIndex { "/?#".utf8.contains($0) } ?? b.count
        var start = authorityStart
        if let at = b[authorityStart..<authorityEnd].lastIndex(of: UInt8(ascii: "@")) { start = at + 1 }
        var end = authorityEnd
        if start < end, b[start] == UInt8(ascii: "[") {
            if let close = b[start..<end].firstIndex(of: UInt8(ascii: "]")) { end = close + 1 }
        } else if let port = b[start..<end].firstIndex(of: UInt8(ascii: ":")) {
            end = port
        }
        // A trailing dot names the same host.
        if end > start, b[end - 1] == UInt8(ascii: "."), end - 1 > start { end -= 1 }
        return end > start ? (start, end) : nil
    }

    /// `host` is `site` or one of its subdomains, on a dot boundary so `x.com` does not match `dropbox.com`.
    static func host(_ host: String, isOn site: String) -> Bool {
        host == site || host.hasSuffix("." + site)
    }
}
