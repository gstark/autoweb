import AppKit
import AutowebCore
import CEFBridge

/// Runs the CLI's requests against the model. Every method runs on the main actor, where CEF calls back too.
@MainActor
final class Browser {
    let model: BrowserModel
    let window: NSWindow
    /// Holds every tab's view, stacked: MainWindow's content area, or the plain window's content view.
    let tabContainer: NSView
    let config: ConfigStore
    let profiles: ProfileStore
    let logsFolder: URL
    let extensions: ExtensionStore
    /// CPU and memory for the sidebar and the Dashboard; samples only while the window can be seen.
    let usageSampler: UsageSampler
    /// The Dashboard's tab pictures.
    let thumbnails: ThumbnailStore
    /// The ad and tracker filters of workspaces with `adblock` on.
    let adBlocker = AdBlocker(folder: Autoweb.root.appendingPathComponent("adblock"))
    /// Each tab's WebAuthn virtual authenticator, and named profiles' passkeys in `<root>/passkeys.json`.
    let passkeys = PasskeyManager(file: Autoweb.root.appendingPathComponent(PasskeyStore.fileName))
    /// Per-workspace FIFO command queue and App Nap activity refcount.
    let queue = WorkspaceQueue()
    /// The local DevTools endpoint; nil when it could not start.
    var cdpProxy: CDPProxy?
    /// The person's 1Password picks (the picker, ⌘\\, the ask bar). No agent command reaches it.
    let onePassword = OnePasswordRunner()
    var nextTabID = 1

    /// `<root>/workspaces.json`; nil keeps workspaces in memory only (the spike window of the CDP selftests).
    var workspacesFile: URL?
    /// Set when `workspaces.json` was unreadable at launch: nothing is saved this run, so the person's file stays.
    var savingPaused = false
    /// The pending debounced save.
    var saveTask: Task<Void, Never>?
    /// Periodic sessionStorage capture task launched by idle sweep.
    var periodicStorageCapture: Task<Void, Never>?
    /// Counts only time the app runs and the Mac is awake, for `close-unused-days`.
    var activeClock = ActiveClock()
    /// The idle sweep and the memory pressure source; they stop at quit.
    var sweepTimer: Timer?
    var memoryPressure: DispatchSourceMemoryPressure?
    /// Workspaces are being restored at launch: no save until they all are.
    var restoring = false
    /// The last save ran and terminate closes the tabs now; nothing is saved or deleted after this.
    var quitting = false
    /// The one quit save; set by the first of `autoweb quit`, ⌘Q or SIGTERM.
    private var quitTask: Task<Void, Never>?
    /// Unloaded tabs that are loading now, so two callers share one load.
    var loadingTabs: [Int: Task<Void, Error>] = [:]
    /// Tabs currently capturing sessionStorage/passkeys before unloading.
    var unloadingTabs: Set<Int> = []
    /// Named profiles whose delete is waiting for CEF to let go of them; nothing may open them meanwhile.
    var deleting: Set<String> = []
    /// Each workspace's secrets (fill --secret-cmd, --secret-file), hidden from every reply for as long as it is open:
    /// a page can show a secret back long after it was filled (a field's value, an eval, an error).
    var secrets: [String: Set<String>] = [:]
    /// The request and the current tab of each workspace's running command whose reply looks for a sign-in wall.
    /// `context` probes once, right before it writes the Page section.
    var pendingLoginProbes: [String: LoginProbeRequest] = [:]

    static let specs = Dictionary(uniqueKeysWithValues: CommandRegistry.commands.map { ($0.name, $0) })
    /// Without --timeout, the CLI waits 120 s for an answer, then 10 s more.
    static let defaultTimeout = 120
    /// How long a load may take when the request gives no --timeout.
    static let defaultLoadSeconds = 30
    static let closeTimeout: Duration = .seconds(5)
    static let profileReleaseDelay: Duration = .seconds(2)

    init(model: BrowserModel, window: NSWindow, tabContainer: NSView, config: ConfigStore, profiles: ProfileStore,
         extensions: ExtensionStore, usageSampler: UsageSampler, thumbnails: ThumbnailStore, logsFolder: URL) {
        self.model = model
        self.window = window
        self.tabContainer = tabContainer
        self.config = config
        self.profiles = profiles
        self.extensions = extensions
        self.usageSampler = usageSampler
        self.thumbnails = thumbnails
        self.logsFolder = logsFolder
        self.queue.onWorkingChange = { [weak model] workspace, working in
            model?.workspace(named: workspace)?.isWorking = working
        }
        CommandDescriptors.verifyCoverage()
        thumbnails.onBecameVisible = { [weak self] ids in self?.refreshStaleThumbnails(ids) }
        config.onChange = { [weak model] in model?.settingsRevision &+= 1 }
        passkeys.onChange = { [weak model] in model?.settingsRevision &+= 1 }
    }

    // MARK: Request pipeline

    /// Commands for one workspace run one at a time, in arrival order; different workspaces run concurrently.
    func handle(_ request: Request) async -> Response {
        queue.beginActivity()
        defer { queue.endActivity() }
        return await perform(request, inQueue: false)
    }

    /// One command through the whole pipeline. `inQueue` says the caller already holds the workspace's queue (a batch
    /// step), so the command runs at once: waiting for the queue would wait for itself.
    private func perform(_ request: Request, inQueue: Bool) async -> Response {
        let started = Date()
        noteSecrets(request)
        var response: Response
        let descriptor = CommandDescriptors.descriptor(for: request.command)
        if let spec = Self.specs[request.command], let descriptor {
            if !Self.argumentCountFits(request, spec) {
                response = .failure("usage: autoweb \(spec.usage)")
            } else if inQueue || descriptor.execution == .immediate {
                response = await execute(request, descriptor)
            } else {
                response = await queue.enqueue(
                    workspace: request.workspace,
                    command: request.command,
                    timeout: request.timeout ?? Self.defaultTimeout
                ) {
                    await self.execute(request, descriptor)
                }
            }
        } else {
            response = .failure(CommandRegistry.unknownCommand(request.command).description)
        }
        if let known = secrets[request.workspace], !known.isEmpty {
            let redactor = SecretRedactor(known)
            response.sections = redactor.hide(in: response.sections)
            response.error = response.error.map { redactor.hide(in: $0) }
        }
        // A command that let the page run may have made or used a passkey; it goes to passkeys.json now, not only at quit.
        if descriptor?.syncPasskeysAfter == true, let workspace = model.workspace(named: request.workspace),
           workspace.profileName != nil {
            await syncPasskeys([workspace])
        }
        if descriptor?.recordDashboardUse == true { noteCommand(request) }
        log(request, response, started: started)
        recordActivity(request, response, started: started)
        return response
    }

    /// The socket takes any JSON, not only what the CLI checked, and every command reads its arguments by index.
    static func argumentCountFits(_ request: Request, _ spec: CommandSpec) -> Bool {
        request.args.count >= spec.minArgs && spec.maxArgs.map { request.args.count <= $0 } ?? true
    }

    /// Every secret the request carries is hidden from this workspace's replies from now on.
    private func noteSecrets(_ request: Request) {
        var found: [String] = []
        if request.command == "fill" || request.command == "storage set", request.options["secret"] != nil,
           request.args.count >= 2 {
            found.append(request.args[1])
        }
        if let password = request.options["basic-auth-password"], !password.isEmpty {
            found.append(password)
            if let user = request.options["basic-auth-user"] {
                found.append(Data("\(user):\(password)".utf8).base64EncodedString())
            }
        }
        if let password = request.options["proxy-password"], !password.isEmpty {
            found.append(password)
        }
        guard !found.isEmpty else { return }
        secrets[request.workspace, default: []].formUnion(found)
    }

    /// The Dashboard shows each tab's last agent command, and a picture of the tab after it.
    private func noteCommand(_ request: Request) {
        guard let tab = model.workspace(named: request.workspace)?.currentTab,
              !tab.isClosed else { return }
        tab.lastCommand = request.command
        tab.lastCommandAt = Date()
        noteUse(tab)
        thumbnails.scheduleCapture(for: tab)
        scheduleSave()
    }

    /// Everything a quit saves, while every tab is still open: `autoweb quit`, ⌘Q and SIGTERM all come here before
    /// terminate closes the browsers. Runs once; a second caller waits for the first.
    func gracefulQuit() async {
        if let quitTask { return await quitTask.value }
        let task = Task { @MainActor in
            self.queue.cancelAllQueued(because: "Autoweb is quitting")
            await self.captureSessionStorage()
            await self.syncPasskeys()
            self.prepareForQuit()
            await self.thumbnails.flush()
        }
        quitTask = task
        await task.value
    }

    private func log(_ request: Request, _ response: Response, started: Date) {
        let line = CommandLog.line(request, ok: response.ok, error: response.error, at: started,
                                   seconds: Date().timeIntervalSince(started))
        try? POSIXIO.appendPrivateLine(line, to: "commands.log", in: logsFolder)
    }

    /// Adds the command to its workspace's activity log. It never opens a workspace: a command for one that is not
    /// open, or one that closed it, leaves no entry.
    private func recordActivity(_ request: Request, _ response: Response, started: Date) {
        guard WorkspaceActivityLog.records(request.command), let workspace = model.workspace(named: request.workspace) else { return }
        workspace.activity.record(request, ok: response.ok, error: response.error, at: started,
                                  seconds: Date().timeIntervalSince(started), secrets: secrets[request.workspace] ?? [])
    }

    /// `autoweb log`: the workspace's recent commands, oldest first.
    private func activityLog(_ request: Request) throws -> Response {
        let workspace = try existingWorkspace(request)
        let limit = try Self.maxResults(request, default: 50)
        let text = WorkspaceActivityEntry.formatLines(workspace.activity.entries, maxResults: limit)
        if request.options["clear"] != nil { workspace.activity.clear() }
        return Response(ok: true, sections: [Section("Activity", text, format: .lines)])
    }

    // MARK: Command dispatch

    private func execute(_ request: Request, _ descriptor: CommandDescriptor) async -> Response {
        let key = request.workspace
        return await queue.trackCommand(workspace: key) {
            // Only a queued command may arm the probe: the workspace runs it alone, so no other command's reply takes it.
            let armsProbe = descriptor.loginProbe != .none && descriptor.execution != .immediate
            if armsProbe {
                let before = model.workspace(named: key)?.currentTab.map { (tab: $0, url: $0.url) }
                pendingLoginProbes[key] = LoginProbeRequest(request: request, probe: descriptor.loginProbe, before: before)
            }
            defer { if armsProbe { pendingLoginProbes[key] = nil } }
            do {
                return try await run(request, descriptor)
            } catch is DialogOpened {
                // The command's page call was cut short by a dialog; the reply shows the page and the dialog.
                guard let workspace = model.workspace(named: key), let tab = workspace.currentTab else {
                    return .failure(DialogOpened().description)
                }
                return await dialogResponse(tab, in: workspace)
            } catch {
                return .failure("\(error)")
            }
        }
    }

    private func run(_ request: Request, _ descriptor: CommandDescriptor) async throws -> Response {
        let args = request.args
        if case .queued(let requirement) = descriptor.execution {
            if requirement == .loaded { try await prepareCurrentTab(request) }
            if descriptor.dismissDialogs { dismissForgottenDialogs(request) }
            for session in (model.workspace(named: request.workspace)?.tabs ?? []).compactMap(\.session)
            where session.cdp.hasPendingExtraHeaders {
                await clearExtraHeaders(session)
            }
        }
        switch request.command {
        case "version":
            let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? Autoweb.version
            return Response(ok: true, sections: [.bare("Autoweb \(appVersion)")])
        case "open", "goto": return try await open(request)
        case "back", "forward", "reload": return try await step(request)
        case "history": return try await history(request)
        case "snapshot": return try await snapshot(request)
        case "find": return try await find(request)
        case "markdown": return try await markdown(request)
        case "forms", "tables", "links": return try await extract(request)
        case "eval": return try await evaluate(request)
        case "click", "check", "uncheck", "hover", "drag", "fill", "select", "type", "press", "scroll", "highlight",
             "mouse move", "mouse down", "mouse up", "mouse click", "mouse wheel", "key down", "key up", "key press":
            return try await input(request)
        case "wait": return try await wait(request)
        case "dialog accept", "dialog dismiss", "dialog status": return try await dialog(request)
        case "upload": return try await upload(request)
        case "download": return try await download(request)
        case "console list", "console clear": return try await console(request)
        case "net list", "net show", "net export", "net clear", "net mock", "net mocks", "net unmock":
            return try await network(request)
        case "cookie list", "cookie get", "cookie set", "cookie delete", "cookie clear":
            return try await cookie(request)
        case "storage list", "storage get", "storage set", "storage delete", "storage clear":
            return try await storage(request)
        case "state save", "state load": return try await state(request)
        case "screenshot": return try await screenshot(request)
        case "pdf": return try await pdf(request)
        case "viewport get", "viewport resize", "viewport emulate":
            return try await viewport(request)
        case "permissions grant", "permissions reset":
            return try await permissions(request)
        case "ask": return try await ask(request)
        case "tab new": return try await newTab(request)
        case "tab clone": return try await cloneTab(request)
        case "tab list":
            let workspace = try existingWorkspace(request)
            return Response(ok: true, sections: [Section("Tabs", tabLines(workspace), format: .lines)])
        case "tab select": return try await selectTab(request)
        case "tab close": return try await closeTab(request)
        case "ws list":
            return Response(ok: true, sections: [Section("Workspaces", workspaceLines(), format: .lines)])
        case "ws status":
            return try workspaceStatus(name: args.first)
        case "close": return Response(ok: true, sections: [.bare(await closeWorkspace(named: request.workspace))])
        case "ws close": return Response(ok: true, sections: [.bare(await closeWorkspace(named: args[0]))])
        case "ws close-all":
            let names = model.workspaces.map(\.name)
            for name in names { queue.cancelQueued(workspace: name, because: "workspace \(name) was closed") }
            await closeWorkspaces(model.workspaces)
            return Response(ok: true, sections: [.bare(names.isEmpty ? "no workspaces were open" : "closed \(names.count) workspace(s): \(names.joined(separator: ", "))")])
        case "show": return await show(request)
        case "dashboard": return try await dashboard(request)
        case "log": return try activityLog(request)
        case "config get", "config set", "config unset", "config list": return try await configCommand(request)
        case "clipboard get", "clipboard set": return try clipboard(request)
        case "adblock status", "adblock update": return try await adblock(request)
        case "geo set", "geo clear", "geo get": return try await geo(request)
        case "media set", "media clear", "media get": return try await media(request)
        case "video start", "video pause", "video resume", "video stop", "video status": return try await video(request)
        case "passkey list", "passkey delete": return try await passkey(request)
        case "install cli", "install skill", "update check", "update install",
             "serve start", "serve install", "serve uninstall", "serve status":
            return .failure("the autoweb CLI runs \(request.command) itself; update the CLI if this app received it")
        case "quit":
            await gracefulQuit()
            // Short delay lets the socket thread write the answer before CEF starts tearing down.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { NSApp.terminate(nil) }
            return Response(ok: true, sections: [.bare("Autoweb is quitting")])
        case "profile list":
            return Response(ok: true, sections: [Section("Profiles", profileLines(), format: .lines)])
        case "profile delete": return try await deleteProfile(args[0])
        case "profile proxy set":
            return try setProxy(args[0], url: args[1], password: request.options["proxy-password"])
        case "profile proxy unset": return try unsetProxy(args[0])
        case "cdp url": return try await cdpURL(request)
        case "cdp targets": return try await cdpTargets(request)
        case "cdp call": return try await cdpCall(request)
        case "ext list": return extensionList()
        case "ext load": return try await loadExtension(request)
        case "ext remove": return try removeExtension(args[0])
        case "batch": return try await batch(request)
        default:
            return .failure("command '\(request.command)' is not implemented yet")
        }
    }

    // MARK: Workspaces

    func existingOrNewWorkspace(_ request: Request) throws -> Workspace {
        if let profile = request.profile { try ProfileStore.checkName(profile) }
        if let workspace = try existing(request) { return workspace }
        if let profile = request.profile, deleting.contains(profile) {
            throw Failure("profile \(profile) is being deleted; open it again once autoweb profile delete returns")
        }
        return try createWorkspace(name: request.workspace, profileName: request.profile)
    }

    func createWorkspace(name: String, profileName: String?) throws -> Workspace {
        try WorkspaceName.validate(name)
        let profile = try profileName.map(profiles.named) ?? profiles.ephemeral(forWorkspace: name)
        let workspace = Workspace(name: name, profileName: profileName, profile: profile)
        // A command that opens its workspace is already running on it.
        workspace.isWorking = queue.isActive(workspace: name)
        model.add(workspace)
        scheduleSave()
        return workspace
    }

    func existingWorkspace(_ request: Request) throws -> Workspace {
        guard let workspace = try existing(request) else {
            throw Failure("workspace \(request.workspace) is not open; start it with: autoweb -w \(request.workspace) open [url]")
        }
        return workspace
    }

    private func existing(_ request: Request) throws -> Workspace? {
        guard let workspace = model.workspace(named: request.workspace) else { return nil }
        if let profile = request.profile, profile != workspace.profileName {
            throw Failure("workspace \(workspace.name) uses profile \(workspace.profileLabel), not \(profile); "
                + "close it first (autoweb ws close \(workspace.name)) to open it on \(profile)")
        }
        return workspace
    }

    func closeWorkspace(named name: String) async -> String {
        queue.cancelQueued(workspace: name, because: "workspace \(name) was closed")
        guard let workspace = model.workspace(named: name) else { return "workspace \(name) was not open" }
        await closeWorkspaces([workspace])
        return "closed workspace \(name)"
    }

    /// Removes the workspaces first, so nothing new lands in them, then closes every tab and waits for CEF.
    private func closeWorkspaces(_ workspaces: [Workspace]) async {
        for workspace in workspaces {
            model.remove(workspace)
            secrets[workspace.name] = nil
        }
        scheduleSave()
        let tabs = workspaces.flatMap(\.tabs)
        await withTaskGroup(of: Void.self) { group in
            for tab in tabs {
                group.addTask { await self.closeTab(tab) }
            }
        }
        if let displayed = model.displayedTabID, tabs.contains(where: { $0.id == displayed }) {
            display(model.workspaces.last?.currentTab)
        }
    }

    private func workspaceLines() -> String {
        guard !model.workspaces.isEmpty else { return "no workspaces are open" }
        return model.workspaces.map { workspace in
            let current = workspace.currentTab.map { " " + $0.url + ($0.isUnloaded ? " (unloaded)" : "") } ?? ""
            return "- \(workspace.name): profile \(workspace.profileLabel), \(workspace.tabs.count) tab(s)\(current)"
        }.joined(separator: "\n")
    }

    private func workspaceStatus(name: String?) throws -> Response {
        let targets: [Workspace]
        if let name {
            try WorkspaceName.validate(name)
            guard let workspace = model.workspace(named: name) else {
                throw Failure("no workspace named \(name)")
            }
            targets = [workspace]
        } else {
            targets = model.workspaces
        }
        let entries = targets.map(statusEntry(for:))
        return Response(ok: true, sections: WorkspaceStatus.sections(for: entries, single: name != nil))
    }

    private func statusEntry(for workspace: Workspace) -> WorkspaceStatusEntry {
        var unloadedTabs = 0
        var frozenTabs = 0
        var unreadConsoleErrors = 0
        var failedRequests = 0
        var lastCommandTab: Tab?

        for tab in workspace.tabs {
            if tab.isUnloaded { unloadedTabs += 1 }
            // Read only already-loaded sessions; never wake an unloaded tab or thaw a frozen one.
            if let session = tab.session {
                if session.isFrozen { frozenTabs += 1 }
                unreadConsoleErrors += session.unreadConsoleErrors
                for req in session.networkRequests where req.errorText != nil || (req.status ?? 0) >= 400 {
                    failedRequests += 1
                }
            }
            if tab.lastCommand != nil {
                let best = lastCommandTab?.lastCommandAt ?? .distantPast
                let candidate = tab.lastCommandAt ?? .distantPast
                if lastCommandTab == nil || candidate >= best {
                    lastCommandTab = tab
                }
            }
        }

        let current = workspace.currentTab
        let rawAsk = current?.askMessage ?? workspace.tabs.compactMap(\.askMessage).first
        let workspaceSecrets = secrets[workspace.name] ?? []

        let entry = WorkspaceStatusEntry(
            name: workspace.name,
            profile: workspace.profileLabel,
            tabCount: workspace.tabs.count,
            unloadedTabs: unloadedTabs,
            frozenTabs: frozenTabs,
            currentURL: current.flatMap { $0.url.isEmpty ? nil : $0.url },
            currentTitle: current.flatMap { $0.title.isEmpty ? nil : $0.title },
            isWorking: workspace.isWorking,
            askQuestion: rawAsk,
            unreadConsoleErrors: unreadConsoleErrors,
            failedRequests: failedRequests,
            lastCommand: lastCommandTab?.lastCommand,
            lastCommandAt: lastCommandTab?.lastCommandAt.map(WorkspaceStatus.formatTimestamp)
        )
        return WorkspaceStatus.redact(entry, secrets: workspaceSecrets)
    }

    // MARK: Replies

    func tabReply(_ sections: [Section], tab: Tab, in workspace: Workspace, note: String? = nil) async -> Response {
        Response(ok: true, sections: sections + (await context(tab, in: workspace, note: note)))
    }

    func tabReply(_ result: String, tab: Tab, in workspace: Workspace, note: String? = nil) async -> Response {
        await tabReply([.result(result)], tab: tab, in: workspace, note: note)
    }

    /// The Page, Tabs and Events around a reply. The tab counts as seen at its URL now, so a later move shows.
    func context(_ tab: Tab, in workspace: Workspace, note: String? = nil) async -> [Section] {
        await refreshLoginVerdict(tab, in: workspace)
        var sections = [pageSection(tab, note: note), tabsSection(workspace)]
        if !tab.events.isEmpty {
            sections.append(Section("Events", tab.events.map { "- " + $0 }.joined(separator: "\n"), format: .lines, context: true))
            tab.events = []
        }
        tab.lastCommandURL = tab.url
        return sections
    }

    private func pageSection(_ tab: Tab, note: String? = nil) -> Section {
        var lines = ["- URL: \(tab.url)", "- Title: \(tab.title)", "- Tab: \(tab.id)"]
        let ads = tab.session?.blockedAdCount ?? 0
        if ads > 0 { lines.append("- Ads blocked: \(ads)") }
        if let n = tab.session?.unreadConsoleErrors, n > 0 {
            lines.append("- Console: \(n) unread error\(n == 1 ? "" : "s")")
        }
        if let note { lines.append("- Note: \(note)") }
        lines += Self.loginLines(tab.loginVerdict)
        return Section("Page", lines.joined(separator: "\n"), format: .fields, context: true)
    }

    private func tabsSection(_ workspace: Workspace) -> Section {
        Section("Tabs", tabLines(workspace), format: .lines, context: true)
    }

    /// One line per tab; `*` marks the agent's current tab.
    private func tabLines(_ workspace: Workspace) -> String {
        workspace.tabs.map { tab in
            let marker = tab.id == workspace.currentTabID ? "*" : " "
            let state = tab.isUnloaded ? " (unloaded)" : ""
            return "\(marker) \(tab.id): \(tab.title.isEmpty ? "(untitled)" : tab.title) <\(tab.url)>\(state)"
        }.joined(separator: "\n")
    }
}

// MARK: Batch

extension Browser {
    /// Runs the steps in order while the batch holds the workspace's queue, and stops at the first that fails. The reply
    /// is a summary of the steps, then the last step's answer and context, with every step's events.
    func batch(_ request: Request) async throws -> Response {
        let steps = try Batch.decode(request.options["steps"])
        if let index = steps.firstIndex(where: { $0.command == "batch" || $0.workspace != request.workspace }) {
            throw Failure("batch step \(index + 1): every step is one command in the batch's workspace")
        }
        var summary: [String] = []
        var events: [String] = []
        for (index, step) in steps.enumerated() {
            var response = await perform(step, inQueue: true)
            if let found = response.sections.firstIndex(where: { $0.context && $0.key == "events" }) {
                events.append(response.sections.remove(at: found).text)
            }
            let line = "\(index + 1). \(Batch.label(step))"
            guard response.ok else {
                summary.append("\(line) -> failed")
                var sections = response.sections
                if !sections.contains(where: \.context), let workspace = model.workspace(named: request.workspace),
                   let tab = workspace.currentTab {
                    sections += await context(tab, in: workspace)
                }
                return Response(ok: false, sections: Self.batchSections(summary, sections, events: events),
                                error: "batch failed at step \(index + 1)/\(steps.count) (\(step.command)): \(response.error ?? "failed")")
            }
            summary.append("\(line) -> ok")
            if index == steps.count - 1 {
                return Response(ok: true, sections: Self.batchSections(summary, response.sections, events: events),
                                artifactPath: response.artifactPath)
            }
        }
        throw Failure("batch has no steps")
    }

    private static func batchSections(_ summary: [String], _ last: [Section], events: [String]) -> [Section] {
        var sections = [Section("Batch", summary.joined(separator: "\n"), format: .lines)] + last
        if !events.isEmpty { sections.append(Section("Events", events.joined(separator: "\n"), format: .lines, context: true)) }
        return sections
    }
}
