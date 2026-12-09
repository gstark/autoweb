import AutowebCore
import Foundation

/// Typed visibility and enablement state of a target element on a page.
enum TargetState: Equatable {
    case ready
    case disabled
    case hidden
    case missing
}

/// Typed page-interaction errors classified at the JS/CDP boundary so waiting, asking, and input logic
/// never inspect human-readable error strings.
enum PageError: Error, CustomStringConvertible, Equatable {
    case staleRef(String)
    case invalidSelector(String)
    case elementMissing(String)
    case ambiguousTarget(String)
    case frameGone(String)
    case navigationTransition(String)

    var description: String {
        switch self {
        case .staleRef(let message),
             .invalidSelector(let message),
             .elementMissing(let message),
             .ambiguousTarget(let message),
             .frameGone(let message),
             .navigationTransition(let message):
            return message
        }
    }

    /// True when waiting/polling may succeed on a later attempt (element not rendered yet, or page/frame transitioning).
    var isTransient: Bool {
        switch self {
        case .elementMissing, .frameGone, .navigationTransition:
            return true
        case .staleRef, .invalidSelector, .ambiguousTarget:
            return false
        }
    }

    /// Translates a CDP `Runtime.evaluate` / frame failure at the single boundary in `Reading.run`.
    static func fromCDP(_ failure: Failure, hasFrame: Bool, ref: String?) -> Error {
        let message = failure.description
        if message == "the frame is gone" {
            if hasFrame {
                return PageError.staleRef("ref \(ref ?? "") not found: the page changed; take a new snapshot")
            }
            return PageError.frameGone(message)
        }
        if message.contains("Execution context was destroyed")
            || message.contains("Cannot find context with specified id")
            || message.contains("Inspected target navigated or closed") {
            return PageError.navigationTransition(message)
        }
        return failure
    }

    /// Classifies an error string returned from `PageScripts` (`findDetailed` / `find`) into a typed `PageError`,
    /// returning `Failure(message)` if it is a general script error.
    static func fromPageScript(_ message: String) -> Error {
        if message.contains("take a new snapshot") {
            return PageError.staleRef(message)
        }
        if message.contains("invalid selector") || message.contains("is not a valid selector") {
            return PageError.invalidSelector(message)
        }
        if message.hasPrefix("no element") || message.hasPrefix("no visible element") {
            return PageError.elementMissing(message)
        }
        return Failure(message)
    }
}

/// A pollable condition shared between `wait` and `ask`.
@MainActor
final class PageCondition {
    enum TargetMode: Equatable {
        case visible
        case enabled
        case gone

        var isGone: Bool { self == .gone }

        func matches(_ state: TargetState) -> Bool {
            switch self {
            case .visible: return state == .ready || state == .disabled
            case .enabled: return state == .ready
            case .gone: return state == .hidden || state == .missing
            }
        }
    }

    let what: String
    private let evaluator: () async throws -> Tab?

    init(what: String, evaluator: @escaping () async throws -> Tab?) {
        self.what = what
        self.evaluator = evaluator
    }

    func check() async throws -> Tab? {
        try await evaluator()
    }
}

extension Browser {
    /// Returns the element's current `TargetState`. A stale ref counts as `.missing` only when waiting for `--gone`;
    /// otherwise it rethrows `PageError.staleRef` because a stale ref can never reappear.
    func targetState(_ tab: Tab, _ target: String, gone: Bool) async throws -> TargetState {
        do {
            let located = try await inspect(tab, target)
            if !located.info.visible { return .hidden }
            return located.info.disabled ? .disabled : .ready
        } catch let error as PageError {
            switch error {
            case .elementMissing, .frameGone, .navigationTransition:
                return .missing
            case .staleRef where gone:
                return .missing
            default:
                throw error
            }
        }
    }

    func hasPageText(_ tab: Tab, _ text: String) async throws -> Bool {
        let json = try await pageScript(tab, PageScripts.hasTextBody, ["text": text], in: nil, lite: true)
        return json == "true"
    }

    func evaluatePredicate(_ tab: Tab, _ expression: String) async throws -> Bool {
        let script = """
        (async () => {
          let __v = (
        \(expression)
          );
          if (typeof __v === 'function') __v = await __v();
          else __v = await __v;
          return Boolean(__v) ? 'true' : 'false';
        })()
        """
        do {
            return try await run(tab, script, in: nil, ref: nil) == "true"
        } catch let failure as Failure where failure.description.contains("SyntaxError") {
            throw Failure(failure.description + "; --fn takes one expression or function: put statements in \"() => { ...; return value }\"")
        }
    }

    /// A page often finishes in a tab it opens (a login popup, a share page): any tab of the workspace counts.
    func matchingURLTab(from tab: Tab, in workspace: Workspace, containing part: String) -> Tab? {
        if tab.url.contains(part) { return tab }
        return workspace.tabs.first { $0 !== tab && !$0.isClosed && $0.url.contains(part) }
    }

    func waitCondition(for request: Request, tab: Tab, in workspace: Workspace) async throws -> PageCondition {
        let options = request.options
        let target = request.args.first
        let hasGone = options["gone"] != nil
        let hasEnabled = options["enabled"] != nil

        if hasGone && hasEnabled {
            throw Failure("use --gone or --enabled, not both")
        }
        if (hasGone || hasEnabled) && target == nil {
            throw Failure("--gone and --enabled require a target")
        }

        var expectedStatus: Int?
        if let rawStatus = options["status"] {
            guard options["response"] != nil else {
                throw Failure("--status can only be used with --response")
            }
            guard let code = Int(rawStatus), (100...599).contains(code) else {
                throw Failure("--status must be an HTTP status code between 100 and 599")
            }
            expectedStatus = code
        }

        var modes: [String] = []
        if target != nil { modes.append("a target") }
        if options["text"] != nil { modes.append("--text") }
        if options["url"] != nil { modes.append("--url") }
        if options["load"] != nil { modes.append("--load") }
        if options["response"] != nil { modes.append("--response") }
        if options["fn"] != nil { modes.append("--fn") }
        if options["console"] != nil { modes.append("--console") }

        if modes.count > 1 {
            throw Failure("choose only one wait condition (got \(modes.joined(separator: ", ")))")
        }

        if let target {
            let mode: PageCondition.TargetMode = hasGone ? .gone : hasEnabled ? .enabled : .visible
            let what: String
            switch mode {
            case .gone: what = "\(target) to go"
            case .enabled: what = "\(target) to be enabled"
            case .visible: what = target
            }
            return PageCondition(what: what) {
                let state = try await self.targetState(tab, target, gone: mode.isGone)
                return mode.matches(state) ? tab : nil
            }
        }
        if let text = options["text"] {
            return PageCondition(what: "text \(text.debugDescription)") {
                try await self.hasPageText(tab, text) ? tab : nil
            }
        }
        if let part = options["url"] {
            return PageCondition(what: "a URL containing \(part)") {
                self.matchingURLTab(from: tab, in: workspace, containing: part)
            }
        }
        if options["load"] != nil {
            var last: (resources: Int, since: ContinuousClock.Instant)?
            return PageCondition(what: "the page to load and the network to go quiet") {
                guard !tab.isLoading else { last = nil; return nil }
                let json = try await self.pageScript(tab, PageScripts.loadStateBody, [:], in: nil, lite: true)
                let state = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? JSONObject ?? [:]
                let count = state["resources"] as? Int ?? 0
                guard state["ready"] as? String == "complete" else { last = nil; return nil }
                if last?.resources != count { last = (count, .now) }
                guard let since = last?.since else { return nil }
                return since.duration(to: .now) >= .milliseconds(500) ? tab : nil
            }
        }
        if let pattern = options["response"] {
            guard !pattern.isEmpty else {
                throw Failure("--response pattern cannot be empty")
            }
            let session = try tab.loadedSession()
            try await session.cdp.start()
            let bookmark = session.networkWaitBookmark()
            let matchesURL: (String) -> Bool
            if pattern.contains("*") {
                let mock = NetworkMock(pattern: pattern)
                matchesURL = { mock.matches($0) }
            } else {
                matchesURL = { $0.contains(pattern) }
            }
            let what = expectedStatus.map { "a \($0) response matching \(pattern)" } ?? "a response matching \(pattern)"
            return PageCondition(what: what) {
                session.hasMatchingResponse(since: bookmark, matchesURL: matchesURL, expectedStatus: expectedStatus) ? tab : nil
            }
        }
        if let expr = options["fn"] {
            guard !expr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw Failure("--fn expression cannot be empty")
            }
            return PageCondition(what: "expression \(expr.debugDescription)") {
                try await self.evaluatePredicate(tab, expr) ? tab : nil
            }
        }
        if let text = options["console"] {
            guard !text.isEmpty else {
                throw Failure("--console text cannot be empty")
            }
            let session = try tab.loadedSession()
            try await session.cdp.start()
            let startID = session.nextConsoleID
            return PageCondition(what: "console message containing \(text.debugDescription)") {
                session.hasConsoleMessage(since: startID, containing: text) ? tab : nil
            }
        }
        throw Failure("use: autoweb wait <ms> | <target> [--gone | --enabled] | --text <text> | --url <text> | --load | --response <pattern> [--status <code>] | --fn <expr> | --console <text>")
    }

    func askCondition(tab: Tab, in workspace: Workspace, target: String?, text: String?, urlPart: String?) -> PageCondition? {
        var descriptions: [String] = []
        if let target { descriptions.append(target) }
        if let text { descriptions.append("text \(text.debugDescription)") }
        if let urlPart { descriptions.append("URL containing \(urlPart)") }
        guard !descriptions.isEmpty else { return nil }

        return PageCondition(what: descriptions.joined(separator: " and ")) {
            var matchedTab = tab
            if let urlPart {
                guard let found = self.matchingURLTab(from: tab, in: workspace, containing: urlPart) else { return nil }
                matchedTab = found
            }
            if let target {
                let state = try await self.targetState(matchedTab, target, gone: false)
                guard PageCondition.TargetMode.visible.matches(state) else { return nil }
            }
            if let text {
                guard try await self.hasPageText(matchedTab, text) else { return nil }
            }
            return matchedTab
        }
    }

    static func elapsedSeconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = start.duration(to: .now)
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }
}
