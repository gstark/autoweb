import Foundation

/// Parsed target selector grammar, the only parser of it: page scripts receive the parsed form as JSON.
/// Snapshot ref (`e12` or frame-prefixed `f1_e12`), `role=button[name="Save"]`, `role=heading[level=2]`,
/// `text=Save` (case-insensitive substring), `text="Save"` (exact), or CSS selector, with optional `>> nth=N`.
public struct TargetSelector: Codable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case ref(String)
        case role(role: String, name: String?, level: Int?)
        case text(value: String, exact: Bool)
        case css(String)
    }

    /// Why an empty target fails.
    public static let emptyTarget = "the target is empty (an unset shell variable?); use a ref from snapshot (e12), role=…, text=… or CSS"

    public let kind: Kind
    public let nth: Int?

    public init(kind: Kind, nth: Int? = nil) {
        self.kind = kind
        self.nth = nth
    }

    private static let nthRegex = try! NSRegularExpression(pattern: #"\s*>>\s*nth=(-?[0-9]+)\s*$"#)
    private static let nthMalformedRegex = try! NSRegularExpression(pattern: #"\s*>>\s*nth\b"#)
    private static let refRegex = try! NSRegularExpression(pattern: #"^(?:[A-Za-z0-9_-]+_)?e[0-9]+$"#)
    private static let roleFilterRegex = try! NSRegularExpression(pattern: #"^\[(name|level)\*?=(?:"([^"]*)"|'([^']*)'|([^\]]*))\]"#)
    private static let intRegex = try! NSRegularExpression(pattern: #"^-?[0-9]+$"#)

    private static func firstMatch(_ regex: NSRegularExpression, in s: String) -> NSTextCheckingResult? {
        regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s))
    }

    public static func parse(_ raw: String) throws -> TargetSelector {
        var base = raw
        var nth: Int?

        if let match = firstMatch(nthRegex, in: raw), let whole = Range(match.range, in: raw),
           let digits = Range(match.range(at: 1), in: raw) {
            guard let parsed = Int(raw[digits]) else {
                throw Failure("invalid selector \(raw): use >> nth=N with an integer N")
            }
            nth = parsed
            base = String(raw[..<whole.lowerBound])
        } else if firstMatch(nthMalformedRegex, in: raw) != nil {
            throw Failure("invalid selector \(raw): use >> nth=N with an integer N")
        }

        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw Failure("invalid selector \(JSLiteral.string(raw)): \(emptyTarget)")
        }

        if firstMatch(refRegex, in: trimmed) != nil {
            return TargetSelector(kind: .ref(trimmed), nth: nth)
        }

        if trimmed.hasPrefix("role=") {
            return TargetSelector(kind: try parseRole(trimmed), nth: nth)
        }

        if trimmed.hasPrefix("text=") {
            let rest = String(trimmed.dropFirst(5))
            let exact = rest.count >= 2 && rest.hasPrefix("\"") && rest.hasSuffix("\"")
            let value = exact ? String(rest.dropFirst().dropLast()) : rest
            // Whitespace alone has nothing to search for, quoted or not.
            guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw Failure("invalid selector \(raw): text= requires a value")
            }
            return TargetSelector(kind: .text(value: value, exact: exact), nth: nth)
        }

        return TargetSelector(kind: .css(trimmed), nth: nth)
    }

    private static func parseRole(_ selector: String) throws -> Kind {
        let usage = "invalid selector \(selector): use role=button, role=button[name=\"Save\"] or role=heading[level=2]"
        let afterPrefix = selector.dropFirst(5)
        let roleName = String(afterPrefix.prefix { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
        guard !roleName.isEmpty else { throw Failure(usage) }
        var rest = String(afterPrefix.dropFirst(roleName.count))
        var name: String?
        var level: Int?

        while !rest.isEmpty {
            guard let match = firstMatch(roleFilterRegex, in: rest),
                  let keyRange = Range(match.range(at: 1), in: rest),
                  let fullRange = Range(match.range, in: rest) else {
                throw Failure(usage)
            }
            let value = (2...4).lazy.compactMap { Range(match.range(at: $0), in: rest) }.first.map { String(rest[$0]) } ?? ""
            if rest[keyRange] == "name" {
                name = value
            } else {
                // `Int` alone takes "+2"; the page's grammar never did.
                guard firstMatch(intRegex, in: value) != nil, let n = Int(value) else {
                    throw Failure("invalid selector \(selector): level must be an integer")
                }
                level = n
            }
            rest = String(rest[fullRange.upperBound...])
        }

        return .role(role: roleName, name: name, level: level)
    }

    // MARK: Codable

    /// Flat JSON that page scripts read directly: `{"kind":"role","role":"button","name":"Save","nth":0}`.
    private enum CodingKeys: String, CodingKey {
        case kind, ref, role, name, level, value, exact, selector, nth
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        nth = try c.decodeIfPresent(Int.self, forKey: .nth)
        switch try c.decode(String.self, forKey: .kind) {
        case "ref":
            kind = .ref(try c.decode(String.self, forKey: .ref))
        case "role":
            kind = .role(role: try c.decode(String.self, forKey: .role), name: try c.decodeIfPresent(String.self, forKey: .name),
                         level: try c.decodeIfPresent(Int.self, forKey: .level))
        case "text":
            kind = .text(value: try c.decode(String.self, forKey: .value), exact: try c.decode(Bool.self, forKey: .exact))
        case "css":
            kind = .css(try c.decode(String.self, forKey: .selector))
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "unknown selector kind \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch kind {
        case .ref(let ref):
            try c.encode("ref", forKey: .kind)
            try c.encode(ref, forKey: .ref)
        case .role(let role, let name, let level):
            try c.encode("role", forKey: .kind)
            try c.encode(role, forKey: .role)
            try c.encodeIfPresent(name, forKey: .name)
            try c.encodeIfPresent(level, forKey: .level)
        case .text(let value, let exact):
            try c.encode("text", forKey: .kind)
            try c.encode(value, forKey: .value)
            try c.encode(exact, forKey: .exact)
        case .css(let selector):
            try c.encode("css", forKey: .kind)
            try c.encode(selector, forKey: .selector)
        }
        try c.encodeIfPresent(nth, forKey: .nth)
    }
}
