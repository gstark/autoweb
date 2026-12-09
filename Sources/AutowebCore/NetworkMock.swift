import Foundation

/// One `net mock`: the requests it matches and what it answers or changes.
///
/// A pattern without `*` or `?` matches any URL that contains it. A pattern with them is a glob, where `*` is any run
/// of characters and `?` is one character:
/// - A glob that starts with `*` or contains `://` must match the whole URL: `*.png` matches URLs that end in `.png`,
///   and `https://api.example/*` matches URLs that start with `https://api.example/`.
/// - Any other glob may match anywhere in the URL: `api/v?/` matches `https://x.example/api/v2/users`.
public struct NetworkMock: Sendable, Equatable {
    public struct Header: Sendable, Equatable {
        public let name: String
        public let value: String

        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }
    }

    public let pattern: String
    public let status: Int?
    public let body: String?
    public let contentType: String?
    public let headers: [Header]
    public let removeHeaders: [String]
    private let regex: NSRegularExpression?

    public init(pattern: String, status: Int? = nil, body: String? = nil, contentType: String? = nil,
                headers: [Header] = [], removeHeaders: [String] = []) {
        self.pattern = pattern
        self.status = status
        self.body = body
        self.contentType = contentType
        self.headers = headers
        self.removeHeaders = removeHeaders
        self.regex = Self.compileGlob(pattern)
    }

    /// A mock that removes headers, or only adds headers, changes the real response, so it needs the origin's reply.
    /// Any other mock answers on its own and the request never reaches the origin.
    public var isResponseStage: Bool {
        !removeHeaders.isEmpty || (body == nil && status == nil && contentType == nil && !headers.isEmpty)
    }

    public func matches(_ url: String) -> Bool {
        if let regex {
            return regex.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil
        }
        return url.contains(pattern)
    }

    /// One line for `net mocks`.
    public var summary: String {
        var parts: [String] = []
        if isResponseStage {
            if let status { parts.append("status \(status)") }
            if let contentType { parts.append(contentType) }
            if !headers.isEmpty { parts.append("+\(headers.count) header(s)") }
            if !removeHeaders.isEmpty { parts.append("remove \(removeHeaders.joined(separator: ", "))") }
            if let body { parts.append("\(body.utf8.count) bytes") }
            return "- \(pattern) [response] => \(parts.joined(separator: ", "))"
        }
        parts.append("\(status ?? 200)")
        if let contentType { parts.append(contentType) }
        if let body { parts.append("\(body.utf8.count) bytes") }
        if !headers.isEmpty { parts.append("+\(headers.count) header(s)") }
        return "- \(pattern) => \(parts.joined(separator: ", "))"
    }

    public static func == (lhs: NetworkMock, rhs: NetworkMock) -> Bool {
        // The regex follows from the pattern.
        lhs.pattern == rhs.pattern && lhs.status == rhs.status && lhs.body == rhs.body && lhs.contentType == rhs.contentType
            && lhs.headers == rhs.headers && lhs.removeHeaders == rhs.removeHeaders
    }

    /// nil for a plain pattern, which matches as a substring. See the type's comment for the anchoring rules.
    private static func compileGlob(_ pattern: String) -> NSRegularExpression? {
        guard pattern.contains("*") || pattern.contains("?") else { return nil }
        let whole = pattern.hasPrefix("*") || pattern.contains("://")
        var regex = whole ? "^" : ""
        for char in pattern {
            switch char {
            case "*": regex += ".*"
            case "?": regex += "."
            default: regex += NSRegularExpression.escapedPattern(for: String(char))
            }
        }
        if whole { regex += "$" }
        return try? NSRegularExpression(pattern: regex)
    }
}
