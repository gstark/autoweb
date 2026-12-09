import AutowebCore
import Foundation

/// `wait`: a pause, an element (shown, gone or enabled), text, a URL, a finished load with a quiet network,
/// a network response, a JS predicate, or a console message.
extension Browser {
    private static let waitConditionOptionKeys = ["gone", "enabled", "text", "url", "load", "response", "status", "fn", "console"]

    func wait(_ request: Request) async throws -> Response {
        let (workspace, tab) = try currentTab(request)
        let options = request.options
        let seconds = Double(request.timeout.map { max(1, $0 - 1) } ?? Self.defaultLoadSeconds)
        let arg = request.args.first
        let hasConditionOption = Self.waitConditionOptionKeys.contains { options[$0] != nil }

        if let arg, let ms = Double(arg), !hasConditionOption {
            guard ms >= 0, ms / 1000 <= seconds else {
                throw Failure("wait \(Self.number(ms)) ms is longer than the timeout; give --timeout \(Int(ms / 1000) + 2) or more")
            }
            try await Task.sleep(for: .milliseconds(ms))
            return await tabReply("waited \(Self.number(ms)) ms", tab: tab, in: workspace)
        }

        let condition: PageCondition
        let started: ContinuousClock.Instant
        var matched: Tab?
        do {
            condition = try await waitCondition(for: request, tab: tab, in: workspace)
            started = ContinuousClock.Instant.now
            let deadline = started.advanced(by: .seconds(seconds))
            while true {
                if tab.session?.dialog != nil { throw DialogOpened() }
                do {
                    if let found = try await condition.check() {
                        matched = found
                        break
                    }
                } catch let error as PageError where error.isTransient {
                    // Mid-navigation context reloads resolve once the new document settles.
                }
                if tab.session?.dialog != nil { throw DialogOpened() }
                if tab.isClosed { throw Failure("tab \(tab.id) closed while waiting for \(condition.what)") }
                if ContinuousClock.Instant.now > deadline {
                    throw Failure("timed out after \(Self.number(seconds)) s waiting for \(condition.what)")
                }
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch is DialogOpened {
            return await dialogResponse(tab, in: workspace)
        }
        let waited = Self.elapsedSeconds(since: started)
        var result = waited < 0.1 ? "already true: \(condition.what)" : "waited \(String(format: "%.1f", waited)) s for \(condition.what)"
        if let matched, matched !== tab {
            result += " in tab \(matched.id), which is \(matched.id == workspace.currentTabID ? "now the current tab" : "not current; autoweb tab select \(matched.id) drives it")"
        }
        return await tabReply(result, tab: tab, in: workspace)
    }
}
