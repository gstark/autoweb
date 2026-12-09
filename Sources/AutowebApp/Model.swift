import AppKit
import AutowebCore
import CEFBridge
import Observation

/// What the window shows: the open workspaces and the one tab on screen. The window UI binds to this; the Browser
/// changes it only through display(_:), so the hooks see every change.
@Observable @MainActor
final class BrowserModel {
    var workspaces: [Workspace] = []
    private(set) var displayedTabID: Int?
    /// Tab IDs, the most recently displayed first, for the ⌃⇥ switcher. Closed tabs drop out in `recentTabs`.
    private(set) var mruTabIDs: [Int] = []
    /// The Dashboard covers the content area (⌘D, `autoweb dashboard`).
    var dashboardOpen = false
    /// 0 is a responsive grid, 1...6 a fixed count of columns.
    var dashboardColumns = 0
    /// The Settings tab covers the content area (⌘,, `autoweb://settings`).
    var settingsShown = false
    var settingsSection: SettingsSection = .general
    var appearance = SettingsAppearance()
    /// Why `workspaces.json` could not be read at launch; the sidebar shows it, and nothing is saved this run.
    var workspacesProblem: String?
    /// When the person last clicked or typed in the window. Page clipboard calls just after it go to the Mac's
    /// clipboard; every other one stays in the workspace (ClipboardRoutingPolicy).
    @ObservationIgnored var lastHumanInputAt = Date.distantPast

    /// Called after the displayed tab changes, with the new ID.
    @ObservationIgnored var onDisplay: ((Int?) -> Void)?
    /// Called after a workspace is added or removed.
    @ObservationIgnored var onWorkspacesChange: (() -> Void)?
    /// Called when anything `workspaces.json` keeps may have changed (a tab, a URL, a title, the displayed tab).
    @ObservationIgnored var onSaveNeeded: (() -> Void)?

    func workspace(named name: String) -> Workspace? {
        workspaces.first { $0.name == name }
    }

    var allTabs: [Tab] { workspaces.flatMap(\.tabs) }

    func tab(id: Int) -> Tab? {
        allTabs.first { $0.id == id }
    }

    var displayedTab: Tab? { displayedTabID.flatMap(tab(id:)) }

    /// Open tabs, the most recently displayed first; tabs never displayed come last, in sidebar order.
    var recentTabs: [Tab] {
        let tabs = allTabs
        let byID = Dictionary(uniqueKeysWithValues: tabs.map { ($0.id, $0) })
        let seen = mruTabIDs.compactMap { byID[$0] }
        let seenIDs = Set(seen.map(\.id))
        return seen + tabs.filter { !seenIDs.contains($0.id) }
    }

    func display(_ id: Int?) {
        guard displayedTabID != id else { return }
        displayedTabID = id
        if let id {
            let open = Set(allTabs.map(\.id))
            mruTabIDs = [id] + mruTabIDs.filter { $0 != id && open.contains($0) }
        }
        onDisplay?(id)
        onSaveNeeded?()
    }

    func add(_ workspace: Workspace) {
        workspaces.append(workspace)
        onWorkspacesChange?()
    }

    func remove(_ workspace: Workspace) {
        workspaces.removeAll { $0 === workspace }
        workspace.releaseProfile()
        onWorkspacesChange?()
    }
}

/// An agent's set of tabs on one profile. Commands for a workspace run one at a time (Browser's queue).
@Observable @MainActor
final class Workspace {
    let name: String
    /// nil: a fresh in-memory profile that this workspace owns and drops on close. Otherwise a named persistent
    /// profile, shared with every other workspace that names it.
    let profileName: String?
    /// nil once the workspace closes. The window's views can outlive a closed workspace, and CEF lets go of a named
    /// profile (and writes it to disk) only after its last reference goes, which `profile delete` waits for.
    @ObservationIgnored private(set) var profile: AWProfile?
    var tabs: [Tab] = []
    /// The tab the agent's commands act on.
    var currentTabID: Int?
    /// An agent command runs on this workspace now; the sidebar shows a green dot.
    var isWorking = false

    /// When an agent command last sent input to a page. Input can open a popup just after the command returns.
    @ObservationIgnored var lastAgentInputAt = Date.distantPast
    /// The `download` command waiting for a file. On the workspace, not a tab: a link with target=_blank downloads
    /// in the popup it opens.
    @ObservationIgnored var download: DownloadWait?
    /// Origins loaded by `state load` whose localStorage is waiting for a tab to navigate there.
    @ObservationIgnored var pendingStorage: [String: [StorageState.Item]] = [:]
    /// The workspace's own clipboard: agent copies and pastes use it, never the Mac's (`autoweb clipboard`).
    @ObservationIgnored var clipboard = WorkspaceClipboard()
    /// The position every tab of the workspace reports (`geo set`); nil reports the real one, which nothing grants.
    @ObservationIgnored var geoLocation: GeoLocation?
    /// The fake camera and microphone every tab of the workspace gets (`media set`); nil gives none.
    @ObservationIgnored var fakeMedia: FakeMediaConfig?
    /// What `media set` was given: `pattern` or the file's path.
    @ObservationIgnored var fakeMediaSource: String?

    init(name: String, profileName: String?, profile: AWProfile) {
        self.name = name
        self.profileName = profileName
        self.profile = profile
    }

    var currentTab: Tab? { currentTabID.flatMap { id in tabs.first { $0.id == id } } }

    func releaseProfile() {
        profile = nil
    }

    var profileLabel: String { profileName ?? "ephemeral" }

    /// How long after an agent's input a popup still counts as the agent's.
    static let agentInputGrace: TimeInterval = 2
}

/// An HTTP Basic or Digest challenge from a site, answered once from the login bar.
@MainActor
final class LoginChallenge {
    let host: String
    let port: Int
    let realm: String
    let scheme: String
    private var completion: AWAuthCompletion?

    init(host: String, port: Int, realm: String, scheme: String, completion: @escaping AWAuthCompletion) {
        (self.host, self.port, self.realm, self.scheme) = (host, port, realm, scheme)
        self.completion = completion
    }

    /// `host` or `host:port` when the port is not the scheme's default.
    var site: String { [0, 80, 443].contains(port) ? host : "\(host):\(port)" }

    func submit(username: String, password: String) {
        completion?(username, password)
        completion = nil
    }

    /// CEF cancels the challenge when both values are nil.
    func cancel() {
        completion?(nil, nil)
        completion = nil
    }
}

/// How a page load ended.
enum LoadOutcome: Equatable {
    case finished
    case failed(code: Int, text: String)
    case closed
    /// A JavaScript dialog opened and holds the page; the load goes on once it is answered.
    case dialog
}

/// One browser. Its page state mirrors CEF's callbacks; commands wait on its attach, load and close signals.
@Observable @MainActor
final class Tab {
    let id: Int
    @ObservationIgnored weak var workspace: Workspace?
    /// nil while the tab is unloaded: restored at launch and not used yet, or unloaded when idle. No browser and no
    /// renderer exist for it then; `Browser.ensureLoaded` makes one on the next display or command.
    @ObservationIgnored private(set) var view: AWBrowserView?
    /// The sidebar and the Dashboard dim an unloaded tab.
    private(set) var isUnloaded = false
    /// The tab's audio is muted (`background-audio` off, or the Dashboard's Mute).
    var isMuted = false {
        didSet { view?.isAudioMuted = isMuted }
    }
    /// The person changed the mute; config changes leave it alone from then on.
    @ObservationIgnored var muteSetByPerson = false
    /// Page.setWebLifecycleState froze the page while it was hidden and idle.
    @ObservationIgnored var isFrozen = false
    /// When the tab was last shown or acted on: idle unloading counts from here.
    @ObservationIgnored var lastUsedAt = Date()
    /// The active-running clock's reading at the last use: `close-unused-days` counts from here.
    @ObservationIgnored var lastActiveMark: TimeInterval = 0
    /// sessionStorage to put back into the page the next time the tab loads.
    @ObservationIgnored var savedSessionStorage: [String: String]?
    /// The thumbnail file saved with the tab, kept for the next save while the tab is unloaded.
    @ObservationIgnored var savedThumbnailFile: String?
    /// Called on the native find bar's result: the number of matches and the active one (1-based).
    @ObservationIgnored var onFindResult: ((Int, Int) -> Void)?
    var title = ""
    var url = ""
    var isLoading = false
    var canGoBack = false
    var canGoForward = false
    var isClosed = false
    /// The last agent command on this tab and when it ended, for the Dashboard.
    var lastCommand: String?
    var lastCommandAt: Date?
    /// The person's page zoom (⌘+, ⌘-, ⌘0); 1 is actual size.
    @ObservationIgnored var zoom = 1.0
    /// The tab's DevTools target id, which is its main frame's id, once Browser.targetID(of:) has asked.
    @ObservationIgnored var targetID: String?
    /// The agent's question while it waits for the person (the ask bar); nil when nobody waits.
    private(set) var askMessage: String?
    /// A site's HTTP login waiting for the person (the login bar).
    private(set) var loginChallenge: LoginChallenge?
    /// Whether the page asks for a sign-in, from the last probe after a load, an in-page move or a page command;
    /// cleared when a load starts. The sidebar's 1Password button shows it.
    var loginVerdict = LoginVerdict.none
    /// The pending probe after a load or an in-page move; a newer one replaces it, and a new load drops it.
    @ObservationIgnored var loginProbe: Task<Void, Never>?
    /// The address an agent command asked for and the one the tab ended on, while the tab stays on that page. A later
    /// probe of the same page keeps the redirect in its verdict.
    @ObservationIgnored var loginRequestedURL: (requested: String, finalURL: String)?
    /// Called when a load finishes or the URL changes without a load, so the page can be probed for a sign-in.
    @ObservationIgnored var onPageSettled: ((Tab) -> Void)?
    /// The main frame's HTTP status from its last finished load; nil before one or after a load starts.
    @ObservationIgnored var httpStatus: Int?

    /// The CEF delegate. AWBrowserView holds its delegate weakly, so the tab keeps it alive.
    @ObservationIgnored private var adapter: TabDelegate?
    @ObservationIgnored let cdp: CDP
    /// What happened to the tab since the last reply (a redirect, a move nobody asked for); said once.
    @ObservationIgnored var events: [String] = []
    /// The URL the last reply showed, to tell when the tab moved between commands.
    @ObservationIgnored var lastCommandURL: String?
    /// The highest ref any frame of this tab handed out. Every frame starts counting above it, so refs never collide.
    @ObservationIgnored var refSeed = 0
    /// Refs that live in a frame the page's own scripts cannot reach (a cross-origin iframe), and that frame.
    @ObservationIgnored var frameRefs: [String: FrameHandle] = [:]
    /// The last snapshot of each target ("" is the whole page), for `snapshot --diff`.
    @ObservationIgnored var snapshots: [String: (doc: String, tree: String)] = [:]
    @ObservationIgnored let attached = Signal<Bool>()
    @ObservationIgnored let loadStarted = Signal<Void>()
    @ObservationIgnored let loaded = Signal<LoadOutcome>()
    @ObservationIgnored let closed = Signal<Void>()
    /// Fires when the person answers the ask bar, or with false when the tab closes first.
    @ObservationIgnored let askAnswered = Signal<Bool>()
    /// The agent's pointer in viewport coordinates; nil until the first move, which comes in from an edge.
    @ObservationIgnored var pointer: CGPoint?
    @ObservationIgnored var motion = Motion()
    /// Mouse buttons and modifier keys the agent holds down (mouse down, key down), as CDP's bit masks.
    @ObservationIgnored var heldButtons = 0
    @ObservationIgnored var heldModifiers = 0
    /// The JavaScript dialog the page waits on, until `dialog accept` or `dialog dismiss`.
    @ObservationIgnored var dialog: PendingDialog?
    /// Files for the page's next file chooser (`upload` on a button that opens one).
    @ObservationIgnored var uploadFiles: [String]?
    @ObservationIgnored var consoleMessages: [ConsoleEntry] = []
    @ObservationIgnored var unreadConsoleErrors = 0
    @ObservationIgnored var networkRequests: [NetworkEntry] = []
    @ObservationIgnored var networkByCDPID: [String: Int] = [:]
    @ObservationIgnored var nextNetworkID = 1
    @ObservationIgnored var emulation = ViewportEmulation()
    @ObservationIgnored var pendingStorageScriptID: String?
    /// `Page.addScriptToEvaluateOnNewDocument` ids of the fake device shims ("geo", "media"), while installed.
    @ObservationIgnored var deviceScriptIDs: [String: String] = [:]
    /// Requests the workspace's ad blocking failed in this tab.
    @ObservationIgnored var blockedAdCount = 0
    /// The demo video recording of this tab (`video start`), until `video stop`.
    @ObservationIgnored var recorder: VideoRecorder?
    /// The file `recorder` writes, for `video status`.
    @ObservationIgnored var recordingPath: String?
    /// Set once loading starts, so a waiter is answered by the end of a load and not by an earlier idle state.
    @ObservationIgnored private var sawLoadingStart = false
    @ObservationIgnored private var loadFailure: LoadOutcome?
    /// How the load since the last beginLoadWait ended, for a waiter that arrives after it did.
    @ObservationIgnored private var loadOutcome: LoadOutcome?

    /// Calls Browser back for popups and for closes the page started itself.
    @ObservationIgnored var onPopup: ((Tab, String, Bool) -> AWBrowserView?)?
    @ObservationIgnored var onClose: ((Tab) -> Void)?
    @ObservationIgnored var proxyCredentials: (() -> (username: String, password: String)?)?

    /// Called for each call the page makes on the clipboard binding.
    @ObservationIgnored var onClipboardCall: ((Tab, JSONObject) -> Void)?

    /// `view` nil makes an unloaded tab that keeps `initialURL` and `title` until it loads.
    init(id: Int, workspace: Workspace, view: AWBrowserView?, initialURL: String, title: String = "") {
        self.id = id
        self.workspace = workspace
        self.url = initialURL
        self.title = title
        self.cdp = CDP()
        if let view {
            bind(view)
        } else {
            isUnloaded = true
        }
        self.cdp.onEvent = { [weak self] method, params, session in
            guard let self else { return }
            if method == "Runtime.consoleAPICalled" || method == "Runtime.exceptionThrown" {
                self.recordConsole(method, params)
            } else if session.isEmpty && method.hasPrefix("Network.") {
                self.recordNetwork(method, params)
            } else if session.isEmpty && method == "Runtime.bindingCalled" {
                self.onClipboardCall?(self, params)
            }
        }
    }

    var isAttached: Bool { view?.isAttached ?? false }

    /// Puts a fresh browser view under the tab: at creation, or when an unloaded tab loads again.
    func bind(_ view: AWBrowserView) {
        self.view = view
        let adapter = TabDelegate(tab: self)
        self.adapter = adapter
        view.delegate = adapter
        view.isAudioMuted = isMuted
        cdp.view = view
        isUnloaded = false
        isFrozen = false
    }

    /// Closes the browser but keeps the tab: its URL, title, thumbnail and mute stay, and the next display or command
    /// loads it again. The page's history and in-memory state go; its profile's cookies and storage stay.
    func unload() {
        guard let view, !isClosed else { return }
        view.delegate = nil
        adapter = nil
        self.view = nil
        cdp.reset("tab \(id) was unloaded")
        cdp.view = nil
        // CEFBridge keeps the view until CEF finishes the close, or creates the browser and closes it then.
        view.closeBrowserForce(true)
        view.removeFromSuperview()
        isUnloaded = true
        isFrozen = false
        isLoading = false
        canGoBack = false
        canGoForward = false
        targetID = nil
        frameRefs = [:]
        snapshots = [:]
        forgetLoginProbe()
        loginVerdict = .none
        httpStatus = nil
        pointer = nil
        heldButtons = 0
        heldModifiers = 0
        pendingStorageScriptID = nil
        deviceScriptIDs = [:]
        stopRecording()
        emulation = ViewportEmulation()
        beginLoadWait()
    }

    /// Ends a recording without a file: the tab closed or unloaded under it.
    func stopRecording() {
        recorder?.cancel()
        recorder = nil
        recordingPath = nil
    }

    /// Shows the ask bar over this tab. Only the model changes: the window stays where it is and nothing takes focus.
    func ask(_ message: String) {
        askMessage = message
    }

    /// Hides the ask bar when the command ends via condition, timeout, or error.
    func cancelAsk() {
        askMessage = nil
    }

    /// The person pressed Done.
    func completeAsk() {
        guard askMessage != nil else { return }
        askMessage = nil
        askAnswered.fire(true)
    }

    /// Shows the login bar over this tab. A challenge still open is cancelled, so its completion runs exactly once.
    func requestLogin(_ challenge: LoginChallenge) {
        loginChallenge?.cancel()
        loginChallenge = challenge
    }

    func submitLogin(username: String, password: String) {
        let challenge = loginChallenge
        loginChallenge = nil
        challenge?.submit(username: username, password: password)
    }

    func cancelLogin() {
        let challenge = loginChallenge
        loginChallenge = nil
        challenge?.cancel()
    }

    /// Starts a load. Call `waitForLoad` afterwards to learn how it ended.
    func load(_ url: String) {
        beginLoadWait()
        self.url = url
        view?.loadURL(url)
    }

    /// Resets the load tracking before a navigation that this tab starts or that CEF starts on creation.
    func beginLoadWait() {
        sawLoadingStart = false
        loadFailure = nil
        loadOutcome = nil
    }

    /// A load began since the last beginLoadWait, or already ended.
    var loadBegan: Bool { sawLoadingStart || loadOutcome != nil }

    /// Waits for a navigation the tab was just told to make. A same-document one (a fragment, pushState) never loads,
    /// so a load that has not begun within `startWithin` is taken as none. nil when the load outlasted `timeout`.
    func waitForNavigation(startWithin: Duration = .milliseconds(500), timeout: Duration) async -> LoadOutcome? {
        if isClosed { return .closed }
        if !loadBegan && !isLoading {
            _ = await loadStarted.wait(timeout: startWithin)
            if !loadBegan && !isLoading { return .finished }
        }
        return await waitForLoad(timeout: timeout)
    }

    /// nil when `timeout` ran out first.
    func waitForLoad(timeout: Duration) async -> LoadOutcome? {
        if isClosed { return .closed }
        if let loadOutcome { return loadOutcome }
        return await loaded.wait(timeout: timeout)
    }

    /// true once CEF created the browser; false when the tab closed first; nil on timeout.
    func waitForAttach(timeout: Duration) async -> Bool? {
        if isClosed { return false }
        if isAttached { return true }
        return await attached.wait(timeout: timeout)
    }

    /// Closes the browser and waits until CEF has torn it down, or `timeout` runs out.
    func close(timeout: Duration) async {
        if isClosed { return }
        guard let view else { return finishClose() }
        // Before CEF creates the browser, CEFBridge closes it on creation and never reports the attach.
        view.closeBrowserForce(true)
        _ = await closed.wait(timeout: timeout)
    }

    // MARK: CEF callbacks, through TabDelegate

    fileprivate func didAttach() {
        // Enable Runtime and Network immediately on attach so early console messages and requests are recorded.
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = try? await self.cdp.start()
            await self.syncPendingStorageScript()
        }
        attached.fire(true)
    }

    fileprivate func willClose() {
        finishClose()
    }

    /// Marks the tab closed and answers every waiter. CEF's close callback calls it; so does a close that CEF never
    /// confirmed, so no command waits on a tab that is gone.
    func finishClose() {
        guard !isClosed else { return }
        isClosed = true
        isLoading = false
        forgetLoginProbe()
        view?.removeFromSuperview()
        if askMessage != nil {
            askMessage = nil
            askAnswered.fire(false)
        }
        cancelLogin()
        // CEF waits on the dialog's callback even while the browser closes.
        dialog?.resolve(accept: dialog?.type == .beforeUnload, text: nil)
        dialog = nil
        cdp.blockedByDialog = false
        stopRecording()
        cdp.reset("tab \(id) closed")
        // Every command waiting on this tab returns now instead of at its timeout.
        attached.fire(false)
        loadStarted.fire(())
        loaded.fire(.closed)
        closed.fire(())
        onClose?(self)
    }

    fileprivate func loadingStateChanged(isLoading: Bool, canGoBack: Bool, canGoForward: Bool) {
        self.isLoading = isLoading
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        if isLoading {
            sawLoadingStart = true
            forgetLoginProbe()
            loginVerdict = .none
            httpStatus = nil
            loadStarted.fire(())
        } else if sawLoadingStart {
            sawLoadingStart = false
            let outcome = loadFailure ?? .finished
            loadFailure = nil
            loadOutcome = outcome
            loaded.fire(outcome)
            onPageSettled?(self)
        }
    }

    fileprivate func failed(code: Int, text: String) {
        // ERR_ABORTED: a newer navigation replaced this one, which is not a failure of the page the agent asked for.
        guard code != -3 else { return }
        loadFailure = .failed(code: code, text: text)
    }

    fileprivate func titleChanged(_ title: String) {
        self.title = title
        onChange?()
    }
    fileprivate func urlChanged(_ url: String) {
        self.url = url
        onChange?()
        // A sign-in flow such as Google's moves from the email step to the password step without a load.
        if !isLoading { onPageSettled?(self) }
    }
    /// A new page starts loading. The old page's probe and verdict no longer apply, and the page has not settled, so
    /// nothing probes it yet.
    fileprivate func didStartLoadingURL(_ url: String) {
        self.url = url
        forgetLoginProbe()
        loginVerdict = .none
        httpStatus = nil
        onChange?()
    }

    /// Drops a pending probe and the redirect context of the page the tab leaves.
    private func forgetLoginProbe() {
        loginProbe?.cancel()
        loginProbe = nil
        loginRequestedURL = nil
    }

    fileprivate func didFinishLoadingURL(_ url: String, status: Int) {
        self.url = url
        httpStatus = status > 0 ? status : nil
        consumePendingStorage(for: url)
        onChange?()
    }

    /// Called when the URL or title changes, so the workspaces file is saved again.
    @ObservationIgnored var onChange: (() -> Void)?

    fileprivate func findUpdated(count: Int, active: Int) {
        onFindResult?(count, active)
    }

    fileprivate func popup(url: String, userGesture: Bool) -> AWBrowserView? {
        onPopup?(self, url, userGesture)
    }

    fileprivate func credentials(isProxy: Bool) -> (username: String, password: String)? {
        // Only the proxy's own challenge gets the stored login; a site asking for one never sees it.
        guard isProxy else { return nil }
        return proxyCredentials?()
    }

    fileprivate func devToolsEvent(_ method: String, paramsJSON: String) {
        cdp.handle(method, paramsJSON: paramsJSON)
    }

    fileprivate func devToolsDetached() {
        pendingStorageScriptID = nil
        deviceScriptIDs = [:]
        cdp.reset()
    }
}

/// Answers CEF's delegate calls for one tab. A separate NSObject because Tab is an @Observable Swift class.
/// CEFBridge calls every delegate method on the main thread.
private final class TabDelegate: NSObject, AWBrowserViewDelegate {
    weak var tab: Tab?

    init(tab: Tab) {
        self.tab = tab
    }

    private func onTab<T: Sendable>(_ body: @MainActor (Tab) -> T?) -> T? {
        MainActor.assumeIsolated {
            guard let tab else { return nil }
            return body(tab)
        }
    }

    func browserViewDidAttach(_ view: AWBrowserView) {
        _ = onTab { $0.didAttach() }
    }

    func browserViewWillClose(_ view: AWBrowserView) {
        _ = onTab { $0.willClose() }
    }

    func browserView(_ view: AWBrowserView, createPopupViewForURL targetURL: String, userGesture: Bool) -> AWBrowserView? {
        onTab { $0.popup(url: targetURL, userGesture: userGesture) }
    }

    func browserView(_ view: AWBrowserView, loadingStateDidChange isLoading: Bool, canGoBack: Bool, canGoForward: Bool) {
        _ = onTab { $0.loadingStateChanged(isLoading: isLoading, canGoBack: canGoBack, canGoForward: canGoForward) }
    }

    func browserView(_ view: AWBrowserView, didFailLoadingURL url: String, errorCode: Int, errorText: String) {
        _ = onTab { $0.failed(code: errorCode, text: errorText) }
    }

    func browserView(_ view: AWBrowserView, didChangeTitle title: String) {
        _ = onTab { $0.titleChanged(title) }
    }

    func browserView(_ view: AWBrowserView, didChangeURL url: String) {
        _ = onTab { $0.urlChanged(url) }
    }

    func browserView(_ view: AWBrowserView, didStartLoadingURL url: String) {
        _ = onTab { $0.didStartLoadingURL(url) }
    }

    func browserView(_ view: AWBrowserView, didFinishLoadingURL url: String, httpStatusCode statusCode: Int) {
        _ = onTab { $0.didFinishLoadingURL(url, status: statusCode) }
    }

    func browserView(_ view: AWBrowserView, didReceiveDevToolsEvent method: String, paramsJSON: String) {
        _ = onTab { $0.devToolsEvent(method, paramsJSON: paramsJSON) }
    }

    func browserViewDidDetachDevTools(_ view: AWBrowserView) {
        _ = onTab { $0.devToolsDetached() }
    }

    func browserView(_ view: AWBrowserView, didUpdateFindCount count: Int, activeMatchOrdinal: Int, finalUpdate: Bool) {
        _ = onTab { $0.findUpdated(count: count, active: activeMatchOrdinal) }
    }

    func browserView(_ view: AWBrowserView, handleJSDialogOf type: AWJSDialogType, originURL: String, message: String,
                     defaultPrompt: String, completion: @escaping AWJSDialogCompletion) -> Bool {
        // Without a tab, CEFBridge dismisses it; no native dialog ever shows.
        onTab { $0.openDialog(type: type, message: message, defaultPrompt: defaultPrompt, completion: completion) } ?? false
    }

    func browserView(_ view: AWBrowserView, handleFileDialogMode mode: Int, title: String, acceptFilters filters: [String],
                     completion: @escaping AWFileDialogCompletion) -> Bool {
        onTab { $0.fileChooser(completion: completion) } ?? false
    }

    func browserView(_ view: AWBrowserView, destinationPathForDownloadID downloadID: UInt32, url: String, suggestedName: String,
                     mimeType: String, totalBytes: Int64) -> String? {
        onTab { $0.downloadDestination(id: downloadID, url: url, suggestedName: suggestedName) }
    }

    func browserView(_ view: AWBrowserView, downloadDidUpdate downloadID: UInt32, fullPath: String, receivedBytes: Int64,
                     totalBytes: Int64, isComplete: Bool, isCanceled: Bool) {
        _ = onTab { $0.downloadUpdated(id: downloadID, path: fullPath, bytes: receivedBytes, complete: isComplete, canceled: isCanceled) }
    }

    func browserView(_ view: AWBrowserView, handleAuthForHost host: String, port: Int, realm: String, scheme: String,
                     isProxy: Bool, completion: @escaping AWAuthCompletion) -> Bool {
        // Returning false cancels the challenge; no native sheet ever opens.
        guard let login = onTab({ $0.credentials(isProxy: isProxy) }) else { return false }
        completion(login.username, login.password)
        return true
    }
}

/// One-shot waits on a repeating event: each waiter gets the next value fired, or nil when its timeout runs out
/// first. Every continuation resumes exactly once, so a closed tab never leaks a waiting command.
@MainActor
final class Signal<Value> {
    private var waiters: [Int: (continuation: CheckedContinuation<Value?, Never>, timer: Task<Void, Never>)] = [:]
    private var nextID = 0

    func wait(timeout: Duration) async -> Value? {
        let id = nextID
        nextID += 1
        return await withCheckedContinuation { continuation in
            let timer = Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                self?.resume(id, with: nil)
            }
            waiters[id] = (continuation, timer)
        }
    }

    func fire(_ value: Value) {
        let all = waiters
        waiters.removeAll()
        for (_, waiter) in all {
            waiter.timer.cancel()
            waiter.continuation.resume(returning: value)
        }
    }

    private func resume(_ id: Int, with value: Value?) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.continuation.resume(returning: value)
    }
}
