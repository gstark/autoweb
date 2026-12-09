import AppKit
import AutowebCore
import CEFBridge
import Darwin

// MARK: - Workspace persistence

/// `<root>/workspaces.json`: the open workspaces and tabs, saved one second after a change and once more at quit.
/// Restored tabs stay unloaded (no browser, no renderer) until they are shown or an agent's command needs them.
extension Browser {
    /// The active-running clock and each tab's last use on it, beside workspaces.json.
    private struct ActivityFile: Codable {
        var accumulatedSeconds: TimeInterval
        var tabMarks: [String: TimeInterval]
    }

    private var activityFile: URL? {
        workspacesFile?.deletingLastPathComponent().appending(path: "activity.json")
    }

    /// Reads workspaces.json and adds its workspaces with unloaded tabs. Returns the thumbnail keys the restored tabs
    /// still use, so the rest can be deleted.
    func restoreWorkspaces() -> Set<String> {
        guard let file = workspacesFile else { return [] }
        let marks = loadActivity()
        let state: SavedState
        switch SavedWorkspacesStore.load(from: file, logsFolder: logsFolder) {
        case .missing:
            return []
        case .corrupt(let path, let reason):
            savingPaused = true
            model.workspacesProblem = "workspaces.json could not be read (\(reason)). It was kept at \(path). "
                + "Workspaces are not saved until Autoweb restarts."
            return []
        case .loaded(let loaded):
            state = loaded
        }
        restoring = true
        defer { restoring = false }
        var keep: Set<String> = []
        var usedIDs: Set<Int> = []
        for saved in state.workspaces {
            guard model.workspace(named: saved.name) == nil,
                  let workspace = try? createWorkspace(name: saved.name, profileName: saved.profileName) else { continue }
            let config = effectiveConfig(for: workspace)
            for savedTab in saved.tabs {
                // A hand-edited file can repeat an id; the tab still comes back, with a new number.
                let id = usedIDs.contains(savedTab.id) || savedTab.id < 1 ? nil : savedTab.id
                let tab = add(nil, url: savedTab.url, to: workspace, after: nil, id: id, title: savedTab.title)
                usedIDs.insert(tab.id)
                tab.lastUsedAt = savedTab.lastUsedAt ?? Date()
                tab.lastActiveMark = marks[String(savedTab.id)] ?? activeClock.elapsed()
                tab.isMuted = !config.backgroundAudio
                if workspace.profileName != nil {
                    tab.savedSessionStorage = savedTab.sessionStorage
                    if let name = savedTab.thumbnailFile, name == ThumbnailStore.fileName(for: tab) {
                        tab.savedThumbnailFile = name
                        thumbnails.loadSaved(tabID: tab.id, fileName: name)
                        keep.insert(String(name.dropLast(4)))
                    }
                }
                if savedTab.id == saved.currentTabID { workspace.currentTabID = tab.id }
            }
            if workspace.currentTabID == nil { workspace.currentTabID = workspace.tabs.first?.id }
            if workspace.tabs.isEmpty { model.remove(workspace) }
        }
        return keep
    }

    /// Saves one second after the last change, so a burst of changes writes the file once.
    func scheduleSave() {
        guard workspacesFile != nil, !savingPaused, !restoring, !quitting else { return }
        saveTask?.cancel()
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, !Task.isCancelled else { return }
            await self.captureSessionStorage()
            guard !Task.isCancelled, !self.quitting else { return }
            self.saveNow()
        }
    }

    /// Writes workspaces.json and the activity file now.
    func saveNow() {
        guard let file = workspacesFile, !savingPaused else { return }
        do {
            try SavedWorkspacesStore.save(savedState(), to: file)
        } catch {
            FileHandle.standardError.write(Data("autoweb: could not save workspaces: \(error)\n".utf8))
        }
        saveActivity()
    }

    /// At quit, before terminate closes the tabs: the last save, and nothing more after it.
    func prepareForQuit() {
        guard !quitting else { return }
        saveTask?.cancel()
        saveNow()
        quitting = true
        sweepTimer?.invalidate()
        sweepTimer = nil
        memoryPressure?.cancel()
        memoryPressure = nil
    }

    private func savedState() -> SavedState {
        let workspaces = model.workspaces.map { workspace in
            SavedWorkspace(
                name: workspace.name, profileName: workspace.profileName,
                tabs: workspace.tabs.filter { !$0.isClosed }.map { tab in
                    // Only a named profile's tabs keep their picture and their sessionStorage across a relaunch.
                    let named = workspace.profileName != nil
                    let hasPicture = thumbnails[tab.id] != nil || tab.savedThumbnailFile != nil
                    let storage = named ? tab.savedSessionStorage.flatMap { $0.isEmpty ? nil : $0 } : nil
                    return SavedTab(id: tab.id, url: tab.url, title: tab.title, sessionStorage: storage,
                                    thumbnailFile: named && hasPicture ? ThumbnailStore.fileName(for: tab) : nil,
                                    lastUsedAt: tab.lastUsedAt)
                },
                currentTabID: workspace.currentTabID)
        }
        return SavedState(displayedTabID: model.displayedTabID, workspaces: workspaces)
    }

    /// Reads each loaded tab's sessionStorage for its origin. A frozen, closed or busy tab keeps what it had.
    func captureSessionStorage() async {
        let tabs = model.workspaces.filter { $0.profileName != nil }.flatMap(\.tabs)
            .filter { $0.isAttached && !$0.isClosed && !$0.isFrozen && $0.dialog == nil && Tab.webOrigin(of: $0.url) != nil }
        for tab in tabs {
            guard let json = try? await tab.cdp.evaluate(
                "JSON.stringify(Object.fromEntries(Object.entries(window.sessionStorage)))", timeout: .seconds(2)),
                  let items = try? JSONDecoder().decode([String: String].self, from: Data(json.utf8)) else { continue }
            tab.savedSessionStorage = items
        }
    }

    private func loadActivity() -> [String: TimeInterval] {
        guard let url = activityFile, let data = FileManager.default.contents(atPath: url.path),
              let saved = try? JSONDecoder().decode(ActivityFile.self, from: data) else { return [:] }
        activeClock = .resumed(from: saved.accumulatedSeconds)
        return saved.tabMarks
    }

    private func saveActivity() {
        guard let url = activityFile else { return }
        var marks: [String: TimeInterval] = [:]
        for tab in model.allTabs { marks[String(tab.id)] = tab.lastActiveMark }
        let file = ActivityFile(accumulatedSeconds: activeClock.elapsed(), tabMarks: marks)
        guard let data = try? JSONEncoder().encode(file) else { return }
        try? PrivateFile.write(data, toPath: url.path)
    }
}

// MARK: - Lazy loading, freezing, unloading and cleanup

extension Browser {
    /// How long a hidden tab stays idle before its page freezes.
    static let freezeAfter: TimeInterval = 5 * 60
    /// How often idle tabs are checked.
    static let sweepInterval: TimeInterval = 60

    /// Commands that never act on the workspace's current tab, so they never load it.
    static let leaveTabUnloaded: Set<String> = [
        "tab new", "tab list", "tab close", "tab select", "show", "clipboard get", "clipboard set",
    ]

    /// Before a command on the current tab: an unloaded tab loads and a frozen one wakes.
    func prepareCurrentTab(_ request: Request) async throws {
        guard !Self.leaveTabUnloaded.contains(request.command),
              let tab = model.workspace(named: request.workspace)?.currentTab else { return }
        try await ensureLoaded(tab)
        if tab.isFrozen {
            tab.isFrozen = false
            _ = try? await tab.cdp.send("Page.setWebLifecycleState", ["state": "active"], timeout: .seconds(5))
        }
        noteUse(tab)
    }

    /// Gives an unloaded tab a browser and loads its URL, with its saved sessionStorage put back before the page's
    /// scripts run. Two callers at once share one load.
    func ensureLoaded(_ tab: Tab) async throws {
        if let pending = loadingTabs[tab.id] { return try await pending.value }
        guard tab.isUnloaded, !tab.isClosed, let workspace = tab.workspace else { return }
        let task = Task { @MainActor in
            defer { self.loadingTabs[tab.id] = nil }
            let url = tab.url
            let view = self.newView(in: workspace, url: "about:blank")
            tab.bind(view)
            view.isActive = self.model.displayedTabID == tab.id
            tab.beginLoadWait()
            guard await tab.waitForLoad(timeout: Self.closeTimeout) != .closed else {
                throw Failure("tab \(tab.id) closed before it loaded")
            }
            try await tab.cdp.start()
            await tab.syncPendingStorageScript()
            var restoreScript: String?
            if let items = tab.savedSessionStorage, !items.isEmpty, let origin = Tab.webOrigin(of: url) {
                let source = SavedWorkspacesStore.sessionStorageRestoreScript(items, origin: origin)
                let reply = try? await tab.cdp.send("Page.addScriptToEvaluateOnNewDocument", ["source": source], timeout: .seconds(5))
                restoreScript = reply?["identifier"] as? String
            }
            if tab.zoom != 1 { view.zoomLevel = Self.zoomLevel(for: tab.zoom) }
            if url != "about:blank", !url.isEmpty {
                tab.load(url)
                _ = await tab.waitForLoad(timeout: .seconds(Self.defaultLoadSeconds))
            }
            // The saved sessionStorage is for this first load alone. Left in, the script would run on every later
            // document of the origin and bring back what a logout or the page itself cleared.
            if let restoreScript {
                _ = try? await tab.cdp.send("Page.removeScriptToEvaluateOnNewDocument", ["identifier": restoreScript], timeout: .seconds(5))
            }
        }
        loadingTabs[tab.id] = task
        try await task.value
    }

    /// Chromium's zoom level for a zoom factor: each level is 20% larger.
    static func zoomLevel(for factor: Double) -> Double {
        log(factor) / log(1.2)
    }

    func noteUse(_ tab: Tab) {
        tab.lastUsedAt = Date()
        tab.lastActiveMark = activeClock.elapsed()
    }

    func thaw(_ tab: Tab) {
        guard tab.isFrozen else { return }
        tab.isFrozen = false
        Task { _ = try? await tab.cdp.send("Page.setWebLifecycleState", ["state": "active"], timeout: .seconds(5)) }
    }

    /// Starts the idle sweep and the memory pressure watch.
    func startLifecycle() {
        let timer = Timer(timeInterval: Self.sweepInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sweep(underPressure: false) }
        }
        RunLoop.main.add(timer, forMode: .common)
        sweepTimer = timer
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.sweep(underPressure: true) }
        }
        source.resume()
        memoryPressure = source
    }

    /// Closes tabs unused for `close-unused-days` of running time, unloads tabs idle for `unload-minutes` (a quarter
    /// of that under memory pressure), and freezes other hidden idle pages. The displayed tab, a tab waiting on the
    /// person, a tab that records a video (unloading would end the recording), and every tab of a workspace with a
    /// command running are left alone.
    func sweep(underPressure: Bool) {
        guard !quitting else { return }
        let now = Date()
        let windowSeen = window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
        var closing: [Tab] = []
        for workspace in model.workspaces where !workspace.isWorking {
            let config = effectiveConfig(for: workspace)
            for tab in workspace.tabs where !tab.isClosed && tab.dialog == nil && tab.askMessage == nil
                && tab.loginChallenge == nil && loadingTabs[tab.id] == nil && tab.recorder == nil {
                let shown = windowSeen && tab.id == model.displayedTabID
                if shown { continue }
                if activeClock.isExpired(lastActiveAt: tab.lastActiveMark, closeUnusedDays: config.closeUnusedDays) {
                    closing.append(tab)
                    continue
                }
                let idle = now.timeIntervalSince(tab.lastUsedAt)
                var unloadAfter = TimeInterval(config.unloadMinutes) * 60
                if underPressure { unloadAfter = max(60, unloadAfter / 4) }
                if config.unload, !tab.isUnloaded, tab.id != model.displayedTabID, idle >= unloadAfter {
                    tab.unload()
                } else if tab.isAttached, !tab.isFrozen, !tab.isLoading, idle >= Self.freezeAfter {
                    tab.isFrozen = true
                    Task { _ = try? await tab.cdp.send("Page.setWebLifecycleState", ["state": "frozen"], timeout: .seconds(5)) }
                }
            }
        }
        for tab in closing {
            logCleanup("closed tab \(tab.id) in workspace \(tab.workspace?.name ?? "?") (\(tab.url)): unused for "
                + "\(effectiveConfig(for: tab.workspace).closeUnusedDays) active day(s)")
            Task { await closeTab(tab) }
        }
    }

    /// One line in `<logs>/cleanup.log`, created 0600, never through a symlink.
    func logCleanup(_ message: String) {
        guard (try? PrivateFile.createDirectory(logsFolder)) != nil else { return }
        let fd = Darwin.open(logsFolder.appending(path: "cleanup.log").path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        fchmod(fd, 0o600)
        SocketClient.writeAll(fd, Data("\(Date().ISO8601Format()) \(message)\n".utf8))
    }

    /// The settings that apply to a workspace's tabs now: workspace > profile > global > default.
    func effectiveConfig(for workspace: Workspace?) -> EffectiveTabConfig {
        profiles.config.hierarchy().effective(workspace: workspace?.name, profile: workspace?.profileName)
    }

    /// The Dashboard's Mute and Unmute.
    func personToggleMute(_ id: Int) {
        guard let tab = model.tab(id: id) else { return }
        tab.muteSetByPerson = true
        tab.isMuted.toggle()
    }
}

// MARK: - config

extension Browser {
    func config(_ request: Request) async throws -> Response {
        let response = try configNow(request)
        // `adblock` takes effect on the tabs before the reply, so the next command's page is already filtered.
        if request.command != "config get", request.command != "config list" { await syncAdBlock() }
        return response
    }

    private func configNow(_ request: Request) throws -> Response {
        if request.command == "config list" {
            let (workspace, profile) = try configTarget(request)
            let lines = ConfigResolver.resolveAll(
                workspace: ScopedConfig(name: workspace, values: profiles.config.hierarchy().workspaces[workspace] ?? [:]),
                profile: profile.map { ScopedConfig(name: $0, values: profiles.config.hierarchy().profiles[$0] ?? [:]) },
                global: profiles.config.hierarchy().global
            ).map(ConfigResolver.formatLine)
            return Response(ok: true, sections: [
                Section("Config", lines.joined(separator: "\n"), format: .lines),
                Section("Scope", "- Workspace: \(workspace)\n- Profile: \(profile ?? "none (ephemeral)")", format: .fields, context: true),
            ])
        }
        let key = try ConfigKey.parse(request.args[0])
        switch request.command {
        case "config get":
            let (workspace, profile) = try configTarget(request)
            let resolved = profiles.config.hierarchy().resolve(key: key, workspace: workspace, profile: profile)
            let fields = ["- Source: \(resolved.source)", "- Meaning: \(key.meaning(for: resolved.typedValue))"]
            return Response(ok: true, sections: [.result(resolved.value), Section("Config", fields.joined(separator: "\n"), format: .fields, context: true)])
        case "config set":
            var value = try ConfigValue.validate(key: key, rawValue: request.args[1])
            if case .proxy(var spec?) = value, let password = request.options["proxy-password"] {
                spec.password = password
                value = .proxy(spec)
            }
            let scope = try configScope(request)
            try setConfig(key, value, scope: scope)
            return Response(ok: true, sections: [.result("\(key)=\(value.displayValue) for \(scope)")])
        default:
            let scope = try configScope(request)
            try setConfig(key, nil, scope: scope)
            return Response(ok: true, sections: [.result("removed \(key) from \(scope)")])
        }
    }

    /// Writes one setting and applies what takes effect at once: a profile's proxy, and the tabs' mute.
    func setConfig(_ key: ConfigKey, _ value: ConfigValue?, scope: ConfigScope) throws {
        try profiles.config.set(key, to: value, scope: scope)
        switch key {
        case .proxy:
            if case .profile(let name) = scope, let profile = profiles.loaded(name) {
                try profiles.apply(profiles.config.proxy(for: name), to: profile)
            }
        case .backgroundAudio:
            for workspace in model.workspaces {
                let muted = !effectiveConfig(for: workspace).backgroundAudio
                for tab in workspace.tabs where !tab.muteSetByPerson { tab.isMuted = muted }
            }
        default:
            break
        }
    }

    /// The workspace and the profile `config get` and `config list` resolve for: -p, else the open workspace's.
    private func configTarget(_ request: Request) throws -> (workspace: String, profile: String?) {
        if let profile = request.profile { try ProfileStore.checkName(profile) }
        return (request.workspace, request.profile ?? model.workspace(named: request.workspace)?.profileName)
    }

    /// Where `config set` and `config unset` write: --global, else -p's profile, else the workspace.
    private func configScope(_ request: Request) throws -> ConfigScope {
        if request.options["global"] != nil { return .global }
        if let profile = request.profile {
            try ProfileStore.checkName(profile)
            return .profile(profile)
        }
        guard request.workspace.wholeMatch(of: #/[A-Za-z0-9._-]{1,64}/#) != nil else {
            throw Failure("a workspace name is 1 to 64 letters, digits, dots, dashes or underscores; not '\(request.workspace)'")
        }
        return .workspace(request.workspace)
    }
}

// MARK: - The workspace clipboard

extension Browser {
    func clipboard(_ request: Request) throws -> Response {
        let workspace = try existingWorkspace(request)
        if request.command == "clipboard set" {
            workspace.clipboard.setFromCLI(request.args[0])
            let count = request.args[0].count
            return Response(ok: true, sections: [.bare("the clipboard of workspace \(workspace.name) holds \(count) character(s); every page in it can paste them")])
        }
        guard let text = workspace.clipboard.text else {
            return Response(ok: true, sections: [.bare("the clipboard of workspace \(workspace.name) is empty")])
        }
        let origin = workspace.clipboard.origin.map { "\($0) (only pages there can paste it)" } ?? "any page in the workspace"
        return Response(ok: true, sections: [.result(text), Section("Clipboard", "- From: \(origin)", format: .fields, context: true)])
    }

    /// A page's call on the clipboard binding. Right after the person's own click or key the Mac's clipboard is used;
    /// otherwise the workspace's, where a page reads only what its own origin (or the CLI) put there.
    func clipboardCall(from tab: Tab, _ params: JSONObject) {
        guard params["name"] as? String == ClipboardScripts.defaultBindingName,
              let payload = params["payload"] as? String, let context = params["executionContextId"] as? Int,
              let message = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? JSONObject,
              let id = message["id"] as? Int, let op = message["op"] as? String,
              let workspace = tab.workspace else { return }
        let origin = message["origin"] as? String ?? "null"
        let route = ClipboardRoutingPolicy.decide(lastAgentInputAt: workspace.lastAgentInputAt,
                                                  lastHumanInputAt: model.lastHumanInputAt)
        let redactor = SecretRedactor(secrets[workspace.name] ?? [])
        var reply: JSONObject
        switch op {
        case "write":
            guard let text = message["text"] as? String else {
                reply = ["ok": false, "denied": true]
                break
            }
            if route == .system {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            } else {
                workspace.clipboard.setFromPage(text, origin: origin)
                tab.events.append("clipboard: copied \(WorkspaceClipboard.quoted(text, limit: 80, redactor: redactor)) from \(origin)")
            }
            reply = ["ok": true]
        case "read":
            if route == .system {
                reply = ["ok": true, "text": NSPasteboard.general.string(forType: .string) ?? ""]
            } else if let text = workspace.clipboard.read(forOrigin: origin) {
                reply = ["ok": true, "text": text]
                if message["event"] as? String == "paste" {
                    tab.events.append("clipboard: pasted \(text.count) character(s) into \(origin)")
                }
            } else if !workspace.clipboard.isEmpty {
                reply = ["ok": false, "denied": true]
                tab.events.append("clipboard: blocked \(origin) from reading what \(workspace.clipboard.origin ?? "another origin") copied")
            } else {
                reply = ["ok": true, "text": ""]
            }
        default:
            reply = ["ok": false, "denied": true]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: reply, options: [.withoutEscapingSlashes]) else { return }
        let json = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        let replyName = WorkspaceClipboard.json(ClipboardScripts.replyFunctionName())
        let expression = "globalThis[\(replyName)](\(id), \(json))"
        Task { _ = try? await tab.cdp.send("Runtime.evaluate", ["expression": expression, "contextId": context], timeout: .seconds(5)) }
    }
}
