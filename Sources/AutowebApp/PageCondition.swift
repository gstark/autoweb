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

    /// A page often finishes in a tab it opens (a login popup, a share page): any tab of the workspace counts.
    func matchingURLTab(from tab: Tab, in workspace: Workspace, containing part: String) -> Tab? {
        if tab.url.contains(part) { return tab }
        return workspace.tabs.first { $0 !== tab && !$0.isClosed && $0.url.contains(part) }
    }

    func waitCondition(for request: Request, tab: Tab, in workspace: Workspace) throws -> PageCondition {
        let options = request.options
        if let target = request.args.first {
            let mode: PageCondition.TargetMode = options["gone"] != nil ? .gone : options["enabled"] != nil ? .enabled : .visible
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
        throw Failure("use: autoweb wait <ms> | <target> [--gone | --enabled] | --text <text> | --url <text> | --load")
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
