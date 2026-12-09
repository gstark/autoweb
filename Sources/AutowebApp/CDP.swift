import AutowebCore
import CEFBridge
import Foundation

/// A decoded CDP result or event. Only the main actor touches one.
typealias JSONObject = [String: Any]

/// One frame of a tab: a frame id in the page's own session ("") or in an out-of-process iframe's session.
struct FrameHandle: Hashable {
    let session: String
    let frameID: String
}

/// The tab's DevTools protocol, through CEF's in-process agent. No remote port opens.
///
/// CEF sends every method to the page target and cannot address a child session, so out-of-process iframes go through
/// non-flattened `Target` sessions: `Target.sendMessageToTarget` carries the inner call and the reply comes back as a
/// `Target.receivedMessageFromTarget` event. Same-process frames, cross-origin ones included, are reached through the
/// default execution context `Runtime.enable` reports for each of them.
@MainActor
final class CDP {
    /// The tab's browser; nil while the tab is unloaded.
    weak var view: AWBrowserView?
    /// Each session's default execution contexts by frame id; "" is the page's own session.
    private var contexts: [String: [String: Int]] = [:]
    /// Out-of-process iframes attached through the page's session, by session id.
    private var children: [String: Child] = [:]
    /// Calls sent into a child session, waiting for their reply event.
    private var waiting: [String: [Int: Once]] = [:]
    private var nextMessageID = 1
    private var started: Task<Void, Error>?
    /// A session attached to the page itself, for the methods whose replies the page's own channel loses.
    private var pageSession: String?
    private var pageTarget: String?
    /// `Authorization` values by origin, added to the tab's requests there and nowhere else.
    private var authorizations: [String: String] = [:]
    /// Active network mocks installed via `net mock`.
    private(set) var mocks: [NetworkMock] = []
    private var fetchEnabled = false
    /// The workspace's ad and tracker filters while `adblock` is on for it; nil lets every request through.
    private(set) var adFilter: FilterList?
    /// Called with each request the filters failed.
    var onAdBlocked: ((String) -> Void)?
    /// Runtime, Network and the clipboard hook are on; `onStarted` may be running.
    private var coreReady = false
    /// Runs once per DevTools session, after the core domains are on and before `start()` returns: the workspace's
    /// passkeys, fake devices and ad blocking go in before the page's first navigation.
    var onStarted: (() async -> Void)?
    /// Calls to the page's own session that wait for an answer, so a JavaScript dialog can end them.
    private var inflight: [ObjectIdentifier: Once] = [:]
    /// A JavaScript dialog holds the page: the renderer answers nothing until it closes, so calls fail at once.
    var blockedByDialog = false
    /// `open --header` set Network.setExtraHTTPHeaders and nothing has cleared it yet. Chrome sends those headers on
    /// every later request of the tab, to any site, until they are cleared.
    var hasPendingExtraHeaders = false
    /// Focus emulation is on for this DevTools session (Input.swift).
    var inputReady = false
    /// The drag data Chrome handed over instead of starting a drag of its own (Input.setInterceptDrags).
    var interceptedDrag: JSONObject?
    /// Forwards domain events (console, network) to Tab observers.
    var onEvent: ((String, JSONObject, String) -> Void)?

    private struct Child {
        /// Runtime.enable in the child session; frame lookups wait for it.
        var ready: Task<Void, Never>?
    }

    init() {}

    /// Turns on frame access, console capture, network recording and the workspace clipboard once per DevTools
    /// session.
    func start() async throws {
        if let started { return try await started.value }
        let task = Task { @MainActor in
            async let runtime = self.send("Runtime.enable")
            async let network = self.send("Network.enable")
            async let target = self.send("Target.setAutoAttach", ["autoAttach": true, "waitForDebuggerOnStart": false, "flatten": false])
            _ = try await (runtime, network, target)
            try await self.installClipboardHook()
            self.coreReady = true
            await self.onStarted?()
        }
        started = task
        do {
            try await task.value
        } catch {
            started = nil
            throw error
        }
    }

    /// Routes the page's clipboard (navigator.clipboard, execCommand copy and cut, copy, cut and paste events) through
    /// the `__autowebClipboard` binding, so an agent's copy lands in the workspace clipboard and never on the Mac's.
    /// The hook goes into every later document and into the one loaded now.
    private func installClipboardHook() async throws {
        let script = ClipboardScripts.hookScript()
        _ = try await send("Runtime.addBinding", ["name": ClipboardScripts.defaultBindingName])
        _ = try await send("Page.enable")
        _ = try await send("Page.addScriptToEvaluateOnNewDocument", ["source": script])
        _ = try? await send("Runtime.evaluate", ["expression": script], timeout: .seconds(5))
    }

    /// The agent went away (the browser closed or crashed): every waiting call fails, and the next start begins again.
    func reset(_ reason: String = "the page's DevTools session ended") {
        started = nil
        coreReady = false
        contexts = [:]
        pageSession = nil
        inputReady = false
        interceptedDrag = nil
        authorizations = [:]
        // A new DevTools session starts without extra headers.
        hasPendingExtraHeaders = false
        mocks = []
        fetchEnabled = false
        adFilter = nil
        for session in Array(children.keys) { dropChild(session, reason: reason) }
    }

    // MARK: Calls

    /// Sends one method to the page, or into a child session, and returns its result.
    func send(_ method: String, _ params: JSONObject = [:], session: String = "", timeout: Duration = .seconds(30)) async throws -> JSONObject {
        // The browser process answers Fetch and Target itself; a request held for its Authorization header must
        // still go on.
        if blockedByDialog, !method.hasPrefix("Fetch."), !method.hasPrefix("Target.") { throw DialogOpened() }
        let json = try Self.encode(params)
        var key: ObjectIdentifier?
        defer { if let key { inflight[key] = nil } }
        let text: String = try await withCheckedThrowingContinuation { continuation in
            let once = Once(continuation)
            key = ObjectIdentifier(once)
            inflight[key!] = once
            once.timer = Task { @MainActor in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                once.fail(Failure("\(method) did not answer within \(timeout.components.seconds) s"))
            }
            if session.isEmpty {
                guard let view else { return once.fail(Failure("the tab is closed")) }
                view.executeDevToolsMethod(method, paramsJSON: json) { ok, result in
                    MainActor.assumeIsolated {
                        ok ? once.succeed(result) : once.fail(Self.failure(method, result))
                    }
                }
            } else {
                guard children[session] != nil else { return once.fail(Failure("the frame is gone")) }
                let id = nextMessageID
                nextMessageID += 1
                waiting[session, default: [:]][id] = once
                let message: String
                do {
                    message = try Self.encode(["id": id, "method": method, "params": params])
                } catch {
                    waiting[session]?[id] = nil
                    return once.fail(error)
                }
                Task { @MainActor in
                    do {
                        _ = try await self.send("Target.sendMessageToTarget", ["sessionId": session, "message": message], timeout: timeout)
                    } catch {
                        self.waiting[session]?[id] = nil
                        once.fail(error)
                    }
                }
            }
        }
        return try Self.decode(text)
    }

    /// Runs `expression` in a frame's main world (nil: the page's main frame) and returns its value, awaiting a
    /// Promise. Page scripts return JSON text, so the value comes back as a string.
    func evaluate(_ expression: String, in frame: FrameHandle? = nil, timeout: Duration = .seconds(30)) async throws -> String {
        var params: JSONObject = ["expression": expression, "returnByValue": true, "awaitPromise": true]
        var session = ""
        if let frame {
            guard let context = contexts[frame.session]?[frame.frameID] else { throw Failure("the frame is gone") }
            session = frame.session
            params["contextId"] = context
        }
        let reply = try await send("Runtime.evaluate", params, session: session, timeout: timeout)
        if let details = reply["exceptionDetails"] as? JSONObject {
            let exception = details["exception"] as? JSONObject
            let text = (exception?["description"] as? String) ?? (details["text"] as? String) ?? "the script threw"
            // A thrown Error's description ends with its stack; the first line says what went wrong.
            throw Failure(text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? text)
        }
        let result = reply["result"] as? JSONObject
        if let value = result?["value"] as? String { return value }
        // A number or boolean as JavaScript writes it: true, not the 1 an NSNumber prints.
        if let value = result?["value"], let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]) {
            return String(decoding: data, as: UTF8.self)
        }
        return "undefined"
    }

    /// Every call waiting on the page fails with `error`: a JavaScript dialog opened, and the page answers none of
    /// them until it closes.
    func interrupt(_ error: Error) {
        let all = Array(inflight.values) + waiting.values.flatMap(\.values)
        inflight = [:]
        waiting = waiting.mapValues { _ in [:] }
        for once in all { once.fail(error) }
    }

    /// Runs `expression` and keeps its value in the page as a remote object, for methods that take an `objectId`.
    /// The caller releases it.
    func remoteObject(_ expression: String, in frame: FrameHandle? = nil) async throws -> (id: String, session: String) {
        var params: JSONObject = ["expression": expression, "returnByValue": false]
        var session = ""
        if let frame {
            guard let context = contexts[frame.session]?[frame.frameID] else { throw Failure("the frame is gone") }
            session = frame.session
            params["contextId"] = context
        }
        let reply = try await send("Runtime.evaluate", params, session: session)
        if let details = reply["exceptionDetails"] as? JSONObject {
            let text = ((details["exception"] as? JSONObject)?["description"] as? String) ?? (details["text"] as? String) ?? "the script threw"
            throw Failure(text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? text)
        }
        guard let id = (reply["result"] as? JSONObject)?["objectId"] as? String else { throw Failure("the script returned no element") }
        return (id, session)
    }

    /// Sends a method that Chrome answers inside the very call that sends it, such as Page.getNavigationHistory.
    /// CEF hands that reply over before the bridge waits for it, so it never arrives. In a session of the page's own,
    /// the reply comes back as an event instead, which nothing can miss.
    func sendThroughPageSession(_ method: String, _ params: JSONObject = [:]) async throws -> JSONObject {
        // From inside `onStarted` the session is already up; waiting on start() there would wait on itself.
        if !coreReady { try await start() }
        if pageSession.map({ children[$0] == nil }) ?? true {
            pageSession = nil
            let target = try await mainFrameID()
            pageTarget = target
            // Its reply is one of those lost; Target.attachedToTarget says when the session is there.
            Task { @MainActor in
                _ = try? await self.send("Target.attachToTarget", ["targetId": target, "flatten": false], timeout: .seconds(3))
            }
            let deadline = ContinuousClock.now + .seconds(3)
            while pageSession == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        guard let session = pageSession else { throw Failure("\(method) failed: DevTools could not attach to the page") }
        return try await send(method, params, session: session)
    }

    /// Sends `Authorization: value` with every request the tab makes to `origin` (`scheme://host[:port]`), and with
    /// no request anywhere else, by holding each request to that origin and adding the header before it goes.
    func authorize(origin: String, value: String) async throws {
        try await start()
        authorizations[origin] = value
        try await syncFetch()
    }

    func addMock(_ mock: NetworkMock) async throws {
        try await start()
        if let index = mocks.firstIndex(where: { $0.pattern == mock.pattern }) {
            mocks[index] = mock
        } else {
            mocks.append(mock)
        }
        try await syncFetch()
    }

    func removeMock(pattern: String?) async throws -> Int {
        let before = mocks.count
        if let pattern {
            mocks.removeAll { $0.pattern == pattern }
        } else {
            mocks.removeAll()
        }
        let removed = before - mocks.count
        if removed > 0 {
            try await syncFetch()
        }
        return removed
    }

    /// Turns the workspace's ad blocking on (a filter list) or off (nil) for this tab.
    func setAdFilter(_ filter: FilterList?) async throws {
        let wasOn = adFilter != nil
        adFilter = filter
        guard wasOn != (filter != nil) || (filter != nil && !fetchEnabled) else { return }
        try await syncFetch()
    }

    /// Coordinates `Fetch.enable`/`Fetch.disable` across `--basic-auth`, `net mock` and ad blocking on `pageSession`.
    private func syncFetch() async throws {
        if authorizations.isEmpty && mocks.isEmpty && adFilter == nil {
            if fetchEnabled {
                fetchEnabled = false
                _ = try? await sendThroughPageSession("Fetch.disable")
            }
            return
        }
        var patterns: [JSONObject] = []
        if !mocks.isEmpty || adFilter != nil {
            patterns.append(["urlPattern": "*", "requestStage": "Request"])
        } else {
            for origin in authorizations.keys.sorted() {
                patterns.append(["urlPattern": "\(origin)/*", "requestStage": "Request"])
            }
        }
        if fetchEnabled {
            _ = try? await sendThroughPageSession("Fetch.disable")
            fetchEnabled = false
        }
        _ = try await sendThroughPageSession("Fetch.enable", ["patterns": patterns])
        fetchEnabled = true
    }

    private func authorization(for url: String) -> String? {
        guard let parts = URLComponents(string: url), let scheme = parts.scheme, let host = parts.host,
              let origin = Address.webOrigin(scheme: scheme, host: host, port: parts.port) else { return nil }
        return authorizations[origin]
    }

    // MARK: Frames

    /// Every frame besides the page's main frame. Waits for child sessions still turning on Runtime.
    func frames() async throws -> [FrameHandle] {
        try await start()
        for child in children.values { await child.ready?.value }
        let main = try await mainFrameID()
        var out: [FrameHandle] = []
        for (session, byFrame) in contexts {
            for frameID in byFrame.keys where !(session.isEmpty && frameID == main) {
                out.append(FrameHandle(session: session, frameID: frameID))
            }
        }
        return out.sorted { ($0.session, $0.frameID) < ($1.session, $1.frameID) }
    }

    private func mainFrameID() async throws -> String {
        let tree = try await send("Page.getFrameTree")
        guard let frame = (tree["frameTree"] as? JSONObject)?["frame"] as? JSONObject, let id = frame["id"] as? String else {
            throw Failure("the page has no main frame")
        }
        return id
    }

    // MARK: Events

    /// Every DevTools event of the tab arrives here, on the main thread.
    func handle(_ method: String, paramsJSON: String) {
        guard let params = try? Self.decode(paramsJSON) else { return }
        handle(method, params, session: "")
    }

    private func handle(_ method: String, _ params: JSONObject, session: String) {
        switch method {
        case "Runtime.executionContextCreated":
            guard let context = params["context"] as? JSONObject, let id = context["id"] as? Int,
                  let aux = context["auxData"] as? JSONObject, aux["isDefault"] as? Bool == true,
                  let frameID = aux["frameId"] as? String else { return }
            contexts[session, default: [:]][frameID] = id
        case "Runtime.executionContextDestroyed":
            guard let id = params["executionContextId"] as? Int else { return }
            contexts[session] = contexts[session]?.filter { $0.value != id }
        case "Runtime.executionContextsCleared":
            contexts[session] = [:]
        case "Input.dragIntercepted":
            interceptedDrag = params["data"] as? JSONObject
        case "Target.attachedToTarget" where session.isEmpty:
            guard let child = params["sessionId"] as? String, let info = params["targetInfo"] as? JSONObject else { return }
            if info["type"] as? String == "page", let target = info["targetId"] as? String, target == pageTarget {
                children[child] = Child()
                pageSession = child
                return
            }
            guard info["type"] as? String == "iframe" else { return }
            children[child] = Child()
            children[child]?.ready = Task { @MainActor in
                _ = try? await self.send("Runtime.enable", session: child, timeout: .seconds(5))
            }
        case "Target.detachedFromTarget" where session.isEmpty:
            guard let child = params["sessionId"] as? String else { return }
            dropChild(child, reason: "the frame is gone")
        case "Fetch.requestPaused":
            handleFetchPaused(params, session: session)
        case "Target.receivedMessageFromTarget" where session.isEmpty:
            guard let child = params["sessionId"] as? String, let text = params["message"] as? String,
                  let message = try? Self.decode(text) else { return }
            if let id = message["id"] as? Int {
                guard let once = waiting[child]?.removeValue(forKey: id) else { return }
                if let error = message["error"] as? JSONObject {
                    once.fail(Failure("CDP error: \(error["message"] as? String ?? "unknown")"))
                } else {
                    once.succeed((try? Self.encode(message["result"] as? JSONObject ?? [:])) ?? "{}")
                }
            } else if let inner = message["method"] as? String {
                handle(inner, message["params"] as? JSONObject ?? [:], session: child)
            }
        default:
            if session != pageSession {
                onEvent?(method, params, session)
            }
        }
    }

    private func handleFetchPaused(_ params: JSONObject, session: String) {
        guard let id = params["requestId"] as? String else { return }
        let request = params["request"] as? JSONObject ?? [:]
        let url = request["url"] as? String ?? ""

        if let mock = mocks.last(where: { $0.matches(url) }) {
            if mock.isResponseStage {
                // CEF/Chromium 158 keeps the original response headers on Response-stage Fetch pauses even after
                // Fetch.continueResponse or Fetch.fulfillRequest, so response-modifying mocks fetch upstream at the
                // Request stage and fulfill with the modified headers and body.
                let auth = authorization(for: url)
                Task { @MainActor in
                    await self.fulfillModifiedResponse(requestID: id, request: request, mock: mock, auth: auth, session: session)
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
            Task { @MainActor in _ = try? await self.send("Fetch.fulfillRequest", reply, session: session, timeout: .seconds(10)) }
            return
        }

        if let adFilter, let type = filterType(params["resourceType"] as? String, frameID: params["frameId"] as? String),
           adFilter.shouldBlock(url: url, pageURL: type == .document ? nil : pageURL(), resourceType: type) {
            onAdBlocked?(url)
            Task { @MainActor in
                _ = try? await self.send("Fetch.failRequest", ["requestId": id, "errorReason": "BlockedByClient"], session: session, timeout: .seconds(10))
            }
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
        Task { @MainActor in _ = try? await self.send("Fetch.continueRequest", reply, session: session, timeout: .seconds(10)) }
    }

    /// The top frame's address, which `$third-party` and `$domain=` filters compare against.
    var pageURL: () -> String? = { nil }

    /// A Fetch resource type as the filter list names it. The page's own frame loads as `document`; any other frame
    /// as `subdocument`.
    private func filterType(_ type: String?, frameID: String?) -> FilterResourceType? {
        switch type {
        case "Document": return frameID == nil || frameID == pageTarget ? .document : .subdocument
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

    private func fulfillModifiedResponse(requestID: String, request: JSONObject, mock: NetworkMock, auth: String?, session: String) async {
        guard let urlString = request["url"] as? String, let url = URL(string: urlString) else {
            _ = try? await send("Fetch.continueRequest", ["requestId": requestID], session: session, timeout: .seconds(10))
            return
        }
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
            let (data, response) = try await Self.mockSession.data(for: urlRequest)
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
            _ = try? await send("Fetch.fulfillRequest", reply, session: session, timeout: .seconds(10))
        } catch {
            _ = try? await send("Fetch.failRequest", ["requestId": requestID, "errorReason": "Failed"], session: session, timeout: .seconds(10))
        }
    }

    private static let mockSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        return URLSession(configuration: config, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }()

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private func dropChild(_ session: String, reason: String) {
        children[session] = nil
        contexts[session] = nil
        for once in (waiting.removeValue(forKey: session) ?? [:]).values { once.fail(Failure(reason)) }
    }

    // MARK: JSON

    private static func encode(_ object: JSONObject) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    private static func decode(_ text: String) throws -> JSONObject {
        guard let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? JSONObject else {
            throw Failure("CDP sent something that is not a JSON object")
        }
        return object
    }

    private static func failure(_ method: String, _ result: String) -> Failure {
        let object = try? decode(result)
        let message = object?["message"] as? String ?? object?["error"] as? String ?? result
        return Failure("\(method) failed: \(message)")
    }

    /// Resumes its continuation exactly once: the reply, the timeout and a detach can each come first.
    private final class Once {
        private var continuation: CheckedContinuation<String, Error>?
        var timer: Task<Void, Never>?

        init(_ continuation: CheckedContinuation<String, Error>) {
            self.continuation = continuation
        }

        func succeed(_ text: String) {
            timer?.cancel()
            continuation?.resume(returning: text)
            continuation = nil
        }

        func fail(_ error: Error) {
            timer?.cancel()
            continuation?.resume(throwing: error)
            continuation = nil
        }
    }
}
