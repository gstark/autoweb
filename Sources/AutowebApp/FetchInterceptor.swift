import AutowebCore
import Foundation

/// How the tab's own requests leave the Mac, so a request autoweb makes for the tab goes the same way.
enum FetchProxyPolicy: Equatable, Sendable {
    /// The Mac's proxy settings: a profile autoweb sets no proxy on (an ephemeral one) uses Chrome's default.
    case system
    /// No proxy, not even the Mac's: a named profile without one (CEF's proxy mode "direct").
    case direct
    case proxy(ProxySpec)
}

/// Holds the tab's requests in the Fetch domain for `--basic-auth`, `net mock`, ad blocking and `images=off`, and
/// decides each one.
@MainActor
final class FetchInterceptor {
    private unowned let cdp: CDP
    /// `Authorization` values by origin, added to the tab's requests there and nowhere else.
    private var authorizations: [String: String] = [:]
    /// Active network mocks installed via `net mock`.
    private(set) var mocks: [NetworkMock] = []
    /// The workspace's ad and tracker filters while `adblock` is on for it; nil lets every request through.
    private(set) var adFilter: FilterList?
    /// True while `images` is off for the tab's workspace: every image request fails before it leaves the Mac.
    private(set) var blockImages = false
    /// Called with each request the filters failed.
    var onAdBlocked: ((String) -> Void)?
    /// The top frame's address, which `$third-party` and `$domain=` filters compare against.
    var pageURL: () -> String? = { nil }
    /// The tab's proxy; nil when it cannot be known, which fails a request that would have to leave the Mac.
    var proxyPolicy: () -> FetchProxyPolicy? = { nil }
    /// The URL patterns Fetch holds now; nil while Fetch is off.
    private var applied: [String]?
    /// The last `sync()` pass. Each pass waits for the one before it, so passes never interleave.
    private var syncTail: Task<Void, Error>?
    /// Counts DevTools sessions: a pass begun before `reset()` must not record its result for the next session.
    private var generation = 0

    init(cdp: CDP) {
        self.cdp = cdp
    }

    /// The DevTools session ended, and Fetch with it.
    func reset() {
        generation += 1
        syncTail?.cancel()
        syncTail = nil
        applied = nil
        authorizations = [:]
        mocks = []
        adFilter = nil
        blockImages = false
    }

    /// Sends `Authorization: value` with every request the tab makes to `origin` (`scheme://host[:port]`), and with
    /// no request anywhere else, by holding each request to that origin and adding the header before it goes.
    func authorize(origin: String, value: String) async throws {
        try await cdp.start()
        authorizations[origin] = value
        try await sync()
    }

    func addMock(_ mock: NetworkMock) async throws {
        try await cdp.start()
        if let index = mocks.firstIndex(where: { $0.pattern == mock.pattern }) {
            mocks[index] = mock
        } else {
            mocks.append(mock)
        }
        try await sync()
    }

    func removeMock(pattern: String?) async throws -> Int {
        let before = mocks.count
        if let pattern {
            mocks.removeAll { $0.pattern == pattern }
        } else {
            mocks.removeAll()
        }
        let removed = before - mocks.count
        if removed > 0 { try await sync() }
        return removed
    }

    /// Turns the workspace's ad blocking on (a filter list) or off (nil) for this tab.
    func setAdFilter(_ filter: FilterList?) async throws {
        adFilter = filter
        try await sync()
    }

    /// Turns image loading off (true) or back on (false) for this tab.
    func setBlockImages(_ block: Bool) async throws {
        blockImages = block
        try await sync()
    }

    // MARK: Fetch.enable

    /// The patterns that hold what the auth, mocks and filters need; nil when nothing does.
    private var desired: [String]? {
        if !mocks.isEmpty || adFilter != nil || blockImages { return ["*"] }
        if authorizations.isEmpty { return nil }
        return authorizations.keys.sorted().map { "\($0)/*" }
    }

    /// Brings Fetch to what the auth, mocks and filters need now. Overlapping callers queue: each pass reads the state
    /// when it begins, so the last pass always applies the latest state.
    private func sync() async throws {
        let previous = syncTail
        let task = Task { @MainActor in
            _ = try? await previous?.value
            try await self.apply()
        }
        syncTail = task
        try await task.value
    }

    private func apply() async throws {
        let want = desired
        guard want != applied else { return }
        let generation = generation
        guard let want else {
            applied = nil
            _ = try? await cdp.send("Fetch.disable")
            return
        }
        // Tells the main frame's document from an iframe's when the filters ask for the resource type.
        _ = try? await cdp.mainFrameID()
        // Fetch.enable replaces the patterns of an earlier call, so no request slips by between two sets of them.
        _ = try await cdp.send("Fetch.enable", ["patterns": want.map { ["urlPattern": $0, "requestStage": "Request"] }])
        if generation == self.generation { applied = want }
    }

    // MARK: Paused requests

    func handlePaused(_ params: JSONObject, session: String) {
        guard let id = params["requestId"] as? String else { return }
        let request = params["request"] as? JSONObject ?? [:]
        let url = request["url"] as? String ?? ""

        if let mock = mocks.last(where: { $0.matches(url) }) {
            if mock.isResponseStage {
                // CEF/Chromium 158 keeps the original response headers on Response-stage Fetch pauses even after
                // Fetch.continueResponse or Fetch.fulfillRequest, so response-modifying mocks fetch upstream at the
                // Request stage and fulfill with the modified headers and body.
                let auth = authorization(for: url)
                let policy = proxyPolicy()
                Task { @MainActor in
                    await self.fulfillModifiedResponse(requestID: id, request: request, mock: mock, auth: auth, policy: policy, session: session)
                }
                return
            }
            var headers: [JSONObject] = mock.headers.map { ["name": $0.name, "value": $0.value] }
            if !mock.headers.contains(where: { $0.name.lowercased() == "content-type" }) {
                headers.append(["name": "Content-Type", "value": mock.contentType ?? "text/plain; charset=utf-8"])
            }
            let reply: JSONObject = [
                "requestId": id,
                "responseCode": mock.status ?? 200,
                "responseHeaders": headers,
                "body": Data((mock.body ?? "").utf8).base64EncodedString(),
            ]
            Task { @MainActor in _ = try? await self.cdp.send("Fetch.fulfillRequest", reply, session: session, timeout: .seconds(10)) }
            return
        }

        // Chrome's image switch is a content setting of the whole profile, and workspaces can share a profile, so the
        // tab's own image requests fail here instead. A mock above still answers, because the agent asked for that one.
        if blockImages, params["resourceType"] as? String == "Image" {
            fail(id, session: session, reason: "BlockedByClient")
            return
        }

        if let adFilter, let type = filterType(params["resourceType"] as? String, frameID: params["frameId"] as? String),
           adFilter.shouldBlock(url: url, pageURL: type == .document ? nil : pageURL(), resourceType: type) {
            onAdBlocked?(url)
            fail(id, session: session, reason: "BlockedByClient")
            return
        }

        var reply: JSONObject = ["requestId": id]
        var headers = (request["headers"] as? JSONObject ?? [:]).compactMapValues { $0 as? String }
        if let value = authorization(for: url),
           !headers.keys.contains(where: { $0.lowercased() == "authorization" }) {
            headers["Authorization"] = value
            reply["headers"] = headers.map { ["name": $0.key, "value": $0.value] }
        }
        // A held request waits until it is continued, so even a failed lookup lets it go.
        Task { @MainActor in _ = try? await self.cdp.send("Fetch.continueRequest", reply, session: session, timeout: .seconds(10)) }
    }

    private func fail(_ requestID: String, session: String, reason: String) {
        Task { @MainActor in
            _ = try? await self.cdp.send("Fetch.failRequest", ["requestId": requestID, "errorReason": reason], session: session, timeout: .seconds(10))
        }
    }

    private func authorization(for url: String) -> String? {
        guard let parts = URLComponents(string: url), let scheme = parts.scheme, let host = parts.host,
              let origin = Address.webOrigin(scheme: scheme, host: host, port: parts.port) else { return nil }
        return authorizations[origin]
    }

    /// A Fetch resource type as the filter list names it. The page's own frame loads as `document`; any other frame
    /// as `subdocument`.
    private func filterType(_ type: String?, frameID: String?) -> FilterResourceType? {
        switch type {
        case "Document": return frameID == nil || frameID == cdp.knownMainFrameID ? .document : .subdocument
        case "Stylesheet": return .stylesheet
        case "Script": return .script
        case "Image": return .image
        case "Font": return .font
        case "XHR", "Fetch", "EventSource": return .xmlhttprequest
        case "Media": return .media
        case "WebSocket": return .websocket
        case "Ping", "CSPViolationReport": return .ping
        case nil: return nil
        default: return .other
        }
    }

    // MARK: Response-stage mocks

    /// Fetches the request from the origin the way the tab would, through the tab's proxy, and answers the page with
    /// the mock's changes on top. A proxy URLSession cannot use fails the request rather than going around it.
    private func fulfillModifiedResponse(requestID: String, request: JSONObject, mock: NetworkMock, auth: String?,
                                         policy: FetchProxyPolicy?, session: String) async {
        guard let urlString = request["url"] as? String, let url = URL(string: urlString) else {
            _ = try? await cdp.send("Fetch.continueRequest", ["requestId": requestID], session: session, timeout: .seconds(10))
            return
        }
        guard let policy, let upstream = try? Self.urlSession(for: policy, plainHTTP: url.scheme?.lowercased() == "http") else {
            fail(requestID, session: session, reason: "Failed")
            return
        }
        defer { upstream.finishTasksAndInvalidate() }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request["method"] as? String ?? "GET"
        var reqHeaders = (request["headers"] as? JSONObject ?? [:]).compactMapValues { $0 as? String }
        if let auth, !reqHeaders.keys.contains(where: { $0.lowercased() == "authorization" }) {
            reqHeaders["Authorization"] = auth
        }
        for (name, value) in reqHeaders {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        if let postData = request["postData"] as? String {
            urlRequest.httpBody = Data(postData.utf8)
        }
        do {
            let (data, response) = try await upstream.data(for: urlRequest)
            let http = response as? HTTPURLResponse
            let removed = Set(mock.removeHeaders.map { $0.lowercased() })
            var overridden = Set(mock.headers.map { $0.name.lowercased() })
            if mock.contentType != nil { overridden.insert("content-type") }
            var finalHeaders: [JSONObject] = []
            if let fields = http?.allHeaderFields {
                for (rawKey, rawVal) in fields {
                    let name = String(describing: rawKey)
                    let lower = name.lowercased()
                    if removed.contains(lower) || overridden.contains(lower)
                        || lower == "content-length" || lower == "content-encoding"
                        || lower == "transfer-encoding" || lower == "connection" {
                        continue
                    }
                    finalHeaders.append(["name": name, "value": String(describing: rawVal)])
                }
            }
            for header in mock.headers {
                finalHeaders.append(["name": header.name, "value": header.value])
            }
            if let contentType = mock.contentType, !mock.headers.contains(where: { $0.name.lowercased() == "content-type" }) {
                finalHeaders.append(["name": "Content-Type", "value": contentType])
            }
            let bodyData = mock.body.map { Data($0.utf8) } ?? data
            let reply: JSONObject = [
                "requestId": requestID,
                "responseCode": mock.status ?? http?.statusCode ?? 200,
                "responseHeaders": finalHeaders,
                "body": bodyData.base64EncodedString(),
            ]
            _ = try? await cdp.send("Fetch.fulfillRequest", reply, session: session, timeout: .seconds(10))
        } catch {
            fail(requestID, session: session, reason: "Failed")
        }
    }

    /// A URLSession for one upstream fetch that goes the way `policy` says. The caller invalidates it. `plainHTTP`: the
    /// fetch is an http:// URL, which an HTTP proxy forwards itself instead of tunneling.
    static func urlSession(for policy: FetchProxyPolicy, plainHTTP: Bool) throws -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        var credential: URLCredential?
        switch policy {
        case .system:
            break
        case .direct:
            config.connectionProxyDictionary = [
                kCFNetworkProxiesHTTPEnable: false,
                kCFNetworkProxiesHTTPSEnable: false,
                kCFNetworkProxiesSOCKSEnable: false,
                kCFNetworkProxiesProxyAutoConfigEnable: false,
                kCFNetworkProxiesProxyAutoDiscoveryEnable: false,
            ]
        case .proxy(let spec):
            switch spec.kind {
            case .http:
                config.connectionProxyDictionary = [
                    kCFNetworkProxiesHTTPEnable: true,
                    kCFNetworkProxiesHTTPProxy: spec.host,
                    kCFNetworkProxiesHTTPPort: spec.port,
                    kCFNetworkProxiesHTTPSEnable: true,
                    kCFNetworkProxiesHTTPSProxy: spec.host,
                    kCFNetworkProxiesHTTPSPort: spec.port,
                ]
                if let username = spec.username, let password = spec.password {
                    credential = URLCredential(user: username, password: password, persistence: .forSession)
                    // CFNetwork hands the delegate a proxy's 407 only for a tunnel (https://). A forwarded http://
                    // request gets the login up front; the proxy takes the header off. A tunneled request never
                    // carries it, so the origin cannot see it.
                    if plainHTTP {
                        config.httpAdditionalHeaders = ["Proxy-Authorization": "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()]
                    }
                }
            case .socks5:
                // CFNetwork's proxy dictionary has no SOCKS login.
                guard spec.username == nil else { throw Failure("URLSession cannot log in to a SOCKS5 proxy") }
                config.connectionProxyDictionary = [
                    kCFNetworkProxiesSOCKSEnable: true,
                    kCFNetworkProxiesSOCKSProxy: spec.host,
                    kCFNetworkProxiesSOCKSPort: spec.port,
                ]
            case .https:
                // CFNetwork's proxy dictionary speaks plain HTTP to the proxy, never TLS.
                throw Failure("URLSession cannot reach an https:// proxy")
            }
        }
        return URLSession(configuration: config, delegate: UpstreamDelegate(proxyCredential: credential), delegateQueue: nil)
    }
}

/// Keeps redirects for the page to follow, and answers only the proxy's login challenge.
private final class UpstreamDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    let proxyCredential: URLCredential?

    init(proxyCredential: URLCredential?) {
        self.proxyCredential = proxyCredential
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        let methods = [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodDefault]
        if space.isProxy(), let proxyCredential, challenge.previousFailureCount == 0, methods.contains(space.authenticationMethod) {
            completionHandler(.useCredential, proxyCredential)
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
