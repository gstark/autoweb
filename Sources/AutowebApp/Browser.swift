import AppKit
import AutowebCore
import CEFBridge
import Darwin

/// Runs the CLI's requests against the model. Every method runs on the main actor, where CEF calls back too.
@MainActor
final class Browser {
    let model: BrowserModel
    let window: NSWindow
    /// Holds every tab's view, stacked: MainWindow's content area, or the plain window's content view.
    let tabContainer: NSView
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

    /// Each workspace's last queued command; the next one starts when it ends.
    private var queues: [String: Task<Response, Never>] = [:]
    /// Each workspace's running command and when it started, for a queued one that gives up.
    private var running: [String: (command: String, since: Date)] = [:]
    /// Each workspace's queued commands, in order, until their turn.
    private var waiting: [String: [Turn]] = [:]
    /// Agent commands running per workspace name, for popups.
    private var activeCommands: [String: Int] = [:]
    /// Named profiles whose delete is waiting for CEF to let go of them; nothing may open them meanwhile.
    private var deleting: Set<String> = []
    private var activityCount = 0
    private var activity: NSObjectProtocol?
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

    init(model: BrowserModel, window: NSWindow, tabContainer: NSView, profiles: ProfileStore, extensions: ExtensionStore,
         usageSampler: UsageSampler, thumbnails: ThumbnailStore, logsFolder: URL) {
        self.model = model
        self.usageSampler = usageSampler
        self.thumbnails = thumbnails
        self.extensions = extensions
        self.window = window
        self.tabContainer = tabContainer
        self.profiles = profiles
        self.logsFolder = logsFolder
        CommandDescriptors.verifyCoverage()
        thumbnails.onBecameVisible = { [weak self] ids in self?.refreshStaleThumbnails(ids) }
    }

    // MARK: Queue

    /// Commands for one workspace run one at a time, in arrival order; different workspaces run concurrently.
    func handle(_ request: Request) async -> Response {
        let started = Date()
        beginActivity()
        defer { endActivity() }
        noteSecrets(request)
        var response: Response
        let descriptor = CommandDescriptors.descriptor(for: request.command)
        if let spec = Self.specs[request.command], let descriptor {
            if !Self.argumentCountFits(request, spec) {
                response = .failure("usage: autoweb \(spec.usage)")
            } else if case .immediate = descriptor.execution {
                response = await execute(request, descriptor)
            } else {
                response = await enqueue(request, descriptor)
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
        return response
    }

    /// The socket takes any JSON, not only what the CLI checked, and every command reads its arguments by index. The
    /// CLI's own rewrites (pdf, state save, video start drop the file; fill --secret-cmd adds the text) stay in range.
    static func argumentCountFits(_ request: Request, _ spec: CommandSpec) -> Bool {
        request.args.count >= spec.minArgs && spec.maxArgs.map { request.args.count <= $0 } ?? true
    }

    /// Every secret the request carries is hidden from this workspace's replies from now on: a page or a request
    /// log (`net show --req-headers`) can show it back, raw or as the Authorization header it became.
    private func noteSecrets(_ request: Request) {
        var found: [String] = []
        if request.command == "fill", request.options["secret"] != nil, request.args.count >= 2 {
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

    private func enqueue(_ request: Request, _ descriptor: CommandDescriptor) async -> Response {
        let key = request.workspace
        let turn = Turn(command: request.command)
        let previous = queues[key]
        waiting[key, default: []].append(turn)
        let work = Task { @MainActor () -> Response in
            _ = await previous?.value
            self.waiting[key]?.removeAll { $0 === turn }
            if let reason = turn.gaveUp { return .failure(reason) }
            turn.started = true
            self.running[key] = (request.command, Date())
            self.model.workspace(named: key)?.isWorking = true
            defer {
                self.running[key] = nil
                self.model.workspace(named: key)?.isWorking = false
            }
            return await self.execute(request, descriptor)
        }
        queues[key] = work
        Task { @MainActor in
            _ = await work.value
            if self.queues[key] == work { self.queues[key] = nil }
        }
        // Nothing ahead: it runs at once and bounds its own waits by the timeout.
        guard running[key] != nil || (waiting[key]?.count ?? 0) > 1 else { return await work.value }
        // Queued behind a long command, it would outlast the CLI, which then knows only that no answer came. It
        // gives up instead, without running, and says what holds the workspace.
        let timeout = request.timeout ?? Self.defaultTimeout
        let deadline = Task { _ = try? await Task.sleep(for: .seconds(timeout)) }
        turn.deadline = deadline
        Task { _ = await work.value; deadline.cancel() }
        _ = await deadline.value
        // All on the main actor: nothing starts between these checks and giving up.
        if let reason = turn.gaveUp { return .failure(reason) }
        if turn.started || running[key] == nil { return await work.value }
        let what = running[key].map { "its \($0.command) has run \(Int(Date().timeIntervalSince($0.since))) s" } ?? "it is busy"
        let reason = "workspace \(key) is busy (\(what)), so \(request.command) did not run within \(timeout) s: "
            + "a workspace runs one command at a time, in order; run it again after that one ends"
        turn.gaveUp = reason
        // The ones queued behind it would run on a page it never prepared.
        for later in (waiting[key] ?? []).drop(while: { $0 !== turn }).dropFirst() where later.gaveUp == nil {
            later.gaveUp = "workspace \(key) is busy, and \(request.command) queued before \(later.command) did not run, so neither did it"
            later.deadline?.cancel()
        }
        return .failure(reason)
    }

    /// Everything a quit saves, while every tab is still open: `autoweb quit`, ⌘Q and SIGTERM all come here before
    /// terminate closes the browsers. Runs once; a second caller waits for the first.
    func gracefulQuit() async {
        if let quitTask { return await quitTask.value }
        let task = Task { @MainActor in
            for name in self.waiting.keys {
                self.cancelQueued(name, because: "Autoweb is quitting")
            }
            await self.captureSessionStorage()
            await self.syncPasskeys()
            self.prepareForQuit()
            await self.thumbnails.flush()
        }
        quitTask = task
        await task.value
    }

    /// Fails every command still queued for `workspace`; the running one ends when its tabs close.
    private func cancelQueued(_ workspace: String, because reason: String) {
        for turn in waiting[workspace] ?? [] where !turn.started && turn.gaveUp == nil {
            turn.gaveUp = "\(reason), so \(turn.command) did not run"
            turn.deadline?.cancel()
        }
    }

    /// A queued command's place: it runs when the one before ends, unless it gave up first (and why).
    private final class Turn {
        let command: String
        var started = false
        var gaveUp: String?
        var deadline: Task<Void, Never>?
        init(command: String) { self.command = command }
    }

    /// App Nap would slow the main thread and its timers while autoweb works in the background. Held only while a
    /// command waits or runs, so idle pages may still nap.
    private func beginActivity() {
        activityCount += 1
        if activityCount == 1 {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "autoweb command")
        }
    }

    private func endActivity() {
        activityCount -= 1
        if activityCount == 0, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    private func log(_ request: Request, _ response: Response, started: Date) {
        let line = CommandLog.line(request, ok: response.ok, error: response.error, at: started,
                                   seconds: Date().timeIntervalSince(started)) + "\n"
        do {
            try PrivateFile.createDirectory(logsFolder)
        } catch {
            return
        }
        let fd = Darwin.open(logsFolder.appending(path: "commands.log").path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        // open's mode passes through the umask.
        fchmod(fd, 0o600)
        SocketClient.writeAll(fd, Data(line.utf8))
    }

    // MARK: Commands

    private func execute(_ request: Request, _ descriptor: CommandDescriptor) async -> Response {
        let key = request.workspace
        activeCommands[key, default: 0] += 1
        defer {
            activeCommands[key, default: 1] -= 1
            if activeCommands[key] == 0 { activeCommands[key] = nil }
        }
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
        case "open", "goto":
            return try await open(request)
        case "back", "forward", "reload":
            return try await step(request)
        case "history":
            return try await history(request)
        case "snapshot":
            return try await snapshot(request)
        case "find":
            return try await find(request)
        case "markdown":
            return try await markdown(request)
        case "eval":
            return try await evaluate(request)
        case "click", "check", "uncheck", "hover", "drag", "fill", "select", "type", "press", "scroll", "highlight",
             "mouse move", "mouse down", "mouse up", "mouse click", "mouse wheel", "key down", "key up", "key press":
            return try await input(request)
        case "wait":
            return try await wait(request)
        case "dialog accept", "dialog dismiss", "dialog status":
            return try await dialog(request)
        case "upload":
            return try await upload(request)
        case "download":
            return try await download(request)
        case "console list", "console clear":
            return try await console(request)
        case "net list", "net show", "net clear", "net mock", "net mocks", "net unmock":
            return try await network(request)
        case "cookie list", "cookie get", "cookie set", "cookie delete", "cookie clear":
            return try await cookie(request)
        case "state save", "state load":
            return try await state(request)
        case "screenshot":
            return try await screenshot(request)
        case "pdf":
            return try await pdf(request)
        case "viewport get", "viewport resize", "viewport emulate":
            return try await viewport(request)
        case "ask":
            return try await ask(request)
        case "tab new":
            return try await newTab(request)
        case "tab list":
            let workspace = try existingWorkspace(request)
            return Response(ok: true, sections: [Section("Tabs", tabLines(workspace), format: .lines)])
        case "tab select":
            return try await selectTab(request)
        case "tab close":
            return try await closeTab(request)
        case "ws list":
            return Response(ok: true, sections: [Section("Workspaces", workspaceLines(), format: .lines)])
        case "close":
            return Response(ok: true, sections: [.bare(await closeWorkspace(named: request.workspace))])
        case "ws close":
            return Response(ok: true, sections: [.bare(await closeWorkspace(named: args[0]))])
        case "ws close-all":
            let names = model.workspaces.map(\.name)
            for name in names {
                cancelQueued(name, because: "workspace \(name) was closed")
            }
            await closeWorkspaces(model.workspaces)
            return Response(ok: true, sections: [.bare(names.isEmpty ? "no workspaces were open" : "closed \(names.count) workspace(s): \(names.joined(separator: ", "))")])
        case "show":
            return await show(request)
        case "dashboard":
            return try await dashboard(request)
        case "config get", "config set", "config unset", "config list":
            return try await config(request)
        case "clipboard get", "clipboard set":
            return try clipboard(request)
        case "adblock status", "adblock update":
            return try await adblock(request)
        case "geo set", "geo clear", "geo get":
            return try await geo(request)
        case "media set", "media clear", "media get":
            return try await media(request)
        case "video start", "video stop", "video status":
            return try await video(request)
        case "passkey list", "passkey delete":
            return try await passkey(request)
        case "install cli", "install skill", "update check", "update install",
             "serve start", "serve install", "serve uninstall", "serve status":
            return .failure("the autoweb CLI runs \(request.command) itself; update the CLI if this app received it")
        case "quit":
            await gracefulQuit()
            // The reply goes out first: terminate closes every browser and the process exits soon after. The short
            // delay lets the socket thread write the answer before CEF starts tearing down. Terminate finds the save
            // already done.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                NSApp.terminate(nil)
            }
            return Response(ok: true, sections: [.bare("Autoweb is quitting")])
        case "profile list":
            return Response(ok: true, sections: [Section("Profiles", profileLines(), format: .lines)])
        case "profile delete":
            return try await deleteProfile(args[0])
        case "profile proxy set":
            return try setProxy(args[0], url: args[1], password: request.options["proxy-password"])
        case "profile proxy unset":
            return try unsetProxy(args[0])
        case "cdp url":
            return try await cdpURL(request)
        case "cdp targets":
            return try await cdpTargets(request)
        case "cdp call":
            return try await cdpCall(request)
        case "ext list":
            return extensionList()
        case "ext load":
            return try await loadExtension(request)
        case "ext remove":
            return try removeExtension(args[0])
        default:
            return .failure("command '\(request.command)' is not implemented yet")
        }
    }

    // MARK: Workspaces

    private static func checkWorkspaceName(_ name: String) throws {
        guard name.wholeMatch(of: #/[A-Za-z0-9._-]{1,64}/#) != nil else {
            throw Failure("a workspace name is 1 to 64 letters, digits, dots, dashes or underscores; not '\(name)'")
        }
    }

    func existingOrNewWorkspace(_ request: Request) throws -> Workspace {
        if let profile = request.profile { try ProfileStore.checkName(profile) }
        if let workspace = try existing(request) { return workspace }
        if let profile = request.profile, deleting.contains(profile) {
            throw Failure("profile \(profile) is being deleted; open it again once autoweb profile delete returns")
        }
        return try createWorkspace(name: request.workspace, profileName: request.profile)
    }

    func createWorkspace(name: String, profileName: String?) throws -> Workspace {
        try Self.checkWorkspaceName(name)
        let profile = try profileName.map(profiles.named) ?? AWProfile.ephemeral()
        let workspace = Workspace(name: name, profileName: profileName, profile: profile)
        // A command that opens its workspace is already running on it.
        workspace.isWorking = running[name] != nil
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

    private func closeWorkspace(named name: String) async -> String {
        cancelQueued(name, because: "workspace \(name) was closed")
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

    // MARK: Tabs

    private func newTab(_ request: Request) async throws -> Response {
        let url = try request.args.first.map { try Address.url($0).absoluteString }
        let workspace = try existingOrNewWorkspace(request)
        let tab = makeTab(in: workspace, url: "about:blank")
        workspace.currentTabID = tab.id
        display(tab)
        if let url {
            guard await tab.waitForLoad(timeout: Self.closeTimeout) != .closed else {
                throw Failure("tab \(tab.id) closed before it opened")
            }
            try await tab.loadedSession().ensureBootstrapped()
            await tab.syncPendingStorageScript()
            tab.load(url)
            return await pageResponse(tab, in: workspace, request, waitForLoad: true)
        }
        return await pageResponse(tab, in: workspace, request, waitForLoad: false)
    }

    private func selectTab(_ request: Request) async throws -> Response {
        let workspace = try existingWorkspace(request)
        let tab = try findTab(request.args[0], in: workspace)
        workspace.currentTabID = tab.id
        display(tab)
        try await ensureLoaded(tab)
        scheduleSave()
        return Response(ok: true, sections: await context(tab, in: workspace))
    }

    private func closeTab(_ request: Request) async throws -> Response {
        let workspace = try existingWorkspace(request)
        let tab: Tab
        if let id = request.args.first {
            tab = try findTab(id, in: workspace)
        } else if let current = workspace.currentTab {
            tab = current
        } else {
            throw Failure("workspace \(workspace.name) has no current tab")
        }
        await closeTab(tab)
        guard model.workspace(named: workspace.name) === workspace, let current = workspace.currentTab else {
            return Response(ok: true, sections: [.bare("closed tab \(tab.id); workspace \(workspace.name) had no tabs left and closed")])
        }
        return Response(ok: true, sections: [.bare("closed tab \(tab.id)")] + (await context(current, in: workspace)))
    }

    private func findTab(_ text: String, in workspace: Workspace) throws -> Tab {
        guard let id = Int(text), let tab = workspace.tabs.first(where: { $0.id == id }) else {
            let ids = workspace.tabs.map { String($0.id) }.joined(separator: ", ")
            throw Failure("workspace \(workspace.name) has no tab \(text); its tabs are \(ids)")
        }
        return tab
    }

    func makeTab(in workspace: Workspace, url: String) -> Tab {
        let tab = add(newView(in: workspace, url: url), url: url, to: workspace, after: nil)
        tab.isMuted = !effectiveConfig(for: workspace).backgroundAudio
        tab.beginLoadWait()
        scheduleSave()
        return tab
    }

    /// A browser view for `workspace`, already in the window.
    func newView(in workspace: Workspace, url: String) -> AWBrowserView {
        // A closed workspace gets no new tabs; should one slip through, it must never fall back to CEF's global context.
        let view = AWBrowserView(frame: tabContainer.bounds, url: url, profile: workspace.profile ?? AWProfile.ephemeral())
        // CreateBrowser only posted the creation, so the view is in the window before CEF attaches to it.
        insertBelowDisplayed(view)
        return view
    }

    /// AWBrowserView hides an inactive view only once CEF attaches. Until then a new view on top would take the
    /// person's clicks meant for the tab they see, so it goes under that tab's view.
    private func insertBelowDisplayed(_ view: AWBrowserView) {
        if let shown = model.displayedTab?.view, shown.superview === tabContainer {
            tabContainer.addSubview(view, positioned: .below, relativeTo: shown)
        } else {
            tabContainer.addSubview(view)
        }
    }

    /// `view` nil adds an unloaded tab (a restored one); `id` keeps a restored tab's number.
    func add(_ view: AWBrowserView?, url: String, to workspace: Workspace, after opener: Tab?, id: Int? = nil,
             title: String = "") -> Tab {
        let tab = Tab(id: id ?? nextTabID, workspace: workspace, host: self, view: view, initialURL: url, title: title)
        nextTabID = max(nextTabID, tab.id + 1)
        tab.lastActiveMark = activeClock.elapsed()
        if let opener, let index = workspace.tabs.firstIndex(where: { $0 === opener }) {
            workspace.tabs.insert(tab, at: index + 1)
        } else {
            workspace.tabs.append(tab)
        }
        return tab
    }

    /// A tab's DevTools session started (a new tab, a loaded one, a reattach): the workspace's passkey authenticator,
    /// fake devices and ad blocking go in before its first page loads. An ephemeral workspace gets an authenticator
    /// too, so a site's passkey request never reaches macOS's own passkey sheet; only named profiles keep theirs.
    private func tabStarted(_ tab: Tab, in workspace: Workspace) async {
        guard let session = tab.session else { return }
        try? await passkeys.attach(tab: tab, profileName: workspace.profileName ?? StoredPasskey.ephemeralProfile)
        await applyFakeDevices(workspace, to: session)
        if effectiveConfig(for: workspace).adblock {
            try? await session.cdp.fetch.setAdFilter(await adBlocker.filter())
        }
    }

    /// Closes the browser and waits for CEF, then drops the tab even if CEF never answered.
    func closeTab(_ tab: Tab) async {
        await tab.close(timeout: Self.closeTimeout)
        tab.finishClose()
    }

    /// Takes a closed tab out of its workspace: a close that autoweb asked for, or one the page made itself
    /// (window.close()). A workspace left with no tabs closes too.
    private func forget(_ tab: Tab) {
        // At quit the tabs close one by one; their saved pictures stay for the next launch.
        thumbnails.forget(tabID: tab.id, deleteFile: !quitting)
        passkeys.detach(tabID: tab.id)
        guard let workspace = tab.workspace, let index = workspace.tabs.firstIndex(where: { $0 === tab }) else { return }
        workspace.tabs.remove(at: index)
        if workspace.currentTabID == tab.id {
            workspace.currentTabID = workspace.tabs.isEmpty ? nil : workspace.tabs[min(index, workspace.tabs.count - 1)].id
        }
        if workspace.tabs.isEmpty, model.workspace(named: workspace.name) === workspace {
            model.remove(workspace)
        }
        if model.displayedTabID == tab.id {
            display(workspace.currentTab ?? model.workspaces.last?.currentTab)
        }
        scheduleSave()
    }

    /// Shows one tab's view and hides the rest. AWBrowserView never changes the key window or the active app.
    /// An unloaded tab loads first; a frozen one wakes.
    func display(_ tab: Tab?) {
        if let tab {
            if tab.isUnloaded { Task { try? await ensureLoaded(tab) } }
            thaw(tab)
            noteUse(tab)
        }
        for other in model.allTabs where other !== tab {
            other.view?.isActive = false
        }
        tab?.view?.isActive = true
        model.display(tab?.id)
    }

    /// A popup with a user gesture (a click) opens as a tab next to its opener. It becomes the agent's current tab
    /// only while an agent command runs for the workspace or just sent input; a person's click shows it without
    /// moving the agent. A popup without a gesture (an ad, a pop-under, a script on load) never opens.
    private func popup(from opener: Tab, url: String, userGesture: Bool) -> AWBrowserView? {
        guard userGesture, let workspace = opener.workspace, model.workspace(named: workspace.name) === workspace else { return nil }
        let view = AWBrowserView(forPopupWithFrame: tabContainer.bounds)
        insertBelowDisplayed(view)
        let tab = add(view, url: url, to: workspace, after: opener)
        tab.isMuted = opener.isMuted
        scheduleSave()
        let byAgent = (activeCommands[workspace.name] ?? 0) > 0
            || Date().timeIntervalSince(workspace.lastAgentInputAt) < Workspace.agentInputGrace
        if byAgent {
            workspace.currentTabID = tab.id
        }
        if model.displayedTabID == opener.id || model.displayedTabID == nil {
            display(tab)
        }
        return view
    }

    func pageResponse(_ tab: Tab, in workspace: Workspace, _ request: Request, waitForLoad: Bool,
                      answer: [Section] = []) async -> Response {
        if waitForLoad {
            return await loadResponse(await tab.waitForLoad(timeout: .seconds(loadSeconds(request))), tab, in: workspace, request, answer: answer)
        }
        if await tab.waitForAttach(timeout: Self.closeTimeout) == false {
            return .failure("tab \(tab.id) closed before it opened")
        }
        return Response(ok: true, sections: answer + (await context(tab, in: workspace)))
    }

    /// How a load the command waited for ended, as the reply says it.
    func loadResponse(_ outcome: LoadOutcome?, _ tab: Tab, in workspace: Workspace, _ request: Request,
                      answer: [Section] = []) async -> Response {
        switch outcome {
        case .finished?:
            return Response(ok: true, sections: answer + (await context(tab, in: workspace)))
        case .failed(let code, let text)?:
            return .failure("could not load \(tab.url): \(text) (\(code))", sections: await context(tab, in: workspace))
        case .closed?:
            return .failure("tab \(tab.id) closed while it loaded")
        case .dialog?:
            return await dialogResponse(tab, in: workspace, answer: answer)
        case nil:
            let note = "the page was still loading after \(loadSeconds(request)) s"
            return Response(ok: true, sections: answer + (await context(tab, in: workspace, note: note)))
        }
    }

    /// How long a load may take: just under the CLI's --timeout, so the reply comes before the CLI gives up.
    func loadSeconds(_ request: Request) -> Int {
        request.timeout.map { max(1, $0 - 1) } ?? Self.defaultLoadSeconds
    }

    /// The Page, Tabs and Events around a reply. The tab counts as seen at its URL now, so a later move shows. A
    /// command whose reply shows a sign-in wall probes the page first, so the Page section carries a fresh verdict.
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

    private func show(_ request: Request) async -> Response {
        // orderBack shows the window without making it key or activating the app, so the person keeps their focus.
        if !window.isVisible {
            window.orderBack(nil)
        }
        guard let workspace = model.workspace(named: request.workspace), let tab = workspace.currentTab else {
            return Response(ok: true, sections: [.bare("the window is showing; workspace \(request.workspace) is not open")])
        }
        display(tab)
        return Response(ok: true, sections: [.bare("showing workspace \(workspace.name)")] + (await context(tab, in: workspace)))
    }

    // MARK: Person actions

    // From the window's sidebar, menus and palette. They skip the workspaces' queues, so a click never waits behind a
    // long agent command, and they leave each workspace's current tab, the one its agent drives, where it was.

    func personShow(_ id: Int) {
        guard let tab = model.tab(id: id) else { return }
        display(tab)
    }

    /// A tab in `workspace`, or in a new ephemeral workspace when none is open. It becomes the workspace's current tab
    /// only when the workspace had none.
    @discardableResult
    func personNewTab(in workspace: Workspace?, url: String) -> Tab? {
        let target: Workspace
        if let workspace, model.workspace(named: workspace.name) === workspace {
            target = workspace
        } else if let last = model.workspaces.last {
            target = last
        } else {
            let taken = Set(model.workspaces.map(\.name))
            guard let name = (1...).lazy.map({ "workspace-\($0)" }).first(where: { !taken.contains($0) }),
                  let created = try? createWorkspace(name: name, profileName: nil) else { return nil }
            target = created
        }
        let tab = makeTab(in: target, url: url)
        if target.currentTabID == nil { target.currentTabID = tab.id }
        display(tab)
        return tab
    }

    func personNewWorkspace(name: String, profile: String?) throws {
        if let profile {
            try ProfileStore.checkName(profile)
            if deleting.contains(profile) { throw Failure("profile \(profile) is being deleted") }
        }
        guard model.workspace(named: name) == nil else { throw Failure("workspace \(name) is already open") }
        let workspace = try createWorkspace(name: name, profileName: profile)
        personNewTab(in: workspace, url: "about:blank")
    }

    func personLoad(_ url: String, in tab: Tab) {
        display(tab)
        guard !tab.isUnloaded else {
            Task {
                try? await ensureLoaded(tab)
                tab.load(url)
            }
            return
        }
        tab.load(url)
        thumbnails.scheduleCapture(for: tab)
    }

    /// A web link another app handed over: a new tab in the `user` workspace, which opens ephemeral when needed.
    func personOpenLink(_ url: URL) {
        let name = "user"
        let workspace = model.workspace(named: name) ?? (try? createWorkspace(name: name, profileName: nil))
        guard let workspace else { return }
        let tab = makeTab(in: workspace, url: url.absoluteString)
        if workspace.currentTabID == nil { workspace.currentTabID = tab.id }
        display(tab)
        thumbnails.scheduleCapture(for: tab)
    }

    func personClose(_ tab: Tab) {
        Task { await closeTab(tab) }
    }

    func personCloseWorkspace(_ workspace: Workspace) {
        Task { _ = await closeWorkspace(named: workspace.name) }
    }

    // MARK: Profiles

    private func users(of profile: String) -> [Workspace] {
        model.workspaces.filter { $0.profileName == profile }
    }

    private func profileLines() -> String {
        let names = Set(profiles.config.profileNames + profiles.namesOnDisk() + model.workspaces.compactMap(\.profileName))
        guard !names.isEmpty else { return "no named profiles" }
        return names.sorted().map { name in
            let open = users(of: name).map(\.name)
            let state = open.isEmpty ? "not open" : "open in \(open.joined(separator: ", "))"
            // ProxySpec.description never holds the password.
            let proxy = profiles.config.proxy(for: name).map { "proxy \($0.description)" } ?? "direct"
            return "- \(name): \(state), \(proxy)"
        }.joined(separator: "\n")
    }

    private func deleteProfile(_ name: String) async throws -> Response {
        try ProfileStore.checkName(name)
        guard !deleting.contains(name) else { throw Failure("profile \(name) is already being deleted") }
        let open = users(of: name).map(\.name)
        guard open.isEmpty else {
            throw Failure("profile \(name) is open in workspace \(open.joined(separator: ", ")); close it first (autoweb ws close \(open[0]))")
        }
        let directory = profiles.directory(of: name)
        let onDisk = FileManager.default.fileExists(atPath: directory.path)
        let configured = profiles.config.profileNames.contains(name)
        let hasPasskeys = !passkeys.list(profile: name).isEmpty
        guard onDisk || configured || hasPasskeys || profiles.loaded(name) != nil else {
            throw Failure("there is no profile named \(name)")
        }
        // The passkeys go first: they hold private keys, and an unreadable passkeys.json stops the delete before
        // anything else of the profile is gone.
        try passkeys.store.removeProfile(name)
        if configured { try profiles.config.removeProfile(name) }
        deleting.insert(name)
        defer { deleting.remove(name) }
        if profiles.loaded(name) != nil {
            profiles.drop(name)
            // Chrome writes a profile's preferences and cache index when CEF lets go of it, a moment after the last
            // reference goes. Deleting before that leaves a half-written profile behind.
            try? await Task.sleep(for: Self.profileReleaseDelay)
        }
        if FileManager.default.fileExists(atPath: directory.path) {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {
                throw Failure("could not delete \(directory.path): \(error.localizedDescription)")
            }
        }
        return Response(ok: true, sections: [.result("deleted profile \(name)")])
    }

    private func setProxy(_ name: String, url: String, password: String?) throws -> Response {
        try ProfileStore.checkName(name)
        var proxy = try ProxySpec.parse(url)
        if let password { proxy.password = password }
        try proxy.validate()
        try profiles.config.setProxy(proxy, for: name)
        if let profile = profiles.loaded(name) {
            try profiles.apply(proxy, to: profile)
        }
        return Response(ok: true, sections: [.result("profile \(name) uses proxy \(proxy.description)")])
    }

    private func unsetProxy(_ name: String) throws -> Response {
        try ProfileStore.checkName(name)
        let had = profiles.config.proxy(for: name) != nil
        try profiles.config.setProxy(nil, for: name)
        if let profile = profiles.loaded(name) {
            try profiles.apply(nil, to: profile)
        }
        return Response(ok: true, sections: [.result(had ? "profile \(name) goes direct" : "profile \(name) had no proxy; it goes direct")])
    }
}

// MARK: - TabHost

extension Browser: TabHost {
    func tabDidChange(_ tab: Tab) {
        scheduleSave()
    }

    func tab(_ tab: Tab, clipboardCall params: JSONObject) {
        clipboardCall(from: tab, params)
    }

    func tabDidClose(_ tab: Tab) {
        forget(tab)
    }

    /// The virtual authenticator went with the browser; the next DevTools session makes a new one.
    func tabDidUnload(_ tab: Tab) {
        passkeys.detach(tabID: tab.id)
    }

    func tabDidSettle(_ tab: Tab) {
        probeLoginSoon(tab)
        // The person's own navigation gets a fresh picture too, or a stale mark while the window is hidden.
        thumbnails.scheduleCapture(for: tab)
    }

    func tabDidStartCDP(_ tab: Tab) async {
        guard let workspace = tab.workspace else { return }
        await tabStarted(tab, in: workspace)
    }

    func tab(_ tab: Tab, createPopupForURL url: String, userGesture: Bool) -> AWBrowserView? {
        popup(from: tab, url: url, userGesture: userGesture)
    }

    func proxyCredentials(for tab: Tab) -> (username: String, password: String)? {
        guard let name = tab.workspace?.profileName, let proxy = profiles.config.proxy(for: name),
              let username = proxy.username, let password = proxy.password else { return nil }
        return (username, password)
    }

    /// What CEF does with the tab's profile: a named profile uses its proxy or goes direct (ProfileStore.apply), and
    /// an ephemeral one keeps Chrome's default, the Mac's settings.
    func fetchProxyPolicy(for tab: Tab) -> FetchProxyPolicy {
        guard let name = tab.workspace?.profileName else { return .system }
        return profiles.config.proxy(for: name).map { .proxy($0) } ?? .direct
    }
}

// MARK: - DevTools and extensions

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

    /// Every open tab by target id, for the CDP proxy's /json/list.
    func cdpTabMap() async -> [String: CDPTabInfo] {
        var map: [String: CDPTabInfo] = [:]
        for workspace in model.workspaces {
            for tab in workspace.tabs {
                if let id = await targetID(of: tab) { map[id] = CDPTabInfo(workspace: workspace.name, tabID: tab.id) }
            }
        }
        return map
    }

    private func requireProxy() throws -> CDPProxy {
        guard let cdpProxy else { throw Failure("the local DevTools endpoint did not start; see Autoweb's log") }
        return cdpProxy
    }

    fileprivate func cdpURL(_ request: Request) async throws -> Response {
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
        return Response(ok: true, sections: [.result(proxy.url), Section("CDP", fields.joined(separator: "\n"), format: .fields)])
    }

    fileprivate func cdpTargets(_ request: Request) async throws -> Response {
        let proxy = try requireProxy()
        let workspaces = model.workspace(named: request.workspace).map { [$0] } ?? model.workspaces
        var lines: [String] = []
        for workspace in workspaces {
            for tab in workspace.tabs {
                let id = await targetID(of: tab)
                let current = workspace.currentTabID == tab.id ? " (current)" : ""
                lines.append("- tab \(tab.id)\(current) in \(workspace.name): target \(id ?? "unknown"), "
                    + "\(tab.title.isEmpty ? "untitled" : tab.title) <\(tab.url)>"
                    + (id.map { " \(proxy.pageWebSocketURL($0))" } ?? ""))
            }
        }
        return Response(ok: true, sections: [Section("Targets", lines.isEmpty ? "no tabs are open" : lines.joined(separator: "\n"), format: .lines)])
    }

    fileprivate func cdpCall(_ request: Request) async throws -> Response {
        let workspace = try existingWorkspace(request)
        guard let tab = workspace.currentTab else { throw Failure("workspace \(workspace.name) has no current tab") }
        let method = request.args[0]
        guard method.wholeMatch(of: #/[A-Za-z]+\.[A-Za-z]+/#) != nil else {
            throw Failure("a DevTools method is Domain.method, such as Runtime.evaluate; not '\(method)'")
        }
        // Raising the window would take the person's focus, whichever channel asks.
        if CDPMethodPolicy.noOps.contains(method) {
            return Response(ok: true, sections: [.result("{}", format: .json)] + (await context(tab, in: workspace)))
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
        return Response(ok: true, sections: [.result(String(decoding: data, as: UTF8.self), format: .json)] + (await context(tab, in: workspace)))
    }

    fileprivate func extensionList() -> Response {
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

    fileprivate func loadExtension(_ request: Request) async throws -> Response {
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

    fileprivate func removeExtension(_ id: String) throws -> Response {
        let active = extensions.isActive(id)
        let record = try extensions.remove(id)
        let note = active ? "; this session keeps it loaded until Autoweb restarts" : ""
        return Response(ok: true, sections: [.bare("removed extension \(record.id) (\(record.name))\(note)")])
    }
}

// MARK: - Dashboard

extension Browser {
    /// Every open tab as the Dashboard draws it, in sidebar order.
    func dashboardTiles() -> [DashboardTileData] {
        model.workspaces.flatMap { workspace in
            workspace.tabs.map { tab in
                DashboardTileData(
                    id: tab.id, workspaceName: workspace.name, profileLabel: workspace.profileLabel,
                    title: tab.title, url: tab.url, isDisplayed: tab.id == model.displayedTabID,
                    isWorking: workspace.isWorking && tab.id == workspace.currentTabID, askMessage: tab.askMessage,
                    isUnloaded: tab.isUnloaded, isMuted: tab.isMuted, lastCommand: tab.lastCommand, lastCommandAt: tab.lastCommandAt,
                    thumbnail: thumbnails[tab.id])
            }
        }
    }

    /// While the Dashboard can be seen: new pictures for the stale tabs among `ids` (every stale tab when nil). A tab
    /// still loading gets a follow-up chain, since a picture now would show half a page.
    func refreshStaleThumbnails(_ ids: Set<Int>? = nil) {
        guard model.dashboardOpen, thumbnails.isVisible else { return }
        let wanted = ids ?? thumbnails.staleTabIDs
        let tabs = model.allTabs.filter { wanted.contains($0.id) && $0.isAttached && !$0.isClosed }
        var settled: [Tab] = []
        for tab in tabs {
            if tab.isLoading { thumbnails.scheduleCapture(for: tab) } else { settled.append(tab) }
        }
        guard !settled.isEmpty else { return }
        Task {
            await withTaskGroup(of: Void.self) { group in
                for tab in settled {
                    group.addTask { await self.thumbnails.capture(tab: tab) }
                }
            }
        }
    }

    /// `dashboard` opens the grid, `--hide` closes it, `-o` draws it offscreen into a PNG. None of them moves the
    /// window or activates the app.
    fileprivate func dashboard(_ request: Request) async throws -> Response {
        if request.options["hide"] != nil {
            guard request.options["out"] == nil else { throw Failure("use either --hide or -o, not both") }
            let wasOpen = model.dashboardOpen
            model.dashboardOpen = false
            return Response(ok: true, sections: [.bare(wasOpen ? "closed the Dashboard" : "the Dashboard was not open")])
        }
        if let out = request.options["out"] {
            _ = try PrivateFile.validateTarget(out)
            // A fresh picture of every tab; a tab that cannot give one keeps its last picture or none.
            let tabs = model.allTabs.filter { $0.isAttached && !$0.isClosed }
            await withTaskGroup(of: Void.self) { group in
                for tab in tabs {
                    group.addTask { await self.thumbnails.capture(tab: tab) }
                }
            }
            let tiles = dashboardTiles()
            guard let png = DashboardExporter.renderPNG(tiles: tiles, columns: model.dashboardColumns) else {
                throw Failure("could not draw the Dashboard")
            }
            try PrivateFile.write(png, toPath: out)
            let pictures = tiles.filter { $0.thumbnail != nil }.count
            let fields = ["- Tiles: \(tiles.count)", "- Pictures: \(pictures)", "- Bytes: \(png.count)"]
            return Response(ok: true, sections: [.result(out), Section("Dashboard", fields.joined(separator: "\n"), format: .fields)],
                            artifactPath: out)
        }
        model.settingsShown = false
        model.dashboardOpen = true
        refreshStaleThumbnails()
        let tiles = dashboardTiles()
        let lines = tiles.map { tile in
            let title = tile.title.isEmpty ? "(untitled)" : tile.title
            let last = tile.lastCommand.map { ", last command \($0)" } ?? ""
            return "- tab \(tile.id) in \(tile.workspaceName): \(title) <\(tile.url)>\(last)"
        }
        return Response(ok: true, sections: [
            .bare("the Dashboard is open with \(tiles.count) tile(s)"),
            Section("Tiles", lines.isEmpty ? "no tabs are open" : lines.joined(separator: "\n"), format: .lines),
        ])
    }
}
