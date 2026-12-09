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

        let condition = buildAskCondition(tab: tab, in: workspace, target: target, text: text, urlPart: urlPart)

        // Show the tab inside the existing window and open the inline AskBar; neither activates the app or raises the window.
        display(tab)
        tab.ask(question)
        defer { tab.cancelAsk() }

        let started = Date()
        let deadline = started.addingTimeInterval(Double(timeoutSeconds))

        while true {
            if tab.isClosed {
                throw Failure("tab \(tab.id) closed while asking the person")
            }
            if let condition {
                do {
                    if let matched = try await condition.check() {
                        let waited = Date().timeIntervalSince(started)
                        var note = "condition met (\(condition.what)) after \(String(format: "%.1f", waited)) s (the person didn't need to click Done)"
                        if matched !== tab {
                            note += " in tab \(matched.id)"
                        }
                        return Response(ok: true, sections: [.result(note)] + (await context(tab, in: workspace)))
                    }
                } catch let failure as Failure where failure.description.contains("invalid selector") || failure.description.contains("take a new snapshot") {
                    throw failure
                } catch is DialogOpened {
                    return await dialogResponse(tab, in: workspace)
                } catch {
                    // Mid-navigation evaluation failures mean the page is still transitioning.
                }
                // If the person clicked Done while the condition check was awaiting CDP, askMessage was cleared.
                if tab.askMessage == nil {
                    if tab.isClosed { throw Failure("tab \(tab.id) closed while asking the person") }
                    let waited = Date().timeIntervalSince(started)
                    return Response(ok: true, sections: [.result("the person clicked Done after \(String(format: "%.1f", waited)) s")] + (await context(tab, in: workspace)))
                }
            }

            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                throw Failure("timed out after \(timeoutSeconds) s waiting for the person (\(question))")
            }
            let slice = condition != nil ? min(0.25, remaining) : remaining
            if let answered = await tab.askAnswered.wait(timeout: .seconds(slice)) {
                if answered {
                    let waited = Date().timeIntervalSince(started)
                    return Response(ok: true, sections: [.result("the person clicked Done after \(String(format: "%.1f", waited)) s")] + (await context(tab, in: workspace)))
                }
                throw Failure("tab \(tab.id) closed while asking the person")
            }
        }
    }

    private struct AskCondition {
        let what: String
        let check: () async throws -> Tab?
    }

    private func buildAskCondition(tab: Tab, in workspace: Workspace, target: String?, text: String?, urlPart: String?) -> AskCondition? {
        var descriptions: [String] = []
        if let target { descriptions.append(target) }
        if let text { descriptions.append("text \(text.debugDescription)") }
        if let urlPart { descriptions.append("URL containing \(urlPart)") }
        guard !descriptions.isEmpty else { return nil }

        return AskCondition(what: descriptions.joined(separator: " and ")) {
            var matchedTab = tab
            if let urlPart {
                if tab.url.contains(urlPart) {
                    matchedTab = tab
                } else if let other = workspace.tabs.first(where: { $0 !== tab && !$0.isClosed && $0.url.contains(urlPart) }) {
                    matchedTab = other
                } else {
                    return nil
                }
            }
            if let target {
                let state = try await self.targetState(matchedTab, target, gone: false)
                guard state == "ready" || state == "disabled" else { return nil }
            }
            if let text {
                let json = try await self.pageScript(matchedTab, PageScripts.hasTextBody, ["text": text], in: nil, lite: true)
                guard json == "true" else { return nil }
            }
            return matchedTab
        }
    }
}
