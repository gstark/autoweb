import AppKit
import AutowebCore
import CEFBridge

/// What a tab calls back into: Browser, which owns the workspaces, the window and the stores.
@MainActor
protocol TabHost: AnyObject {
    /// The URL or title changed, so `workspaces.json` needs saving.
    func tabDidChange(_ tab: Tab)
    /// The page called the clipboard binding.
    func tab(_ tab: Tab, clipboardCall params: JSONObject)
    /// The tab closed, whether autoweb asked or the page closed itself.
    func tabDidClose(_ tab: Tab)
    /// The tab's browser went away but the tab stays, unloaded.
    func tabDidUnload(_ tab: Tab)
    /// A load finished, or the URL changed without one.
    func tabDidSettle(_ tab: Tab)
    /// A DevTools session started, before the page's first navigation in it.
    func tabDidStartCDP(_ tab: Tab) async
    /// The page asked for a popup; nil refuses it.
    func tab(_ tab: Tab, createPopupForURL url: String, userGesture: Bool) -> AWBrowserView?
    /// The stored login for the profile's proxy, when the proxy asks for one.
    func proxyCredentials(for tab: Tab) -> (username: String, password: String)?
    /// The proxy the tab's requests go through, for requests autoweb makes on the tab's behalf.
    /// Returns nil when config.json or a proxy entry is unreadable so requests fail closed.
    func fetchProxyPolicy(for tab: Tab) -> FetchProxyPolicy?
}

/// The state of a tab that exists only while it has a browser. `Tab.unload()` and `Tab.finishClose()` drop the whole
/// session, so a reloaded tab never inherits a console, a network log, a dialog or input state from its last life.
@MainActor
final class TabSession {
    let view: AWBrowserView
    let cdp = CDP()
    /// AWBrowserView holds its delegate weakly, so the session keeps it alive.
    private var delegate: (NSObject & AWBrowserViewDelegate)?
    /// Page.setWebLifecycleState froze the page while it was hidden and idle.
    var isFrozen = false
    /// The tab's DevTools target id, which is its main frame's id, once Browser.targetID(of:) has asked.
    var targetID: String?
    /// The highest ref any frame of this tab handed out. Every frame starts counting above it, so refs never collide.
    var refSeed = 0
    /// Refs that live in a frame the page's own scripts cannot reach (a cross-origin iframe), and that frame.
    /// Bounded with FIFO eviction so recent refs remain valid instead of clearing every ref at once.
    private(set) var frameRefs: [String: FrameHandle] = [:]
    private var frameRefOrder: [String] = []
    private var frameRefHead = 0
    static let maxFrameRefs = 20_000
    /// The last snapshot of each target ("" is the whole page), for `snapshot --diff`.
    var snapshots: [String: (doc: String, tree: String)] = [:]
    /// The agent's pointer in viewport coordinates; nil until the first move, which comes in from an edge.
    var pointer: CGPoint?
    var motion = Motion()
    /// Mouse buttons and modifier keys the agent holds down (mouse down, key down), as CDP's bit masks.
    var heldButtons = 0
    var heldModifiers = 0
    /// The JavaScript dialog the page waits on, until `dialog accept` or `dialog dismiss`.
    var dialog: PendingDialog?
    /// Files for the page's next file chooser (`upload` on a button that opens one).
    var uploadFiles: [String]?
    var consoleMessages = CappedLog<ConsoleEntry>(capacity: 1000)
    var unreadConsoleErrors = 0
    var networkRequests = CappedLog<NetworkEntry>(capacity: 2000)
    var networkByCDPID: [String: Int] = [:]
    var networkTicketByID: [Int: Int] = [:]
    var nextNetworkID = 1
    var emulation = ViewportEmulation()
    /// Requests the workspace's ad blocking failed in this tab.
    var blockedAdCount = 0
    /// The demo video recording of this tab (`video start`), until `video stop`.
    var recorder: VideoRecorder?
    /// The file `recorder` writes, for `video status`.
    var recordingPath: String?
    /// The pending probe after a load or an in-page move; a newer one replaces it, and a new load drops it.
    var loginProbe: Task<Void, Never>?
    /// The address an agent command asked for and the one the tab ended on, while the tab stays on that page. A later
    /// probe of the same page keeps the redirect in its verdict.
    var loginRequestedURL: (requested: String, finalURL: String)?
    /// The main frame's HTTP status from its last finished load; nil before one or after a load starts.
    var httpStatus: Int?
    /// Called on the native find bar's result: the number of matches and the active one (1-based).
    var onFindResult: ((Int, Int) -> Void)?
    /// What the attach starts: the core domains, then the pending localStorage script. Commands wait for it first.
    private var bootstrap: Task<Void, Never>?
    private weak var tab: Tab?

    /// The `cdp.scripts` name of the one-shot sessionStorage restore of a reloaded tab, until the first load after it
    /// ends.
    static let sessionRestoreScript = "session-restore"

    init(view: AWBrowserView, delegate: NSObject & AWBrowserViewDelegate, tab: Tab) {
        self.view = view
        self.delegate = delegate
        view.delegate = delegate
        view.isAudioMuted = tab.isMuted
        self.tab = tab
        cdp.view = view
        cdp.fetch.pageURL = { [weak tab] in tab?.url }
        cdp.fetch.onAdBlocked = { [weak self] (_: String) in self?.blockedAdCount += 1 }
        cdp.fetch.proxyPolicy = { [weak tab] () -> FetchProxyPolicy? in
            guard let tab else { return nil }
            return tab.host?.fetchProxyPolicy(for: tab)
        }
        cdp.onStarted = { [weak tab] in
            guard let tab else { return }
            await tab.host?.tabDidStartCDP(tab)
        }
        cdp.onEvent = { [weak self, weak tab] method, params, session in
            guard let self else { return }
            if method == "Runtime.consoleAPICalled" || method == "Runtime.exceptionThrown" {
                self.recordConsole(method, params)
            } else if session.isEmpty && method.hasPrefix("Network.") {
                self.recordNetwork(method, params)
            } else if session.isEmpty && method == "Runtime.bindingCalled", let tab {
                tab.host?.tab(tab, clipboardCall: params)
            }
        }
    }

    /// The browser attached: turns on the core domains and installs the pending localStorage script, once. A newer
    /// attach replaces the one before.
    func beginBootstrap() {
        bootstrap?.cancel()
        bootstrap = Task { @MainActor [weak self] in
            guard let self, (try? await self.cdp.start()) != nil, !Task.isCancelled else { return }
            await self.tab?.syncPendingStorageScript()
        }
    }

    /// Waits for the attach's bootstrap, so a command never races it, then makes sure the core domains are on.
    func ensureBootstrapped() async throws {
        await bootstrap?.value
        try await cdp.start()
    }

    /// Removes the one-shot sessionStorage restore once the first load after it ended. Left in, it would run on every
    /// later document of the origin and bring back what a logout or the page itself cleared. A dialog that still holds
    /// the page fails the call, and the script stays for `Tab.answerDialog` to try again.
    func removeSessionRestoreScript() async {
        await cdp.scripts.remove(key: Self.sessionRestoreScript)
    }

    /// Records a ref's owning cross-origin frame, evicting only the oldest entries past `maxFrameRefs`.
    func recordFrameRef(_ ref: String, in frame: FrameHandle) {
        if frameRefs[ref] == nil {
            frameRefOrder.append(ref)
        }
        frameRefs[ref] = frame
        while frameRefs.count > Self.maxFrameRefs, frameRefHead < frameRefOrder.count {
            let oldest = frameRefOrder[frameRefHead]
            frameRefHead += 1
            frameRefs.removeValue(forKey: oldest)
        }
        if frameRefHead > 4096 && frameRefHead * 2 >= frameRefOrder.count {
            frameRefOrder.removeFirst(frameRefHead)
            frameRefHead = 0
        }
    }

    func removeFrameRef(_ ref: String) {
        frameRefs.removeValue(forKey: ref)
    }

    func pruneFrameRefs(keeping liveFrames: Set<FrameHandle>) {
        guard !frameRefs.isEmpty else { return }
        frameRefs = frameRefs.filter { liveFrames.contains($0.value) }
        if frameRefs.isEmpty {
            frameRefOrder.removeAll()
            frameRefHead = 0
        }
    }

    /// Drops the probe of the page the tab leaves and its redirect context.
    func forgetLoginProbe() {
        loginProbe?.cancel()
        loginProbe = nil
        loginRequestedURL = nil
    }

    /// Ends the browser and everything that waits on it. `closing` accepts an open beforeunload, so the close it asked
    /// about goes on; an unload dismisses every dialog.
    func teardown(reason: String, closing: Bool) {
        bootstrap?.cancel()
        bootstrap = nil
        forgetLoginProbe()
        recorder?.cancel()
        recorder = nil
        recordingPath = nil
        // CEF waits on the dialog's callback even while the browser closes.
        dialog?.resolve(accept: closing && dialog?.type == .beforeUnload, text: nil)
        dialog = nil
        cdp.blockedByDialog = false
        view.delegate = nil
        delegate = nil
        cdp.reset(reason)
        cdp.view = nil
        // CEFBridge keeps the view until CEF finishes the close, or creates the browser and closes it then. After CEF's
        // own close callback this does nothing.
        view.closeBrowserForce(true)
        view.removeFromSuperview()
    }
}
