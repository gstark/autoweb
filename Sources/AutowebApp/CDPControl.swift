import AutowebCore
import Foundation

/// DevTools endpoint (`cdp url`, `cdp targets`, `cdp call`) and extension management (`ext list`, `ext load`, `ext remove`).
extension Browser {
    /// The tab's DevTools target id. A page target's id is its main frame's id, which Page.getFrameTree names.
    func targetID(of tab: Tab) async -> String? {
        if let id = tab.session?.targetID { return id }
        guard let session = tab.liveSession,
              let tree = try? await session.cdp.send("Page.getFrameTree", timeout: .seconds(3)),
              let frame = (tree["frameTree"] as? JSONObject)?["frame"] as? JSONObject,
              let id = frame["id"] as? String else { return nil }
        session.targetID = id
        return id
    }

    /// Every open tab by target id, fetched concurrently for the CDP proxy's /json/list.
    func cdpTabMap() async -> [String: CDPTabInfo] {
        let entries = model.workspaces.flatMap { workspace in
            workspace.tabs.map { (workspace: workspace.name, tab: $0) }
        }
        return await withTaskGroup(of: (String, CDPTabInfo)?.self) { group in
            for entry in entries {
                group.addTask {
                    guard let id = await self.targetID(of: entry.tab) else { return nil }
                    return (id, CDPTabInfo(workspace: entry.workspace, tabID: entry.tab.id))
                }
            }
            var map: [String: CDPTabInfo] = [:]
            for await pair in group {
                if let (id, info) = pair { map[id] = info }
            }
            return map
        }
    }

    private func requireProxy() throws -> CDPProxy {
        guard let cdpProxy else { throw Failure("the local DevTools endpoint did not start; see Autoweb's log") }
        return cdpProxy
    }

    func cdpURL(_ request: Request) async throws -> Response {
        let proxy = try requireProxy()
        var fields = ["- Browser: \(proxy.browserWebSocketURL ?? "not ready yet; ask again in a moment")"]
        if let workspace = model.workspace(named: request.workspace) {
            fields.append("- Targets: \(proxy.url)/json/list?workspace=\(workspace.name)")
            if let tab = workspace.currentTab, let id = await targetID(of: tab) {
                fields.append("- Tab: \(tab.id)")
                fields.append("- Page: \(proxy.pageWebSocketURL(id))")
            }
        }
        fields.append("- Note: Page.bringToFront is a no-op here, so a client never raises Autoweb")
        return Response(ok: true, sections: [.result(proxy.url), Section("CDP", fields.joined(separator: "\n"), format: .fields, context: true)])
    }

    func cdpTargets(_ request: Request) async throws -> Response {
        let proxy = try requireProxy()
        let workspaces = model.workspace(named: request.workspace).map { [$0] } ?? model.workspaces
        let tabs = workspaces.flatMap { workspace in workspace.tabs.map { (workspace: workspace, tab: $0) } }
        let idsByTabID = await withTaskGroup(of: (Int, String?).self) { group in
            for item in tabs {
                group.addTask { (item.tab.id, await self.targetID(of: item.tab)) }
            }
            var out: [Int: String] = [:]
            for await (tabID, targetID) in group {
                if let targetID { out[tabID] = targetID }
            }
            return out
        }
        let lines = tabs.map { workspace, tab in
            let id = idsByTabID[tab.id]
            let current = workspace.currentTabID == tab.id ? " (current)" : ""
            return "- tab \(tab.id)\(current) in \(workspace.name): target \(id ?? "unknown"), "
                + "\(tab.title.isEmpty ? "untitled" : tab.title) <\(tab.url)>"
                + (id.map { " \(proxy.pageWebSocketURL($0))" } ?? "")
        }
        return Response(ok: true, sections: [Section("Targets", lines.isEmpty ? "no tabs are open" : lines.joined(separator: "\n"), format: .lines)])
    }

    func cdpCall(_ request: Request) async throws -> Response {
        let (workspace, tab) = try currentTab(request)
        let method = request.args[0]
        guard method.wholeMatch(of: #/[A-Za-z]+\.[A-Za-z]+/#) != nil else {
            throw Failure("a DevTools method is Domain.method, such as Runtime.evaluate; not '\(method)'")
        }
        // Raising the window would take the person's focus, whichever channel asks.
        if CDPMethodPolicy.noOps.contains(method) {
            return await tabReply([.result("{}", format: .json)], tab: tab, in: workspace)
        }
        // Autoweb owns its tabs and process, so direct CDP calls enforce the same refusals as the WebSocket proxy.
        if let reason = CDPMethodPolicy.refused[method] {
            throw Failure(reason)
        }
        var params: JSONObject = [:]
        if request.args.count > 1 {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(request.args[1].utf8))) as? JSONObject else {
                throw Failure("the params must be a JSON object, such as '{\"expression\":\"1+1\"}'")
            }
            params = object
        }
        let result = try await tab.loadedSession().cdp.send(method, params, timeout: .seconds(loadSeconds(request)))
        let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes])
        return await tabReply([.result(String(decoding: data, as: UTF8.self), format: .json)], tab: tab, in: workspace)
    }

    func extensionList() -> Response {
        let lines = extensions.records.map { record in
            let profiles = Self.extensionScope(record)
            let state = extensions.isActive(record.id) ? "active" : "inactive until Autoweb restarts"
            return "- \(record.id): \(record.name) \(record.version) (manifest v\(record.manifestVersion)), \(profiles), \(state); "
                + "source \(record.sourcePath)"
        }
        return Response(ok: true, sections: [Section("Extensions", lines.isEmpty ? "no extensions are installed" : lines.joined(separator: "\n"), format: .lines)])
    }

    /// Chrome loads an unpacked extension into every persistent profile whatever profile `ext load` named, so the reply
    /// says that first and keeps the requested profile as a note.
    private static func extensionScope(_ record: ExtensionStore.Record) -> String {
        record.profiles == ["*"]
            ? "all persistent profiles"
            : "all persistent profiles (requested for profile \(record.profiles.joined(separator: ", ")))"
    }

    func loadExtension(_ request: Request) async throws -> Response {
        if let profile = request.profile { try ProfileStore.checkName(profile) }
        // The CLI makes the path absolute; the app's own working directory means nothing to the caller.
        guard request.args[0].hasPrefix("/") else { throw Failure("ext load needs an absolute path, not '\(request.args[0])'") }
        let record = try await extensions.load(request.args[0], profile: request.profile)
        let fields = [
            "- ID: \(record.id)",
            "- Name: \(record.name)",
            "- Staged: \(record.stagedPath)",
            "- Profiles: \(Self.extensionScope(record))",
            "- Note: \(ExtensionStore.restartNote)",
            "- Note: Chrome loads an unpacked extension into every persistent profile and the global context, never into an ephemeral one",
        ]
        return Response(ok: true, sections: [Section("Extension", fields.joined(separator: "\n"), format: .fields)])
    }

    func removeExtension(_ id: String) throws -> Response {
        let active = extensions.isActive(id)
        let record = try extensions.remove(id)
        let note = active ? "; this session keeps it loaded until Autoweb restarts" : ""
        return Response(ok: true, sections: [.bare("removed extension \(record.id) (\(record.name))\(note)")])
    }
}
