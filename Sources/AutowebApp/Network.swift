import AutowebCore
import Foundation

struct NetworkEntry {
    let id: Int
    let cdpRequestID: String
    var method: String
    var url: String
    var resourceType: String
    var requestHeaders: [String: String]
    var requestBody: String?
    var status: Int?
    var statusText: String?
    var responseHeaders: [String: String]
    var mimeType: String?
    var errorText: String?
    var finished: Bool

    var statusLabel: String {
        if let errorText { return "failed: \(errorText)" }
        if let status { return String(status) }
        return "pending"
    }

    var summaryLine: String {
        "\(id). [\(statusLabel)] [\(resourceType)] \(method) \(url)"
    }
}

struct NetworkMock {
    let pattern: String
    let status: Int?
    let body: String?
    let contentType: String?
    let headers: [(name: String, value: String)]
    let removeHeaders: [String]
    private let regex: NSRegularExpression?

    /// Header removal or response-header-only modification intercepts at the Response stage; body/status mocks fulfill
    /// at Request stage without hitting the origin server.
    var isResponseStage: Bool {
        !removeHeaders.isEmpty || (body == nil && status == nil && contentType == nil && !headers.isEmpty)
    }

    init(pattern: String, status: Int?, body: String?, contentType: String?,
         headers: [(name: String, value: String)], removeHeaders: [String]) {
        self.pattern = pattern
        self.status = status
        self.body = body
        self.contentType = contentType
        self.headers = headers
        self.removeHeaders = removeHeaders
        self.regex = Self.compileGlob(pattern)
    }

    func matches(_ url: String) -> Bool {
        if let regex {
            return regex.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil
        }
        return url.contains(pattern)
    }

    var summary: String {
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

    private static func compileGlob(_ pattern: String) -> NSRegularExpression? {
        guard pattern.contains("*") || pattern.contains("?") else { return nil }
        var regex = ""
        let anchorStart = pattern.hasPrefix("*") || pattern.contains("://")
        if anchorStart { regex += "^" }
        for char in pattern {
            switch char {
            case "*": regex += ".*"
            case "?": regex += "."
            default: regex += NSRegularExpression.escapedPattern(for: String(char))
            }
        }
        if anchorStart || pattern.hasSuffix("*") { regex += "$" }
        return try? NSRegularExpression(pattern: regex)
    }
}

extension TabSession {
    private static let maxNetworkEntries = 2000

    func recordNetwork(_ method: String, _ params: JSONObject) {
        switch method {
        case "Network.requestWillBeSent":
            guard let cdpID = params["requestId"] as? String,
                  let req = params["request"] as? JSONObject,
                  let url = req["url"] as? String else { return }
            if let redirect = params["redirectResponse"] as? JSONObject,
               let prevID = networkByCDPID[cdpID],
               let prevIdx = networkRequests.firstIndex(where: { $0.id == prevID }) {
                applyResponse(redirect, to: &networkRequests[prevIdx])
                networkRequests[prevIdx].finished = true
            }
            let entryID = nextNetworkID
            nextNetworkID += 1
            let entry = NetworkEntry(
                id: entryID,
                cdpRequestID: cdpID,
                method: req["method"] as? String ?? "GET",
                url: url,
                resourceType: params["type"] as? String ?? "Other",
                requestHeaders: Self.stringHeaders(req["headers"]),
                requestBody: req["postData"] as? String,
                status: nil,
                statusText: nil,
                responseHeaders: [:],
                mimeType: nil,
                errorText: nil,
                finished: false
            )
            appendNetworkEntry(entry)

        case "Network.requestWillBeSentExtraInfo":
            guard let cdpID = params["requestId"] as? String,
                  let idx = networkIndex(forCDPID: cdpID) else { return }
            Self.mergeHeaders(Self.stringHeaders(params["headers"]), into: &networkRequests[idx].requestHeaders)

        case "Network.responseReceived":
            guard let cdpID = params["requestId"] as? String,
                  let response = params["response"] as? JSONObject,
                  let idx = networkIndex(forCDPID: cdpID) else { return }
            if let type = params["type"] as? String, !type.isEmpty {
                networkRequests[idx].resourceType = type
            }
            applyResponse(response, to: &networkRequests[idx])

        case "Network.responseReceivedExtraInfo":
            guard let cdpID = params["requestId"] as? String,
                  let idx = networkIndex(forCDPID: cdpID) else { return }
            if let status = params["statusCode"] as? Int, networkRequests[idx].status == nil {
                networkRequests[idx].status = status
            }
            Self.mergeHeaders(Self.stringHeaders(params["headers"]), into: &networkRequests[idx].responseHeaders)

        case "Network.loadingFinished":
            guard let cdpID = params["requestId"] as? String,
                  let idx = networkIndex(forCDPID: cdpID) else { return }
            networkRequests[idx].finished = true

        case "Network.loadingFailed":
            guard let cdpID = params["requestId"] as? String,
                  let idx = networkIndex(forCDPID: cdpID) else { return }
            networkRequests[idx].errorText = params["errorText"] as? String ?? "failed"
            networkRequests[idx].finished = true

        case "Network.webSocketCreated":
            guard let cdpID = params["requestId"] as? String,
                  let url = params["url"] as? String else { return }
            let entryID = nextNetworkID
            nextNetworkID += 1
            let entry = NetworkEntry(
                id: entryID,
                cdpRequestID: cdpID,
                method: "GET",
                url: url,
                resourceType: "WebSocket",
                requestHeaders: [:],
                requestBody: nil,
                status: nil,
                statusText: nil,
                responseHeaders: [:],
                mimeType: nil,
                errorText: nil,
                finished: false
            )
            appendNetworkEntry(entry)

        case "Network.webSocketHandshakeResponseReceived":
            guard let cdpID = params["requestId"] as? String,
                  let response = params["response"] as? JSONObject,
                  let idx = networkIndex(forCDPID: cdpID) else { return }
            networkRequests[idx].status = response["status"] as? Int
            networkRequests[idx].statusText = response["statusText"] as? String
            Self.mergeHeaders(Self.stringHeaders(response["headers"]), into: &networkRequests[idx].responseHeaders)

        case "Network.webSocketClosed":
            guard let cdpID = params["requestId"] as? String,
                  let idx = networkIndex(forCDPID: cdpID) else { return }
            networkRequests[idx].finished = true

        default:
            break
        }
    }

    private func appendNetworkEntry(_ entry: NetworkEntry) {
        networkRequests.append(entry)
        networkByCDPID[entry.cdpRequestID] = entry.id
        if networkRequests.count > Self.maxNetworkEntries {
            let dropped = networkRequests.removeFirst()
            if networkByCDPID[dropped.cdpRequestID] == dropped.id {
                networkByCDPID[dropped.cdpRequestID] = nil
            }
        }
    }

    private func networkIndex(forCDPID cdpID: String) -> Int? {
        guard let id = networkByCDPID[cdpID] else { return nil }
        return networkRequests.lastIndex(where: { $0.id == id })
    }

    private func applyResponse(_ response: JSONObject, to entry: inout NetworkEntry) {
        if let status = response["status"] as? Int { entry.status = status }
        if let statusText = response["statusText"] as? String { entry.statusText = statusText }
        if let mimeType = response["mimeType"] as? String { entry.mimeType = mimeType }
        Self.mergeHeaders(Self.stringHeaders(response["headers"]), into: &entry.responseHeaders)
    }

    private static func stringHeaders(_ raw: Any?) -> [String: String] {
        guard let dict = raw as? JSONObject else { return [:] }
        var out: [String: String] = [:]
        for (k, v) in dict {
            if let s = v as? String { out[k] = s }
            else if let n = v as? NSNumber { out[k] = n.stringValue }
        }
        return out
    }

    /// Merges headers case-insensitively so ExtraInfo does not duplicate headers already present with different casing.
    private static func mergeHeaders(_ incoming: [String: String], into target: inout [String: String]) {
        for (name, value) in incoming {
            let lower = name.lowercased()
            if let existing = target.keys.first(where: { $0.lowercased() == lower }) {
                target.removeValue(forKey: existing)
            }
            target[name] = value
        }
    }
}

/// `net list`, `net show`/`net get`, `net clear`, `net mock`, `net mocks`, and `net unmock`.
extension Browser {
    func network(_ request: Request) async throws -> Response {
        let (workspace, tab) = try currentTab(request)
        let session = try tab.loadedSession()
        try await session.cdp.start()

        switch request.command {
        case "net clear":
            let count = session.networkRequests.count
            session.networkRequests.removeAll()
            session.networkByCDPID.removeAll()
            return Response(ok: true, sections: [.result("cleared \(count) request\(count == 1 ? "" : "s")")] + (await context(tab, in: workspace)))

        case "net list":
            let filter = request.options["filter"]
            let typeFilter = request.options["type"].map { raw in
                Set(raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty })
            }
            let limit = try Self.maxResults(request, default: 200)
            let filtered = session.networkRequests.filter { entry in
                if let filter, !filter.isEmpty, !entry.url.localizedCaseInsensitiveContains(filter) {
                    return false
                }
                if let typeFilter, !typeFilter.isEmpty, !typeFilter.contains(entry.resourceType.lowercased()) {
                    return false
                }
                return true
            }
            let total = filtered.count
            let shown = total > limit ? Array(filtered.suffix(limit)) : filtered
            var lines = shown.map(\.summaryLine)
            if total > limit {
                lines.insert("- (\(total - limit) earlier request(s) omitted; --max-results \(total) shows all)", at: 0)
            }
            if request.options["clear"] != nil {
                session.networkRequests.removeAll()
                session.networkByCDPID.removeAll()
            }
            let body = lines.isEmpty ? "(no requests)" : lines.joined(separator: "\n")
            return Response(ok: true, sections: [Section("Network", body, format: .lines)] + (await context(tab, in: workspace)))

        case "net show", "net get":
            guard let id = Int(request.args[0]),
                  let entry = session.networkRequests.first(where: { $0.id == id }) else {
                throw Failure("no network request \(request.args[0]); run autoweb net list")
            }
            let wantReqHeaders = request.options["req-headers"] != nil
            let wantReqBody = request.options["req-body"] != nil
            let wantResHeaders = request.options["res-headers"] != nil
            let wantResBody = request.options["res-body"] != nil
            let flags = [wantReqHeaders, wantReqBody, wantResHeaders, wantResBody].filter { $0 }.count

            if flags == 1 {
                if wantReqHeaders {
                    return Response(ok: true, sections: [.bare(Self.formatHeaders(entry.requestHeaders))] + (await context(tab, in: workspace)))
                }
                if wantReqBody {
                    return Response(ok: true, sections: [.bare(entry.requestBody ?? "(none)", format: .body)] + (await context(tab, in: workspace)))
                }
                if wantResHeaders {
                    return Response(ok: true, sections: [.bare(Self.formatHeaders(entry.responseHeaders))] + (await context(tab, in: workspace)))
                }
                let body = await Self.fetchResponseBody(session, cdpRequestID: entry.cdpRequestID) ?? "(none)"
                return Response(ok: true, sections: [.bare(body, format: .body)] + (await context(tab, in: workspace)))
            }

            if flags > 1 {
                var sections: [Section] = []
                if wantReqHeaders { sections.append(Section("Request Headers", Self.formatHeaders(entry.requestHeaders))) }
                if wantReqBody { sections.append(Section("Request Body", entry.requestBody ?? "(none)", format: .body)) }
                if wantResHeaders { sections.append(Section("Response Headers", Self.formatHeaders(entry.responseHeaders))) }
                if wantResBody {
                    let body = await Self.fetchResponseBody(session, cdpRequestID: entry.cdpRequestID) ?? "(none)"
                    sections.append(Section("Response Body", body, format: .body))
                }
                return Response(ok: true, sections: sections + (await context(tab, in: workspace)))
            }

            let responseBody = await Self.fetchResponseBody(session, cdpRequestID: entry.cdpRequestID) ?? "(none)"
            let statusLine: String
            if let errorText = entry.errorText {
                statusLine = "failed: \(errorText)"
            } else if let status = entry.status {
                let text = entry.statusText.map { $0.isEmpty ? "" : " \($0)" } ?? ""
                statusLine = "\(status)\(text)"
            } else {
                statusLine = "pending"
            }
            let detail = [
                "\(entry.method) \(entry.url)",
                "- Status: \(statusLine)",
                "- Type: \(entry.resourceType)",
                "#### Request headers",
                Self.formatHeaders(entry.requestHeaders),
                "#### Request body",
                entry.requestBody ?? "(none)",
                "#### Response headers",
                Self.formatHeaders(entry.responseHeaders),
                "#### Response body",
                responseBody,
            ].joined(separator: "\n")
            return Response(ok: true, sections: [Section("Request \(entry.id)", detail, key: "request")] + (await context(tab, in: workspace)))

        case "net mock":
            let pattern = request.args[0]
            guard !pattern.isEmpty else { throw Failure("mock pattern cannot be empty") }
            var status: Int?
            if let rawStatus = request.options["status"] {
                guard let code = Int(rawStatus), (100...599).contains(code) else {
                    throw Failure("--status must be an HTTP status code between 100 and 599")
                }
                status = code
            }
            let headers: [(name: String, value: String)] = try CLIParser.decodeHeaders(request.options["headers"]).map { line in
                guard let colon = line.firstIndex(of: ":") else { throw Failure("--header must be 'Name: Value'") }
                let name = line[..<colon].trimmingCharacters(in: .whitespaces)
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                return (name, value)
            }
            let removeHeaders = CLIParser.decodeRemoveHeaders(request.options["remove-headers"])
            let mock = NetworkMock(
                pattern: pattern,
                status: status,
                body: request.options["body"],
                contentType: request.options["content-type"],
                headers: headers,
                removeHeaders: removeHeaders
            )
            try await session.cdp.addMock(mock)
            return Response(ok: true, sections: [.result("mocked \(pattern)")] + (await context(tab, in: workspace)))

        case "net mocks":
            let body = session.cdp.mocks.isEmpty
                ? "(no active mocks)"
                : session.cdp.mocks.map(\.summary).joined(separator: "\n")
            return Response(ok: true, sections: [Section("Mocks", body, format: .lines)] + (await context(tab, in: workspace)))

        case "net unmock":
            let pattern = request.args.first
            let removed = try await session.cdp.removeMock(pattern: pattern)
            let message: String
            if let pattern {
                guard removed > 0 else { throw Failure("no active mock matches pattern '\(pattern)'") }
                message = "removed mock \(pattern)"
            } else {
                message = removed == 0 ? "no active mocks to remove" : "removed \(removed) mock\(removed == 1 ? "" : "s")"
            }
            return Response(ok: true, sections: [.result(message)] + (await context(tab, in: workspace)))

        default:
            throw Failure("unknown net command '\(request.command)'")
        }
    }

    private static func formatHeaders(_ headers: [String: String]) -> String {
        guard !headers.isEmpty else { return "(none)" }
        return headers.sorted { $0.key.lowercased() < $1.key.lowercased() }
            .map { "\($0.key): \($0.value)" }
            .joined(separator: "\n")
    }

    private static func fetchResponseBody(_ session: TabSession, cdpRequestID: String) async -> String? {
        guard let reply = try? await session.cdp.send("Network.getResponseBody", ["requestId": cdpRequestID], timeout: .seconds(10)),
              let body = reply["body"] as? String else { return nil }
        if reply["base64Encoded"] as? Bool == true {
            if let data = Data(base64Encoded: body), let utf8 = String(data: data, encoding: .utf8) {
                return utf8
            }
            let bytes = Data(base64Encoded: body)?.count ?? 0
            return "(binary, \(bytes) bytes)"
        }
        return body
    }
}
