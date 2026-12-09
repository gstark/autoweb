import Darwin
import Foundation

/// Host normalization, IP detection, dot-boundary matching, and registrable domain (eTLD+1) resolution backed by a
/// single authoritative multi-label Public Suffix List.
public enum Domain {
    /// Public suffixes of more than one label, from the Public Suffix List. A host under a suffix left out here gets
    /// its last two labels as its registrable domain.
    public static let multiLabelSuffixes: Set<String> = [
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

    /// Lowercases `host`, strips trailing dots, and removes surrounding `[...]` IPv6 brackets.
    public static func normalizeHost(_ host: String) -> String {
        var value = host.lowercased()
        while value.hasSuffix(".") { value.removeLast() }
        if value.hasPrefix("[") && value.hasSuffix("]") {
            value = String(value.dropFirst().dropLast())
        }
        return value
    }

    /// True when `host` is an IPv4 dotted-decimal or IPv6 colon-hex address (with or without `[...]` brackets or zone).
    public static func isIPAddress(_ host: String) -> Bool {
        let normalized = normalizeHost(host)
        guard !normalized.isEmpty else { return false }
        if normalized.contains(":") {
            let bare = String(normalized.split(separator: "%", maxSplits: 1).first ?? Substring(normalized))
            var addr6 = in6_addr()
            return bare.withCString { inet_pton(AF_INET6, $0, &addr6) } == 1
        }
        var addr4 = in_addr()
        return normalized.withCString { inet_pton(AF_INET, $0, &addr4) } == 1
    }

    /// True when `host` equals `domain` or is a subdomain of it on a dot boundary (`x.com` never matches `dropbox.com`).
    public static func hostMatches(_ host: String, domain: String) -> Bool {
        let h = normalizeHost(host).drop { $0 == "." }
        let d = normalizeHost(domain).drop { $0 == "." }
        guard !h.isEmpty, !d.isEmpty else { return false }
        return h == d || h.hasSuffix("." + d)
    }

    /// The registrable domain (eTLD+1) of `host`: `news.bbc.co.uk` -> `bbc.co.uk`.
    /// IP addresses, `localhost`, `.localhost`, and one-label hosts stay whole.
    public static func registrableDomain(of host: String) -> String {
        let host = normalizeHost(host)
        if isIPAddress(host) || host == "localhost" || host.hasSuffix(".localhost") { return host }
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
}
