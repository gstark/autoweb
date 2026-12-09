import Foundation

/// HAR 1.2 (HTTP Archive) model and serializer for `autoweb net export`.
public enum HAR {
    /// Recorded HTTP/WebSocket transaction converted into a HAR 1.2 entry.
    public struct Record: Sendable, Equatable {
        public var startedAt: Date
        public var finishedAt: Date?
        public var method: String
        public var url: String
        public var httpProtocol: String?
        public var requestHeaders: [String: String]
        public var requestBody: String?
        public var status: Int?
        public var statusText: String?
        public var responseHeaders: [String: String]
        public var mimeType: String?
        public var responseBody: String?
        public var responseBodyEncoding: String?
        public var responseBodyDecodedSize: Int?
        public var encodedDataLength: Int?

        public init(
            startedAt: Date,
            finishedAt: Date? = nil,
            method: String,
            url: String,
            httpProtocol: String? = nil,
            requestHeaders: [String: String] = [:],
            requestBody: String? = nil,
            status: Int? = nil,
            statusText: String? = nil,
            responseHeaders: [String: String] = [:],
            mimeType: String? = nil,
            responseBody: String? = nil,
            responseBodyEncoding: String? = nil,
            responseBodyDecodedSize: Int? = nil,
            encodedDataLength: Int? = nil
        ) {
            self.startedAt = startedAt
            self.finishedAt = finishedAt
            self.method = method
            self.url = url
            self.httpProtocol = httpProtocol
            self.requestHeaders = requestHeaders
            self.requestBody = requestBody
            self.status = status
            self.statusText = statusText
            self.responseHeaders = responseHeaders
            self.mimeType = mimeType
            self.responseBody = responseBody
            self.responseBodyEncoding = responseBodyEncoding
            self.responseBodyDecodedSize = responseBodyDecodedSize
            self.encodedDataLength = encodedDataLength
        }
    }

    public struct Archive: Codable, Sendable, Equatable {
        public var log: Log

        public init(log: Log) {
            self.log = log
        }
    }

    public struct Log: Codable, Sendable, Equatable {
        public var version: String
        public var creator: Creator
        public var entries: [Entry]

        public init(version: String = "1.2", creator: Creator, entries: [Entry]) {
            self.version = version
            self.creator = creator
            self.entries = entries
        }
    }

    public struct Creator: Codable, Sendable, Equatable {
        public var name: String
        public var version: String

        public init(name: String = "autoweb", version: String = Autoweb.version) {
            self.name = name
            self.version = version
        }
    }

    public struct NameValue: Codable, Sendable, Equatable {
        public var name: String
        public var value: String

        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }
    }

    public struct Cookie: Codable, Sendable, Equatable {
        public var name: String
        public var value: String

        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }
    }

    public struct PostData: Codable, Sendable, Equatable {
        public var mimeType: String
        public var text: String

        public init(mimeType: String, text: String) {
            self.mimeType = mimeType
            self.text = text
        }
    }

    public struct Request: Codable, Sendable, Equatable {
        public var method: String
        public var url: String
        public var httpVersion: String
        public var cookies: [Cookie]
        public var headers: [NameValue]
        public var queryString: [NameValue]
        public var headersSize: Int
        public var bodySize: Int
        public var postData: PostData?

        public init(
            method: String,
            url: String,
            httpVersion: String,
            cookies: [Cookie],
            headers: [NameValue],
            queryString: [NameValue],
            headersSize: Int,
            bodySize: Int,
            postData: PostData? = nil
        ) {
            self.method = method
            self.url = url
            self.httpVersion = httpVersion
            self.cookies = cookies
            self.headers = headers
            self.queryString = queryString
            self.headersSize = headersSize
            self.bodySize = bodySize
            self.postData = postData
        }
    }

    public struct Content: Codable, Sendable, Equatable {
        public var size: Int
        public var mimeType: String
        public var text: String?
        public var encoding: String?

        public init(size: Int, mimeType: String, text: String? = nil, encoding: String? = nil) {
            self.size = size
            self.mimeType = mimeType
            self.text = text
            self.encoding = encoding
        }
    }

    public struct Response: Codable, Sendable, Equatable {
        public var status: Int
        public var statusText: String
        public var httpVersion: String
        public var cookies: [Cookie]
        public var headers: [NameValue]
        public var content: Content
        public var redirectURL: String
        public var headersSize: Int
        public var bodySize: Int

        public init(
            status: Int,
            statusText: String,
            httpVersion: String,
            cookies: [Cookie],
            headers: [NameValue],
            content: Content,
            redirectURL: String,
            headersSize: Int,
            bodySize: Int
        ) {
            self.status = status
            self.statusText = statusText
            self.httpVersion = httpVersion
            self.cookies = cookies
            self.headers = headers
            self.content = content
            self.redirectURL = redirectURL
            self.headersSize = headersSize
            self.bodySize = bodySize
        }
    }

    public struct Cache: Codable, Sendable, Equatable {
        public init() {}
    }

    public struct Timings: Codable, Sendable, Equatable {
        public var send: Double
        public var wait: Double
        public var receive: Double

        public init(send: Double = 0, wait: Double, receive: Double = 0) {
            self.send = send
            self.wait = wait
            self.receive = receive
        }
    }

    public struct Entry: Codable, Sendable, Equatable {
        public var startedDateTime: String
        public var time: Double
        public var request: Request
        public var response: Response
        public var cache: Cache
        public var timings: Timings

        public init(
            startedDateTime: String,
            time: Double,
            request: Request,
            response: Response,
            cache: Cache = Cache(),
            timings: Timings
        ) {
            self.startedDateTime = startedDateTime
            self.time = time
            self.request = request
            self.response = response
            self.cache = cache
            self.timings = timings
        }
    }

    /// Builds a HAR 1.2 archive from recorded network entries, masking any secrets tracked by `redactor`.
    public static func build(
        records: [Record],
        creatorVersion: String = Autoweb.version,
        redactor: SecretRedactor = SecretRedactor([])
    ) -> Archive {
        build(records: records, creatorVersion: creatorVersion) { redactor.hide(in: $0) }
    }

    /// Builds a HAR 1.2 archive from recorded network entries using a custom redaction function.
    public static func build(
        records: [Record],
        creatorVersion: String = Autoweb.version,
        redact: (String) -> String
    ) -> Archive {
        let entries = records.map { makeEntry($0, redact: redact) }
        return Archive(log: Log(version: "1.2", creator: Creator(name: "autoweb", version: creatorVersion), entries: entries))
    }

    /// Serializes a HAR 1.2 archive into formatted UTF-8 JSON.
    public static func encode(_ archive: Archive) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(archive)
    }

    /// Builds and serializes a HAR 1.2 archive into formatted UTF-8 JSON.
    public static func encode(
        records: [Record],
        creatorVersion: String = Autoweb.version,
        redactor: SecretRedactor = SecretRedactor([])
    ) throws -> Data {
        try encode(build(records: records, creatorVersion: creatorVersion, redactor: redactor))
    }

    // MARK: Private helpers

    private static let isoDateStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .gmt)

    private static func makeEntry(_ record: Record, redact: (String) -> String) -> Entry {
        let version = httpVersion(from: record.httpProtocol)
        let timeMs = durationMs(startedAt: record.startedAt, finishedAt: record.finishedAt)

        // Parse query parameters and cookies before redaction so "<hidden>" never breaks URL/header parsing.
        let query = queryString(from: record.url, redact: redact)
        let reqCookies = requestCookies(from: record.requestHeaders, redact: redact)
        let reqHeaders = headerList(from: record.requestHeaders, splitSetCookie: false, redact: redact)

        let postData: PostData?
        let reqBodySize: Int
        if let rawBody = record.requestBody {
            let redactedBody = redact(rawBody)
            let mime = headerValue("content-type", in: record.requestHeaders).map(redact) ?? ""
            postData = PostData(mimeType: mime, text: redactedBody)
            reqBodySize = redactedBody.utf8.count
        } else {
            postData = nil
            reqBodySize = 0
        }

        let harRequest = Request(
            method: record.method,
            url: redact(record.url),
            httpVersion: version,
            cookies: reqCookies,
            headers: reqHeaders,
            queryString: query,
            headersSize: -1,
            bodySize: reqBodySize,
            postData: postData
        )

        let status = record.status ?? 0
        let statusText = redact(record.statusText ?? "")
        let resCookies = responseCookies(from: record.responseHeaders, redact: redact)
        let resHeaders = headerList(from: record.responseHeaders, splitSetCookie: true, redact: redact)
        let mimeType = redact(record.mimeType ?? headerValue("content-type", in: record.responseHeaders) ?? "")
        let redirectURL = (300...399).contains(status)
            ? (headerValue("location", in: record.responseHeaders).map(redact) ?? "")
            : ""

        let knownEncoded = record.encodedDataLength.flatMap { $0 >= 0 ? $0 : nil }
        let content: Content
        let resBodySize: Int
        if let rawBody = record.responseBody {
            if record.responseBodyEncoding == "base64" {
                let decodedSize = record.responseBodyDecodedSize ?? Data(base64Encoded: rawBody)?.count ?? 0
                content = Content(size: decodedSize, mimeType: mimeType, text: rawBody, encoding: "base64")
                resBodySize = knownEncoded ?? decodedSize
            } else {
                let redactedBody = redact(rawBody)
                let size = redactedBody.utf8.count
                content = Content(size: size, mimeType: mimeType, text: redactedBody, encoding: nil)
                resBodySize = redactedBody == rawBody ? (knownEncoded ?? size) : size
            }
        } else {
            content = Content(size: knownEncoded ?? 0, mimeType: mimeType, text: nil, encoding: nil)
            resBodySize = knownEncoded ?? -1
        }

        let harResponse = Response(
            status: status,
            statusText: statusText,
            httpVersion: version,
            cookies: resCookies,
            headers: resHeaders,
            content: content,
            redirectURL: redirectURL,
            headersSize: -1,
            bodySize: resBodySize
        )

        return Entry(
            startedDateTime: record.startedAt.formatted(isoDateStyle),
            time: timeMs,
            request: harRequest,
            response: harResponse,
            cache: Cache(),
            timings: Timings(send: 0, wait: timeMs, receive: 0)
        )
    }

    private static func durationMs(startedAt: Date, finishedAt: Date?) -> Double {
        guard let finishedAt else { return 0 }
        let ms = max(0.0, finishedAt.timeIntervalSince(startedAt) * 1000.0)
        return (ms * 1000.0).rounded() / 1000.0
    }

    private static func httpVersion(from raw: String?) -> String {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return "HTTP/1.1"
        }
        switch raw.lowercased() {
        case "h2", "http/2", "http/2.0": return "HTTP/2.0"
        case "h3", "http/3", "http/3.0": return "HTTP/3"
        case "http/1.0": return "HTTP/1.0"
        case "http/1.1": return "HTTP/1.1"
        default: return raw.uppercased()
        }
    }

    private static func headerValue(_ lowerName: String, in headers: [String: String]) -> String? {
        headers.first { $0.key.lowercased() == lowerName }?.value
    }

    private static func headerList(from headers: [String: String], splitSetCookie: Bool, redact: (String) -> String) -> [NameValue] {
        let sorted = headers.sorted {
            let lhs = $0.key.lowercased()
            let rhs = $1.key.lowercased()
            return lhs == rhs ? $0.key < $1.key : lhs < rhs
        }
        var out: [NameValue] = []
        out.reserveCapacity(sorted.count)
        for (name, value) in sorted {
            if splitSetCookie && name.lowercased() == "set-cookie" && value.contains("\n") {
                for line in value.split(whereSeparator: \.isNewline) where !line.isEmpty {
                    out.append(NameValue(name: redact(name), value: redact(String(line))))
                }
            } else {
                out.append(NameValue(name: redact(name), value: redact(value)))
            }
        }
        return out
    }

    private static func queryString(from rawURL: String, redact: (String) -> String) -> [NameValue] {
        guard let items = URLComponents(string: rawURL)?.queryItems else { return [] }
        return items.map { NameValue(name: redact($0.name), value: redact($0.value ?? "")) }
    }

    private static func requestCookies(from headers: [String: String], redact: (String) -> String) -> [Cookie] {
        guard let raw = headerValue("cookie", in: headers), !raw.isEmpty else { return [] }
        var cookies: [Cookie] = []
        for part in raw.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            if let eq = trimmed.firstIndex(of: "=") {
                let name = trimmed[..<eq].trimmingCharacters(in: .whitespaces)
                let value = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                if !name.isEmpty {
                    cookies.append(Cookie(name: redact(name), value: redact(value)))
                }
            } else {
                cookies.append(Cookie(name: redact(trimmed), value: ""))
            }
        }
        return cookies
    }

    private static func responseCookies(from headers: [String: String], redact: (String) -> String) -> [Cookie] {
        guard let raw = headerValue("set-cookie", in: headers), !raw.isEmpty else { return [] }
        var cookies: [Cookie] = []
        for line in raw.split(whereSeparator: \.isNewline) {
            let firstSegment = line.split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
            let trimmed = firstSegment.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, let eq = trimmed.firstIndex(of: "=") else { continue }
            let name = trimmed[..<eq].trimmingCharacters(in: .whitespaces)
            let value = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty {
                cookies.append(Cookie(name: redact(name), value: redact(value)))
            }
        }
        return cookies
    }
}
