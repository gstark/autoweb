import AutowebCore
import Foundation

/// `wait`: a pause, an element (shown, gone or enabled), text, a URL, or a finished load with a quiet network.
extension Browser {
    func wait(_ request: Request) async throws -> Response {
        let (workspace, tab) = try currentTab(request)
        let options = request.options
        let seconds = Double(request.timeout.map { max(1, $0 - 1) } ?? Self.defaultLoadSeconds)
        let arg = request.args.first

        if let arg, let ms = Double(arg), options["gone"] == nil, options["enabled"] == nil {
            guard ms >= 0, ms / 1000 <= seconds else {
                throw Failure("wait \(Self.number(ms)) ms is longer than the timeout; give --timeout \(Int(ms / 1000) + 2) or more")
            }
            try await Task.sleep(for: .milliseconds(ms))
            return Response(ok: true, sections: [.result("waited \(Self.number(ms)) ms")] + (await context(tab, in: workspace)))
        }

        let what: String
        let check: () async throws -> Tab?
        if let target = arg {
            let gone = options["gone"] != nil, enabled = options["enabled"] != nil
            what = gone ? "\(target) to go" : enabled ? "\(target) to be enabled" : target
            check = {
                let state = try await self.targetState(tab, target, gone: gone)
                let met = gone ? state != "ready" && state != "disabled" : state == "ready" || (!enabled && state == "disabled")
                return met ? tab : nil
            }
        } else if let text = options["text"] {
            what = "text \(text.debugDescription)"
            check = {
                let json = try await self.pageScript(tab, PageScripts.hasTextBody, ["text": text], in: nil, lite: true)
                return json == "true" ? tab : nil
            }
        } else if let part = options["url"] {
            what = "a URL containing \(part)"
            // A page often finishes in a tab it opens (a login popup, a share page): any tab of the workspace counts.
            check = {
                if tab.url.contains(part) { return tab }
                return workspace.tabs.first { $0 !== tab && !$0.isClosed && $0.url.contains(part) }
            }
        } else if options["load"] != nil {
            what = "the page to load and the network to go quiet"
            var last: (resources: Int, since: Date)?
            check = {
                guard !tab.isLoading else { last = nil; return nil }
                let json = try await self.pageScript(tab, PageScripts.loadStateBody, [:], in: nil, lite: true)
                let state = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? JSONObject ?? [:]
                let count = state["resources"] as? Int ?? 0
                guard state["ready"] as? String == "complete" else { last = nil; return nil }
                if last?.resources != count { last = (count, Date()) }
                return Date().timeIntervalSince(last!.since) >= 0.5 ? tab : nil
            }
        } else {
            throw Failure("use: autoweb wait <ms> | <target> [--gone | --enabled] | --text <text> | --url <text> | --load")
        }

        let started = Date()
        var matched: Tab?
        do {
            while true {
                if let found = try await check() {
                    matched = found
                    break
                }
                if tab.isClosed { throw Failure("tab \(tab.id) closed while waiting for \(what)") }
                if Date().timeIntervalSince(started) > seconds {
                    throw Failure("timed out after \(Self.number(seconds)) s waiting for \(what)")
                }
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch is DialogOpened {
            return await dialogResponse(tab, in: workspace)
        }
        let waited = Date().timeIntervalSince(started)
        var result = waited < 0.1 ? "already true: \(what)" : "waited \(String(format: "%.1f", waited)) s for \(what)"
        if let matched, matched !== tab {
            result += " in tab \(matched.id), which is \(matched.id == workspace.currentTabID ? "now the current tab" : "not current; autoweb tab select \(matched.id) drives it")"
        }
        return Response(ok: true, sections: [.result(result)] + (await context(tab, in: workspace)))
    }

    /// "ready" (shown and enabled), "disabled", "hidden" or "missing". A ref from an older page is missing to
    /// --gone and an error otherwise, since it can never show again.
    func targetState(_ tab: Tab, _ target: String, gone: Bool) async throws -> String {
        do {
            let located = try await inspect(tab, target)
            if !located.info.visible { return "hidden" }
            return located.info.disabled ? "disabled" : "ready"
        } catch let failure as Failure where Self.mayAppear(failure) {
            return "missing"
        } catch let failure as Failure where gone && failure.description.contains("take a new snapshot") {
            return "missing"
        }
    }
}
