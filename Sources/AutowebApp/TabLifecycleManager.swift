import AppKit
import AutowebCore
import CEFBridge
import Foundation

/// Tab creation, display, popups, lazy loading, freezing, unloading, idle cleanup, and person UI actions.
extension Browser {
    /// How long a hidden tab stays idle before its page freezes.
    static let freezeAfter: TimeInterval = 5 * 60
    /// How often idle tabs are checked.
    static let sweepInterval: TimeInterval = 60

    // MARK: Tab commands

    func newTab(_ request: Request) async throws -> Response {
        let url = try request.args.first.map { try Address.url($0).absoluteString }
        let workspace = try existingOrNewWorkspace(request)
        let tab = openBlankTab(in: workspace)
        display(tab)
        if let url {
            _ = try await bootstrapTab(tab)
            tab.load(url)
            return await pageResponse(tab, in: workspace, request, waitForLoad: true)
        }
        return await pageResponse(tab, in: workspace, request, waitForLoad: false)
    }

    /// A new tab after the current one, at its URL, with its sessionStorage put in place before the page's scripts run.
    /// Cookies and localStorage come along anyway: the tab is in the same workspace and profile.
    func cloneTab(_ request: Request) async throws -> Response {
        let (workspace, source) = try currentTab(request)
        let url = source.url
        let origin = Tab.webOrigin(of: url)
        let items = origin == nil ? [] : try await readStorage(.session, of: try source.loadedSession())
        let tab = openBlankTab(in: workspace, after: source)
        display(tab)
        let answer = [Section.result("cloned tab \(source.id) into tab \(tab.id) with \(Self.itemCount(items.count)) of sessionStorage")]
        guard url != "about:blank", !url.isEmpty else {
            return await pageResponse(tab, in: workspace, request, waitForLoad: false, answer: answer)
        }
        let session = try await bootstrapTab(tab)
        if let origin, !items.isEmpty {
            let script = SavedWorkspacesStore.sessionStorageRestoreScript(Dictionary(items, uniquingKeysWith: { $1 }), origin: origin)
            try await session.cdp.scripts.set(key: Self.clonedSessionStorageScript, source: script)
        }
        tab.load(url)
        let response = await pageResponse(tab, in: workspace, request, waitForLoad: true, answer: answer)
        // The copy is for this first load alone; left in, it would bring back what the page later removes.
        _ = await session.cdp.scripts.remove(key: Self.clonedSessionStorageScript)
        return response
    }

    static let clonedSessionStorageScript = "cloned-session-storage"

    func selectTab(_ request: Request) async throws -> Response {
        let workspace = try existingWorkspace(request)
        let tab = try findTab(request.args[0], in: workspace)
        workspace.currentTabID = tab.id
        display(tab)
        try await ensureLoaded(tab)
        scheduleSave()
        return Response(ok: true, sections: await context(tab, in: workspace))
    }

    func closeTab(_ request: Request) async throws -> Response {
        let workspace: Workspace
        let tab: Tab
        if let id = request.args.first {
            workspace = try existingWorkspace(request)
            tab = try findTab(id, in: workspace)
        } else {
            (workspace, tab) = try currentTab(request)
        }
        await closeTab(tab)
        guard model.workspace(named: workspace.name) === workspace, let current = workspace.currentTab else {
            return Response(ok: true, sections: [.bare("closed tab \(tab.id); workspace \(workspace.name) had no tabs left and closed")])
        }
        return await tabReply([.bare("closed tab \(tab.id)")], tab: current, in: workspace)
    }

    private func findTab(_ text: String, in workspace: Workspace) throws -> Tab {
        guard let id = Int(text), let tab = workspace.tabs.first(where: { $0.id == id }) else {
            let ids = workspace.tabs.map { String($0.id) }.joined(separator: ", ")
            throw Failure("workspace \(workspace.name) has no tab \(text); its tabs are \(ids)")
        }
        return tab
    }

    /// Creates a new blank tab, after `opener` or last, and selects it as `workspace`'s current tab.
    func openBlankTab(in workspace: Workspace, after opener: Tab? = nil) -> Tab {
        let tab = makeTab(in: workspace, url: "about:blank", after: opener)
        workspace.currentTabID = tab.id
        return tab
    }

    /// Waits for a fresh blank tab's initial load, ensures CDP core domains are on, and installs pending storage scripts.
    func bootstrapTab(_ tab: Tab) async throws -> TabSession {
        guard await tab.waitForLoad(timeout: Self.closeTimeout) != .closed else {
            throw Failure("tab \(tab.id) closed before it opened")
        }
        return try await bootstrapSession(for: tab)
    }

    /// Ensures an already-open tab's session is bootstrapped and its pending storage script is synced.
    func bootstrapSession(for tab: Tab) async throws -> TabSession {
        let session = try tab.loadedSession()
        try await session.ensureBootstrapped()
        await tab.syncPendingStorageScript()
        return session
    }

    func makeTab(in workspace: Workspace, url: String, after opener: Tab? = nil) -> Tab {
        let tab = add(newView(in: workspace, url: url), url: url, to: workspace, after: opener)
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
    func tabStarted(_ tab: Tab, in workspace: Workspace) async {
        guard let session = tab.session else { return }
        try? await passkeys.attach(tab: tab, profileName: workspace.profileName ?? StoredPasskey.ephemeralProfile)
        await applyFakeDevices(workspace, to: session)
        let effective = effectiveConfig(for: workspace)
        if effective.adblock {
            try? await session.cdp.fetch.setAdFilter(await adBlocker.filter())
        }
        await applyPageConfig(effective, to: session)
    }

    /// Gives every loaded tab the `images`, `autoplay` and `back-forward-cache` values its workspace resolves to now.
    func syncPageConfig() async {
        for workspace in model.workspaces {
            let effective = effectiveConfig(for: workspace)
            for session in workspace.tabs.compactMap({ $0.isAttached ? $0.session : nil }) {
                await applyPageConfig(effective, to: session)
            }
        }
    }

    /// The settings a tab's DevTools session enforces. Each document script also runs in the page loaded now, so a
    /// change takes effect without a reload.
    private func applyPageConfig(_ effective: EffectiveTabConfig, to session: TabSession) async {
        try? await session.cdp.fetch.setBlockImages(!effective.images)
        try? await session.cdp.scripts.set(
            key: "autoplay-policy",
            source: effective.autoplay ? nil : PageConfigScripts.autoplay(blocked: true),
            live: PageConfigScripts.autoplay(blocked: !effective.autoplay))
        try? await session.cdp.scripts.set(
            key: "disable-bfcache",
            source: effective.backForwardCache ? nil : PageConfigScripts.backForwardCache(reload: true),
            live: PageConfigScripts.backForwardCache(reload: !effective.backForwardCache))
    }

    /// Closes the browser and waits for CEF, then drops the tab even if CEF never answered.
    func closeTab(_ tab: Tab) async {
        await tab.close(timeout: Self.closeTimeout)
        tab.finishClose()
    }

    /// Takes a closed tab out of its workspace: a close that autoweb asked for, or one the page made itself
    /// (window.close()). A workspace left with no tabs closes too.
    func forget(_ tab: Tab) {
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
    func popup(from opener: Tab, url: String, userGesture: Bool) -> AWBrowserView? {
        guard userGesture, let workspace = opener.workspace, model.workspace(named: workspace.name) === workspace else { return nil }
        let view = AWBrowserView(forPopupWithFrame: tabContainer.bounds)
        insertBelowDisplayed(view)
        let tab = add(view, url: url, to: workspace, after: opener)
        tab.isMuted = opener.isMuted
        scheduleSave()
        let byAgent = queue.activeCount(workspace: workspace.name) > 0
            || Date().timeIntervalSince(workspace.lastAgentInputAt) < Workspace.agentInputGrace
        if byAgent {
            workspace.currentTabID = tab.id
        }
        if model.displayedTabID == opener.id || model.displayedTabID == nil {
            display(tab)
        }
        return view
    }

    // MARK: Lazy loading, freezing, unloading and cleanup

    /// Before a command on the current tab: an unloaded tab loads and a frozen one wakes.
    func prepareCurrentTab(_ request: Request) async throws {
        guard let tab = model.workspace(named: request.workspace)?.currentTab else { return }
        try await ensureLoaded(tab)
        if let session = tab.session, session.isFrozen {
            session.isFrozen = false
            _ = try? await session.cdp.send("Page.setWebLifecycleState", ["state": "active"], timeout: .seconds(5))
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
            let session = try await self.bootstrapSession(for: tab)
            if let items = tab.savedSessionStorage, !items.isEmpty, let origin = Tab.webOrigin(of: url) {
                let source = SavedWorkspacesStore.sessionStorageRestoreScript(items, origin: origin)
                try? await session.cdp.scripts.set(key: TabSession.sessionRestoreScript, source: source)
            }
            if tab.zoom != 1 { view.zoomLevel = Self.zoomLevel(for: tab.zoom) }
            if url != "about:blank", !url.isEmpty {
                tab.load(url)
                _ = await tab.waitForLoad(timeout: .seconds(Self.defaultLoadSeconds))
            }
            // The saved sessionStorage is for this first load alone.
            await session.removeSessionRestoreScript()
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
        guard let session = tab.session, session.isFrozen else { return }
        session.isFrozen = false
        Task { _ = try? await session.cdp.send("Page.setWebLifecycleState", ["state": "active"], timeout: .seconds(5)) }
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
        let windowSeen = window.isVisiblyOnScreen
        var closing: [Tab] = []
        for workspace in model.workspaces where !workspace.isWorking {
            let effective = effectiveConfig(for: workspace)
            for tab in workspace.tabs where !tab.isClosed && tab.session?.dialog == nil && tab.askMessage == nil
                && loadingTabs[tab.id] == nil && !unloadingTabs.contains(tab.id) && tab.session?.recorder == nil {
                let shown = windowSeen && tab.id == model.displayedTabID
                if shown { continue }
                if activeClock.isExpired(lastActiveAt: tab.lastActiveMark, closeUnusedDays: effective.closeUnusedDays) {
                    closing.append(tab)
                    continue
                }
                let idle = now.timeIntervalSince(tab.lastUsedAt)
                var unloadAfter = TimeInterval(effective.unloadMinutes) * 60
                if underPressure { unloadAfter = max(60, unloadAfter / 4) }
                if effective.unload, !tab.isUnloaded, tab.id != model.displayedTabID, idle >= unloadAfter {
                    unloadIdleTab(tab, in: workspace)
                } else if let session = tab.liveSession, !tab.isLoading, idle >= Self.freezeAfter {
                    session.isFrozen = true
                    Task { _ = try? await session.cdp.send("Page.setWebLifecycleState", ["state": "frozen"], timeout: .seconds(5)) }
                }
            }
        }
        for tab in closing {
            logCleanup("closed tab \(tab.id) in workspace \(tab.workspace?.name ?? "?") (\(tab.url)): unused for "
                + "\(effectiveConfig(for: tab.workspace).closeUnusedDays) active day(s)")
            Task { await closeTab(tab) }
        }
        if !underPressure, workspacesFile != nil, !savingPaused, periodicStorageCapture == nil,
           model.workspaces.contains(where: { $0.profileName != nil }) {
            periodicStorageCapture = Task { @MainActor [weak self] in
                defer { self?.periodicStorageCapture = nil }
                guard let self else { return }
                await self.captureSessionStorage()
                guard !Task.isCancelled, !self.quitting else { return }
                self.saveNow()
            }
        }
    }

    /// Before unloading an idle named-profile tab, captures its sessionStorage and syncs its passkeys asynchronously,
    /// then re-checks every guard in case the tab was woken, displayed, used, or closed while awaiting CDP.
    private func unloadIdleTab(_ tab: Tab, in workspace: Workspace) {
        guard let profileName = workspace.profileName else {
            tab.unload()
            return
        }
        let lastUsedBefore = tab.lastUsedAt
        unloadingTabs.insert(tab.id)
        Task { @MainActor [weak self] in
            defer { self?.unloadingTabs.remove(tab.id) }
            guard let self else { return }
            await self.captureSessionStorage(for: tab)
            await self.passkeys.syncFromTab(tab, profileName: profileName)
            guard !self.quitting, !tab.isClosed, !tab.isUnloaded,
                  tab.id != self.model.displayedTabID,
                  tab.lastUsedAt == lastUsedBefore,
                  tab.workspace?.isWorking == false,
                  tab.session?.dialog == nil,
                  tab.askMessage == nil,
                  tab.session?.recorder == nil,
                  self.loadingTabs[tab.id] == nil else { return }
            tab.unload()
            self.saveNow()
        }
    }

    /// One line in `<logs>/cleanup.log`, created 0600, never through a symlink.
    func logCleanup(_ message: String) {
        try? POSIXIO.appendPrivateLine("\(Date().ISO8601Format()) \(message)", to: "cleanup.log", in: logsFolder)
    }

    /// The settings that apply to a workspace's tabs now: workspace > profile > global > default.
    func effectiveConfig(for workspace: Workspace?) -> EffectiveTabConfig {
        config.hierarchy().effective(workspace: workspace?.name, profile: workspace?.profileName)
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
            guard let created = try? createWorkspace(name: nextWorkspaceName(), profileName: nil) else { return nil }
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

    func nextWorkspaceName() -> String { model.nextWorkspaceName() }

    static let zoomSteps: [Double] = [0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3]

    // Back, forward and reload on an unloaded tab load it: it has no history and its page is not there to reload.

    func personGoBack(_ tab: Tab) {
        personNavigate(tab) { $0.goBack() }
    }

    func personGoForward(_ tab: Tab) {
        personNavigate(tab) { $0.goForward() }
    }

    func personReload(_ tab: Tab) {
        personNavigate(tab) { $0.reloadIgnoringCache(false) }
    }

    /// ⌘+, ⌘- and ⌘0 (`step` 0): Chromium's own zoom, which stays as the tab moves to other pages. An unloaded tab
    /// loads with the new zoom.
    func personZoom(_ tab: Tab, by step: Int) {
        let steps = Self.zoomSteps
        let index = steps.firstIndex { $0 >= tab.zoom - 0.001 } ?? steps.count - 1
        tab.zoom = step == 0 ? 1 : steps[min(steps.count - 1, max(0, index + step))]
        personNavigate(tab) { $0.zoomLevel = Self.zoomLevel(for: tab.zoom) }
    }

    private func personNavigate(_ tab: Tab, _ action: (AWBrowserView) -> Void) {
        noteUse(tab)
        guard !tab.isUnloaded, let view = tab.view else {
            Task { try? await self.ensureLoaded(tab) }
            return
        }
        action(view)
        thumbnails.scheduleCapture(for: tab)
    }

    /// The Dashboard's Mute and Unmute.
    func personToggleMute(_ id: Int) {
        guard let tab = model.tab(id: id) else { return }
        tab.muteSetByPerson = true
        tab.isMuted.toggle()
    }

    func show(_ request: Request) async -> Response {
        // orderBack shows the window without making it key or activating the app, so the person keeps their focus.
        if !window.isVisible { window.orderBack(nil) }
        guard let workspace = model.workspace(named: request.workspace), let tab = workspace.currentTab else {
            return Response(ok: true, sections: [.bare("the window is showing; workspace \(request.workspace) is not open")])
        }
        display(tab)
        return await tabReply([.bare("showing workspace \(workspace.name)")], tab: tab, in: workspace)
    }
}

// MARK: - TabHost

extension Browser: TabHost {
    func tabDidChange(_ tab: Tab) { scheduleSave() }
    func tab(_ tab: Tab, clipboardCall params: JSONObject) { clipboardCall(from: tab, params) }
    func tabDidClose(_ tab: Tab) { forget(tab) }
    func tabDidUnload(_ tab: Tab) { passkeys.detach(tabID: tab.id) }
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
        guard case .proxy(let proxy)? = fetchProxyPolicy(for: tab),
              let username = proxy.username, let password = proxy.password else { return nil }
        return (username, password)
    }

    /// What CEF does with the tab's profile: a named profile uses its own or the global proxy, else goes direct
    /// (ProfileStore.apply); an ephemeral one uses its workspace's or the global proxy, else keeps Chrome's default,
    /// the Mac's settings. Returns nil when config.json or a proxy scope is unreadable so requests fail closed.
    func fetchProxyPolicy(for tab: Tab) -> FetchProxyPolicy? {
        guard let workspace = tab.workspace else { return nil }
        if config.loadFailed || config.configFile.hasUnreadableProxy(workspace: workspace.name, profile: workspace.profileName) {
            return nil
        }
        guard let name = workspace.profileName else { return profiles.ephemeralPolicy(of: workspace.profile) }
        return config.proxy(for: name).map { .proxy($0) } ?? .direct
    }
}

/// The document scripts that enforce per-workspace page settings Chrome only offers for the whole browser.
enum PageConfigScripts {
    /// The browser runs with `--autoplay-policy=no-user-gesture-required`, so this script is what holds media back in
    /// a workspace with `autoplay` off: `play()` fails and a declarative `autoplay` start pauses until the page has
    /// seen a click or a key. The fake camera's own elements (`__awFakeMedia`) still play. Running it again only flips
    /// the switch, so turning `autoplay` on frees the page loaded now.
    static func autoplay(blocked: Bool) -> String {
        """
        (() => {
          const gate = window.__autowebAutoplay;
          if (gate) { gate.blocked = \(blocked); return; }
          if (!\(blocked) || typeof HTMLMediaElement === 'undefined') return;
          const state = { blocked: true };
          Object.defineProperty(window, '__autowebAutoplay', { value: state });
          const held = (el) => state.blocked && !el.__awFakeMedia && !(navigator.userActivation
            && (navigator.userActivation.isActive || navigator.userActivation.hasBeenActive));
          const play = HTMLMediaElement.prototype.play;
          HTMLMediaElement.prototype.play = function () {
            if (held(this)) {
              return Promise.reject(new DOMException('Autoplay is disabled by autoweb config (autoplay=off)', 'NotAllowedError'));
            }
            return play.apply(this, arguments);
          };
          // A media element's own autoplay never calls play(); its play event comes first, and pausing there stops it.
          document.addEventListener('play', (event) => {
            const el = event.target;
            if (el instanceof HTMLMediaElement && held(el)) el.pause();
          }, true);
        })();
        """
    }

    /// Chrome's back-forward cache is one feature switch for the whole browser. A page restored from it fires
    /// `pageshow` with `persisted`, and reloading there gives the fresh page `back-forward-cache=off` asks for.
    static func backForwardCache(reload: Bool) -> String {
        """
        (() => {
          const state = window.__autowebBFCache;
          if (state) { state.reload = \(reload); return; }
          if (!\(reload)) return;
          const next = { reload: true };
          Object.defineProperty(window, '__autowebBFCache', { value: next });
          window.addEventListener('pageshow', (event) => {
            if (event.persisted && next.reload) location.reload();
          });
        })();
        """
    }
}
