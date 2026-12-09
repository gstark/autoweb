import AutowebCore
import Foundation

/// `ask <question> [target] [--text <text>] [--url <part>] [--timeout <seconds>]`.
/// Renders the non-activating AskBar over the tab and races the person clicking Done against optional completion
/// conditions without ever activating Autoweb or raising its window.
extension Browser {
    func ask(_ request: Request) async throws -> Response {
        let (workspace, tab) = try currentTab(request)
        let question = request.args[0]
        let target = request.args.count > 1 ? request.args[1] : nil
        let text = request.options["text"]
        let urlPart = request.options["url"]
        let timeoutSeconds = request.timeout ?? 600

        let condition = askCondition(tab: tab, in: workspace, target: target, text: text, urlPart: urlPart)

        // Show the tab inside the existing window and open the inline AskBar; neither activates the app or raises the window.
        display(tab)
        tab.ask(question)
        defer { tab.cancelAsk() }

        let started = ContinuousClock.Instant.now
        let deadline = started.advanced(by: .seconds(timeoutSeconds))

        while true {
            if tab.isClosed {
                throw Failure("tab \(tab.id) closed while asking the person")
            }
            if let condition {
                do {
                    if let matched = try await condition.check() {
                        let waited = Self.elapsedSeconds(since: started)
                        var note = "condition met (\(condition.what)) after \(String(format: "%.1f", waited)) s (the person didn't need to click Done)"
                        if matched !== tab {
                            note += " in tab \(matched.id)"
                        }
                        return await tabReply(note, tab: tab, in: workspace)
                    }
                } catch is DialogOpened {
                    return await dialogResponse(tab, in: workspace)
                } catch let error as PageError where error.isTransient {
                    // Mid-navigation or missing-target errors mean the page is still transitioning.
                } catch is CancellationError {
                    // Transient cancellation while the page transitions.
                }
                // If the person clicked Done while the condition check was awaiting CDP, askMessage was cleared.
                if tab.askMessage == nil {
                    if tab.isClosed { throw Failure("tab \(tab.id) closed while asking the person") }
                    let waited = Self.elapsedSeconds(since: started)
                    return await tabReply("the person clicked Done after \(String(format: "%.1f", waited)) s", tab: tab, in: workspace)
                }
            }

            let remaining = ContinuousClock.Instant.now.duration(to: deadline)
            if remaining <= .zero {
                throw Failure("timed out after \(timeoutSeconds) s waiting for the person (\(question))")
            }
            let slice: Duration = condition != nil ? min(.milliseconds(250), remaining) : remaining
            if let answered = await tab.askAnswered.wait(timeout: slice) {
                if answered {
                    let waited = Self.elapsedSeconds(since: started)
                    return await tabReply("the person clicked Done after \(String(format: "%.1f", waited)) s", tab: tab, in: workspace)
                }
                throw Failure("tab \(tab.id) closed while asking the person")
            }
        }
    }
}
