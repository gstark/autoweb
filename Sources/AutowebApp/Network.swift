import AutowebCore
import Foundation

struct NetworkWaitBookmark {
    let startID: Int
    let inflightWithoutResponse: Set<Int>
    let inflightFinishing: Set<Int>
}

struct NetworkEntry {
    let id: Int
    let cdpRequestID: String
    var startedAt: Date
    var finishedAt: Date?
    var method: String
    var url: String
    var resourceType: String
    var httpProtocol: String?
    var requestHeaders: [String: String]
    var requestBody: String?
    var status: Int?
    var statusText: String?
    var responseHeaders: [String: String]
    var mimeType: String?
    var encodedDataLength: Int?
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

extension TabSession {
    func recordNetwork(_ method: String, _ params: JSONObject) {
        switch method {
        case "Network.requestWillBeSent":
            guard let cdpID = params["requestId"] as? String,
                  let req = params["request"] as? JSONObject,
                  let url = req["url"] as? String else { return }
            if let redirect = params["redirectResponse"] as? JSONObject,
               let prevID = networkByCDPID[cdpID],
               let prevIdx = networkIndex(forID: prevID) {
                applyResponse(redirect, to: &networkRequests[prevIdx])
                networkRequests[prevIdx].finished = true
                networkRequests[prevIdx].finishedAt = Date()
            }
            let entryID = nextNetworkID
            nextNetworkID += 1
            let entry = NetworkEntry(
                id: entryID,
                cdpRequestID: cdpID,
                startedAt: Date(),
                finishedAt: nil,
                method: req["method"] as? String ?? "GET",
                url: url,
                resourceType: params["type"] as? String ?? "Other",
                httpProtocol: nil,
                requestHeaders: Self.stringHeaders(req["headers"]),
                requestBody: req["postData"] as? String,
                status: nil,
                statusText: nil,
                responseHeaders: [:],
                mimeType: nil,
                encodedDataLength: nil,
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
            networkRequests[idx].finishedAt = Date()
            if let len = (params["encodedDataLength"] as? NSNumber)?.intValue, len >= 0 {
                networkRequests[idx].encodedDataLength = len
            }

        case "Network.loadingFailed":
            guard let cdpID = params["requestId"] as? String,
                  let idx = networkIndex(forCDPID: cdpID) else { return }
            networkRequests[idx].errorText = params["errorText"] as? String ?? "failed"
            networkRequests[idx].finished = true
            networkRequests[idx].finishedAt = Date()

        case "Network.webSocketCreated":
            guard let cdpID = params["requestId"] as? String,
                  let url = params["url"] as? String else { return }
            let entryID = nextNetworkID
            nextNetworkID += 1
            let entry = NetworkEntry(
                id: entryID,
                cdpRequestID: cdpID,
                startedAt: Date(),
                finishedAt: nil,
                method: "GET",
                url: url,
                resourceType: "WebSocket",
                httpProtocol: nil,
                requestHeaders: [:],
                requestBody: nil,
                status: nil,
                statusText: nil,
                responseHeaders: [:],
                mimeType: nil,
                encodedDataLength: nil,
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
            networkRequests[idx].finishedAt = Date()

        default:
            break
        }
    }

    func networkEntry(forID id: Int) -> NetworkEntry? {
        networkIndex(forID: id).map { networkRequests[$0] }
    }

    func networkWaitBookmark() -> NetworkWaitBookmark {
        var withoutResponse: Set<Int> = []
        var finishing: Set<Int> = []
        for entry in networkRequests where !entry.finished {
            if entry.status == nil {
                withoutResponse.insert(entry.id)
            } else {
                finishing.insert(entry.id)
            }
        }
        return NetworkWaitBookmark(
            startID: nextNetworkID,
            inflightWithoutResponse: withoutResponse,
            inflightFinishing: finishing
        )
    }

    func hasMatchingResponse(since bookmark: NetworkWaitBookmark, matchesURL: (String) -> Bool, expectedStatus: Int?) -> Bool {
        for entry in networkRequests {
            guard let status = entry.status, entry.errorText == nil else { continue }
            let eligible: Bool
            if entry.id >= bookmark.startID || bookmark.inflightWithoutResponse.contains(entry.id) {
                eligible = true
            } else if bookmark.inflightFinishing.contains(entry.id) {
                eligible = entry.finished
            } else {
                eligible = false
            }
            guard eligible else { continue }
            if let expectedStatus, status != expectedStatus { continue }
            if matchesURL(entry.url) { return true }
        }
        return false
    }

    func clearNetworkLog() {
        networkRequests.removeAll()
        networkByCDPID.removeAll()
        networkTicketByID.removeAll()
    }

    private func appendNetworkEntry(_ entry: NetworkEntry) {
        let (ticket, evicted) = networkRequests.appendWithTicket(entry)
        networkTicketByID[entry.id] = ticket
        networkByCDPID[entry.cdpRequestID] = entry.id
        if let evicted {
            networkTicketByID.removeValue(forKey: evicted.id)
            if networkByCDPID[evicted.cdpRequestID] == evicted.id {
                networkByCDPID.removeValue(forKey: evicted.cdpRequestID)
            }
        }
    }

    private func networkIndex(forID id: Int) -> Int? {
        guard let ticket = networkTicketByID[id] else { return nil }
        return networkRequests.index(forTicket: ticket)
    }

    private func networkIndex(forCDPID cdpID: String) -> Int? {
        guard let id = networkByCDPID[cdpID] else { return nil }
        return networkIndex(forID: id)
    }

    private func applyResponse(_ response: JSONObject, to entry: inout NetworkEntry) {
        if let status = response["status"] as? Int { entry.status = status }
        if let statusText = response["statusText"] as? String { entry.statusText = statusText }
        if let mimeType = response["mimeType"] as? String { entry.mimeType = mimeType }
        if let proto = response["protocol"] as? String, !proto.isEmpty { entry.httpProtocol = proto }
        if let len = (response["encodedDataLength"] as? NSNumber)?.intValue, len >= 0 { entry.encodedDataLength = len }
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

/// `net list`, `net show`, `net export`, `net clear`, `net mock`, `net mocks`, and `net unmock`.
extension Browser {
    /// Maximum per-entry response body size embedded in exported HAR files (512 KB).
    private static let maxHARBodyBytes = 512 * 1024
    /// Total response body budget across all entries in one HAR export (32 MB).
    private static let maxHARTotalBodyBytes = 32 * 1024 * 1024

    func network(_ request: Request) async throws -> Response {
        let (workspace, tab) = try currentTab(request)
        let session = try tab.loadedSession()
        try await session.cdp.start()

        switch request.command {
        case "net clear":
            let count = session.networkRequests.count
            session.clearNetworkLog()
            return await tabReply("cleared \(count) request\(count == 1 ? "" : "s")", tab: tab, in: workspace)

        case "net list":
            let limit = try Self.maxResults(request, default: 200)
            let filtered = Self.filterNetworkEntries(session.networkRequests, request: request)
            let body = CappedLog<NetworkEntry>.formatList(
                entries: filtered,
                limit: limit,
                itemName: "request",
                emptyText: "(no requests)",
                render: \.summaryLine
            )
            if request.options["clear"] != nil {
                session.clearNetworkLog()
            }
            return await tabReply([Section("Network", body, format: .lines)], tab: tab, in: workspace)

        case "net show":
            guard let id = Int(request.args[0]), let entry = session.networkEntry(forID: id) else {
                throw Failure("no network request \(request.args[0]); run autoweb net list")
            }
            let sections = await Self.networkDetailSections(for: entry, request: request, session: session)
            return await tabReply(sections, tab: tab, in: workspace)

        case "net export":
            let outPath: String
            if let rawOut = request.options["out"] {
                _ = try PrivateFile.validateTarget(rawOut)
                outPath = rawOut
            } else {
                outPath = try Self.managedOutputPath(folder: "har", prefix: "network", ext: "har")
            }
            let filtered = Self.filterNetworkEntries(session.networkRequests, request: request)
            var records: [HAR.Record] = []
            records.reserveCapacity(filtered.count)
            var totalBodyBytes = 0
            for entry in filtered {
                var bodyText: String?
                var bodyEncoding: String?
                var bodyDecodedSize: Int?
                let canFetchBody = entry.finished
                    && entry.errorText == nil
                    && entry.resourceType.lowercased() != "websocket"
                    && !(300...399).contains(entry.status ?? 0)
                    && (entry.encodedDataLength ?? 0) <= Self.maxHARBodyBytes
                    && totalBodyBytes < Self.maxHARTotalBodyBytes
                if canFetchBody,
                   let fetched = await Self.fetchHARResponseBody(
                       session,
                       cdpRequestID: entry.cdpRequestID,
                       maxBytes: min(Self.maxHARBodyBytes, Self.maxHARTotalBodyBytes - totalBodyBytes)
                   ) {
                    bodyText = fetched.text
                    bodyEncoding = fetched.encoding
                    bodyDecodedSize = fetched.decodedSize
                    totalBodyBytes += fetched.decodedSize
                }
                records.append(HAR.Record(
                    startedAt: entry.startedAt,
                    finishedAt: entry.finishedAt,
                    method: entry.method,
                    url: entry.url,
                    httpProtocol: entry.httpProtocol,
                    requestHeaders: entry.requestHeaders,
                    requestBody: entry.requestBody,
                    status: entry.status,
                    statusText: entry.statusText,
                    responseHeaders: entry.responseHeaders,
                    mimeType: entry.mimeType,
                    responseBody: bodyText,
                    responseBodyEncoding: bodyEncoding,
                    responseBodyDecodedSize: bodyDecodedSize,
                    encodedDataLength: entry.encodedDataLength
                ))
            }
            let redactor = SecretRedactor(secrets[workspace.name] ?? [])
            let data = try HAR.encode(records: records, redactor: redactor)
            try PrivateFile.write(data, toPath: outPath)
            let count = records.count
            let label = count == 1 ? "entry" : "entries"
            return Response(
                ok: true,
                sections: [.result("saved \(outPath) (\(count) \(label), \(data.count) bytes)")] + (await context(tab, in: workspace)),
                artifactPath: outPath
            )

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
            let headers = try CLIParser.decodeHeaders(request.options["headers"]).map { line in
                guard let colon = line.firstIndex(of: ":") else { throw Failure("--header must be 'Name: Value'") }
                let name = line[..<colon].trimmingCharacters(in: .whitespaces)
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                return NetworkMock.Header(name: name, value: value)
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
            try await session.cdp.fetch.addMock(mock)
            return await tabReply("mocked \(pattern)", tab: tab, in: workspace)

        case "net mocks":
            let body = session.cdp.fetch.mocks.isEmpty
                ? "(no active mocks)"
                : session.cdp.fetch.mocks.map(\.summary).joined(separator: "\n")
            return await tabReply([Section("Mocks", body, format: .lines)], tab: tab, in: workspace)

        case "net unmock":
            let pattern = request.args.first
            let removed = try await session.cdp.fetch.removeMock(pattern: pattern)
            let message: String
            if let pattern {
                guard removed > 0 else { throw Failure("no active mock matches pattern '\(pattern)'") }
                message = "removed mock \(pattern)"
            } else {
                message = removed == 0 ? "no active mocks to remove" : "removed \(removed) mock\(removed == 1 ? "" : "s")"
            }
            return await tabReply(message, tab: tab, in: workspace)

        default:
            throw Failure("unknown net command '\(request.command)'")
        }
    }

    private static func networkDetailSections(for entry: NetworkEntry, request: Request, session: TabSession) async -> [Section] {
        var requested: [(title: String, body: String, format: Section.Format)] = []
        if request.options["req-headers"] != nil {
            requested.append(("Request Headers", formatHeaders(entry.requestHeaders), .text))
        }
        if request.options["req-body"] != nil {
            requested.append(("Request Body", entry.requestBody ?? "(none)", .body))
        }
        if request.options["res-headers"] != nil {
            requested.append(("Response Headers", formatHeaders(entry.responseHeaders), .text))
        }
        if request.options["res-body"] != nil {
            let body = await fetchResponseBody(session, cdpRequestID: entry.cdpRequestID) ?? "(none)"
            requested.append(("Response Body", body, .body))
        }
        if requested.count == 1, let only = requested.first {
            return [.bare(only.body, format: only.format)]
        }
        if requested.count > 1 {
            return requested.map { Section($0.title, $0.body, format: $0.format) }
        }

        let responseBody = await fetchResponseBody(session, cdpRequestID: entry.cdpRequestID) ?? "(none)"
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
            formatHeaders(entry.requestHeaders),
            "#### Request body",
            entry.requestBody ?? "(none)",
            "#### Response headers",
            formatHeaders(entry.responseHeaders),
            "#### Response body",
            responseBody,
        ].joined(separator: "\n")
        return [Section("Request \(entry.id)", detail, key: "request")]
    }

    private static func formatHeaders(_ headers: [String: String]) -> String {
        guard !headers.isEmpty else { return "(none)" }
        return headers.sorted { $0.key.lowercased() < $1.key.lowercased() }
            .map { "\($0.key): \($0.value)" }
            .joined(separator: "\n")
    }

    private static func filterNetworkEntries(_ entries: CappedLog<NetworkEntry>, request: Request) -> [NetworkEntry] {
        let filter = request.options["filter"]
        let typeFilter = request.options["type"].map { raw in
            Set(raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty })
        }
        return entries.filter { entry in
            if let filter, !filter.isEmpty, !entry.url.localizedCaseInsensitiveContains(filter) {
                return false
            }
            if let typeFilter, !typeFilter.isEmpty, !typeFilter.contains(entry.resourceType.lowercased()) {
                return false
            }
            return true
        }
    }

    private static func fetchHARResponseBody(
        _ session: TabSession,
        cdpRequestID: String,
        maxBytes: Int
    ) async -> (text: String, encoding: String?, decodedSize: Int)? {
        guard maxBytes > 0,
              let reply = try? await session.cdp.send("Network.getResponseBody", ["requestId": cdpRequestID], timeout: .seconds(5)),
              let body = reply["body"] as? String else { return nil }
        if reply["base64Encoded"] as? Bool == true {
            guard body.utf8.count <= (maxBytes * 4 / 3) + 4,
                  let data = Data(base64Encoded: body),
                  data.count <= maxBytes else { return nil }
            if let utf8 = String(data: data, encoding: .utf8) {
                return (utf8, nil, data.count)
            }
            return (body, "base64", data.count)
        }
        let byteCount = body.utf8.count
        guard byteCount <= maxBytes else { return nil }
        return (body, nil, byteCount)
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
