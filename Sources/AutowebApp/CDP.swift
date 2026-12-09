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

/// The page's viewport and document size in CSS pixels, from `Page.getLayoutMetrics`.
struct LayoutMetrics: Sendable {
    let pageX: Double
    let pageY: Double
    let clientWidth: Double
    let clientHeight: Double
    let contentWidth: Double
    let contentHeight: Double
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
    /// Counts DevTools sessions. A `start()` begun before `reset()` must not mark the next session ready.
    private var generation = 0
    /// Runtime, Network and the clipboard hook are on; `onStarted` may be running.
    private var coreReady = false
    /// Runs once per DevTools session, after the core domains are on and before `start()` returns: the workspace's
    /// passkeys, fake devices and ad blocking go in before the page's first navigation.
    var onStarted: (() async -> Void)?
    /// Calls that wait for an answer, so a JavaScript dialog or the end of the session can end them.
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
    /// The page's main frame id once `mainFrameID()` has asked. It is also the page target's id, and stays for the
    /// life of the DevTools session.
    private(set) var knownMainFrameID: String?
    /// `--basic-auth`, `net mock` and ad blocking, through the Fetch domain.
    private(set) lazy var fetch = FetchInterceptor(cdp: self)
    /// Scripts that run in every new document of the tab.
    private(set) lazy var scripts = DocumentScriptRegistry(cdp: self)

    private struct Child {
        /// Runtime.enable in the child session; frame lookups wait for it.
        var ready: Task<Void, Never>?
    }

    init() {}

    /// Turns on frame access, console capture, network recording and the workspace clipboard once per DevTools
    /// session.
    func start() async throws {
        if let started { return try await started.value }
        let generation = generation
        let task = Task { @MainActor in
            async let runtime = self.send("Runtime.enable")
            async let network = self.send("Network.enable")
            async let target = self.send("Target.setAutoAttach", ["autoAttach": true, "waitForDebuggerOnStart": false, "flatten": false])
            _ = try await (runtime, network, target)
            try await self.installClipboardHook()
            guard generation == self.generation, !Task.isCancelled else { throw CancellationError() }
            self.coreReady = true
            await self.onStarted?()
        }
        started = task
        do {
            try await task.value
        } catch {
            if started == task { started = nil }
            throw error
        }
    }

    /// Routes the page's clipboard (navigator.clipboard, execCommand copy and cut, copy, cut and paste events) through
    /// the `__autowebClipboard` binding, so an agent's copy lands in the workspace clipboard and never on the Mac's.
    /// The hook goes into every later document and into the one loaded now.
    private func installClipboardHook() async throws {
        let script = ClipboardScripts.hookScript()
        _ = try await send("Runtime.addBinding", ["name": ClipboardScripts.defaultBindingName])
        try await scripts.set(key: "clipboard", source: script, live: script)
    }

    /// The agent went away (the browser closed or crashed): every waiting call fails now, a `start()` still running
    /// ends, and the next start begins again.
    func reset(_ reason: String = "the page's DevTools session ended") {
        generation += 1
        started?.cancel()
        started = nil
        coreReady = false
        interrupt(Failure(reason))
        contexts = [:]
        knownMainFrameID = nil
        inputReady = false
        interceptedDrag = nil
        // A new DevTools session starts without extra headers.
        hasPendingExtraHeaders = false
        fetch.reset()
        scripts.reset()
        for session in Array(children.keys) { dropChild(session, reason: reason) }
    }

    // MARK: Calls

    /// Sends one method to the page, or into a child session, and returns its result.
    func send(_ method: String, _ params: JSONObject = [:], session: String = "", timeout: Duration = .seconds(30)) async throws -> JSONObject {
        try Self.decode(try await sendRaw(method, params, session: session, timeout: timeout))
    }

    /// Sends one method and decodes its result as `T`.
    func send<T: Decodable>(_ method: String, _ params: JSONObject = [:], as type: T.Type, session: String = "",
                            timeout: Duration = .seconds(30)) async throws -> T {
        let text = try await sendRaw(method, params, session: session, timeout: timeout)
        do {
            return try JSONDecoder().decode(T.self, from: Data(text.utf8))
        } catch {
            throw Failure("\(method) returned an unexpected reply")
        }
    }

    /// The result's JSON text. A cancelled caller's call fails at once with CancellationError.
    private func sendRaw(_ method: String, _ params: JSONObject, session: String, timeout: Duration) async throws -> String {
        // The browser process answers Fetch and Target itself; a request held for its Authorization header must
        // still go on.
        if blockedByDialog, !method.hasPrefix("Fetch."), !method.hasPrefix("Target.") { throw DialogOpened() }
        try Task.checkCancellation()
        let json = try Self.encode(params)
        let once = Once()
        let key = ObjectIdentifier(once)
        defer { inflight[key] = nil }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                once.continuation = continuation
                inflight[key] = once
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
        } onCancel: {
            // The call was registered before the operation could suspend, so this always finds it.
            Task { @MainActor in self.cancel(once) }
        }
    }

    private func cancel(_ once: Once) {
        inflight[ObjectIdentifier(once)] = nil
        for (session, calls) in waiting {
            if let id = calls.first(where: { $0.value === once })?.key { waiting[session]?[id] = nil }
        }
        once.fail(CancellationError())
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

    /// Runs `expression` and decodes the JSON text it returns as `T`.
    func evaluate<T: Decodable>(_ expression: String, as type: T.Type, in frame: FrameHandle? = nil,
                                timeout: Duration = .seconds(30)) async throws -> T {
        let json = try await evaluate(expression, in: frame, timeout: timeout)
        return try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    /// A picture of the page, as the image file's bytes.
    func captureScreenshot(format: String = "png", quality: Int? = nil, clip: JSONObject? = nil,
                           captureBeyondViewport: Bool = false, timeout: Duration = .seconds(30)) async throws -> Data {
        var params: JSONObject = ["format": format, "fromSurface": true]
        if let quality { params["quality"] = quality }
        if let clip { params["clip"] = clip }
        if captureBeyondViewport { params["captureBeyondViewport"] = true }
        return try await send("Page.captureScreenshot", params, as: ScreenshotReply.self, timeout: timeout).data
    }

    func layoutMetrics(timeout: Duration = .seconds(10)) async throws -> LayoutMetrics {
        let reply = try await send("Page.getLayoutMetrics", as: LayoutMetricsReply.self, timeout: timeout)
        let viewport = reply.cssVisualViewport ?? reply.visualViewport
        let content = reply.cssContentSize ?? reply.contentSize
        return LayoutMetrics(
            pageX: viewport?.pageX ?? 0,
            pageY: viewport?.pageY ?? 0,
            clientWidth: viewport?.clientWidth ?? 1280,
            clientHeight: viewport?.clientHeight ?? 800,
            contentWidth: content?.width ?? 1280,
            contentHeight: content?.height ?? 800
        )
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

    func mainFrameID() async throws -> String {
        if let knownMainFrameID { return knownMainFrameID }
        let generation = generation
        let tree = try await send("Page.getFrameTree")
        guard let frame = (tree["frameTree"] as? JSONObject)?["frame"] as? JSONObject, let id = frame["id"] as? String else {
            throw Failure("the page has no main frame")
        }
        if generation == self.generation { knownMainFrameID = id }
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
            guard let child = params["sessionId"] as? String, let info = params["targetInfo"] as? JSONObject,
                  info["type"] as? String == "iframe" else { return }
            children[child] = Child()
            children[child]?.ready = Task { @MainActor in
                _ = try? await self.send("Runtime.enable", session: child, timeout: .seconds(5))
            }
        case "Target.detachedFromTarget" where session.isEmpty:
            guard let child = params["sessionId"] as? String else { return }
            dropChild(child, reason: "the frame is gone")
        case "Fetch.requestPaused":
            fetch.handlePaused(params, session: session)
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
            onEvent?(method, params, session)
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

    /// Resumes its continuation exactly once: the reply, the timeout, a cancel and a detach can each come first.
    private final class Once {
        var continuation: CheckedContinuation<String, Error>?
        var timer: Task<Void, Never>?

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

private struct ScreenshotReply: Decodable {
    /// JSONDecoder reads the base64 text as bytes.
    let data: Data
}

private struct LayoutMetricsReply: Decodable {
    struct Viewport: Decodable {
        let pageX: Double?
        let pageY: Double?
        let clientWidth: Double?
        let clientHeight: Double?
    }

    struct Size: Decodable {
        let width: Double?
        let height: Double?
    }

    let cssVisualViewport: Viewport?
    let visualViewport: Viewport?
    let cssContentSize: Size?
    let contentSize: Size?
}
