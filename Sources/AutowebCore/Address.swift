import Foundation

public enum Address {
    /// Schemes that run code or render attacker-chosen content in the page's place. `eval` is the way to run script.
    static let refusedSchemes: Set<String> = ["javascript", "data", "vbscript"]

    /// Accepts what people type: full URLs, absolute paths, `localhost:3000/x`, `192.168.1.5:8080`, `[::1]:8080`,
    /// `user:pass@example.com`, `example.com`. Local hosts and IP addresses get http, everything else https.
    public static func url(_ text: String) throws -> URL {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { throw Failure("missing url") }
        if text.hasPrefix("/") { return URL(fileURLWithPath: text) }
        let hostPort = text.range(of: #"^([^:/?#\s\[]+|\[[^\]]*\]):\d+([/?#]|$)"#, options: .regularExpression) != nil
        // `user:pass@host` without `://` carries userinfo rather than a URL scheme (except `mailto:user@host`).
        let userinfoHost = !text.contains("://")
            && text.range(of: #"^[^/?#\s@]+:[^/?#\s@]*@[^/?#\s]+"#, options: .regularExpression) != nil
        if !hostPort, let colon = text.range(of: #"^[a-zA-Z][a-zA-Z0-9+.-]*:"#, options: .regularExpression) {
            let scheme = text[..<text.index(before: colon.upperBound)].lowercased()
            if refusedSchemes.contains(scheme) { throw Failure("\(scheme): URLs are not allowed; use eval") }
            if !userinfoHost || scheme == "mailto" {
                guard let url = URL(string: text) else { throw Failure("bad url \(text)") }
                return url
            }
        }
        let host = hostOf(text)
        guard !host.isEmpty, let url = URL(string: (isLocal(host) ? "http://" : "https://") + text) else { throw Failure("bad url \(text)") }
        return url
    }

    /// `scheme://host[:port]` as JS `location.origin` spells it, default ports left out; nil for an opaque origin.
    public static func webOrigin(scheme: String, host: String, port: Int?) -> String? {
        let scheme = scheme.lowercased(), host = host.lowercased()
        guard !scheme.isEmpty, !host.isEmpty else { return nil }
        let shownHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let defaultPort = scheme == "https" ? 443 : scheme == "http" ? 80 : nil
        return "\(scheme)://\(shownHost)" + (port.flatMap { $0 > 0 && $0 != defaultPort ? ":\($0)" : nil } ?? "")
    }

    /// Whether a cookie's domain matches a `--domain` filter: the same host or a subdomain, on a dot boundary so
    /// `x.com` does not match `dropbox.com`.
    public static func cookieDomain(_ domain: String, matches filter: String) -> Bool {
        Domain.hostMatches(domain, domain: filter)
    }

    static func hostOf(_ text: String) -> String {
        let authority = text.prefix { !"/?#".contains($0) }
        let hostPart: Substring
        if let at = authority.lastIndex(of: "@") {
            hostPart = authority[authority.index(after: at)...]
        } else {
            hostPart = authority
        }
        if hostPart.hasPrefix("[") {
            return String(hostPart.prefix { $0 != "]" }) + "]"
        }
        return hostPart.prefix { $0 != ":" }.lowercased()
    }

    static func isLocal(_ host: String) -> Bool {
        let normalized = Domain.normalizeHost(host)
        return Domain.hostMatches(normalized, domain: "localhost")
            || normalized.hasSuffix(".local")
            || Domain.isIPAddress(normalized)
    }
}
