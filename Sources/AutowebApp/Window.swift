import AppKit
import AutowebCore
import SwiftUI

/// Agents drive this window from the background, so nothing it does on their behalf may take the person's focus.
/// A key-and-front request that arrives while another app is active only puts the window on screen behind the rest.
final class NonActivatingWindow: NSWindow {
    override func makeKeyAndOrderFront(_ sender: Any?) {
        guard NSApp.isActive else {
            if !isVisible { orderBack(sender) }
            return
        }
        super.makeKeyAndOrderFront(sender)
    }

    /// Agents and people type URLs, code and passwords here: a smart quote or an autocorrected word breaks them.
    override func fieldEditor(_ createFlag: Bool, for object: Any?) -> NSText? {
        let editor = super.fieldEditor(createFlag, for: object)
        if let editor = editor as? NSTextView {
            editor.isAutomaticQuoteSubstitutionEnabled = false
            editor.isAutomaticDashSubstitutionEnabled = false
            editor.isAutomaticTextReplacementEnabled = false
            editor.isAutomaticSpellingCorrectionEnabled = false
            editor.isContinuousSpellCheckingEnabled = false
        }
        return editor
    }
}

/// The one window: a sidebar of workspaces and tabs, and a content area where every tab's view sits stacked in the
/// same frame with only the displayed one unhidden. The palette and the ask bar float over the content.
@MainActor
final class MainWindow: NSObject, NSWindowDelegate {
    let window: NonActivatingWindow
    let model: BrowserModel
    /// Shared with Browser: the sidebar's usage line and the Dashboard's pictures.
    let usage: UsageSampler
    let thumbnails: ThumbnailStore
    /// The ⌘F bar over the displayed tab.
    let find = FindBarState()
    /// Over the tabs, bottom to top: the find bar, the ask bar, then the Dashboard or Settings. Each is hidden while it
    /// has nothing to show, so it takes no clicks; the palette goes on top of them all while it is open.
    private var findBarHost: NSView!
    private var askBarHost: NSView!
    private var activityHost: NSView!
    private var modalHost: NSView!
    /// The tab the find bar searched last, so its highlights go even after another tab is shown.
    private weak var findTab: Tab?
    /// Who had the keyboard before ⌘F.
    private var findReturn: NSResponder?
    /// A link opened while another app was active: LaunchServices often activates Autoweb a moment later, and the
    /// window comes forward then. `open -g` never activates Autoweb, so nothing moves.
    private var pendingDeepLinkRaiseDeadline: ContinuousClock.Instant?
    /// Browser adds each tab's AWBrowserView here.
    let tabContainer = NSView()
    /// Set once Browser exists; the sidebar, menus and palette act through it.
    weak var browser: Browser?
    /// The content side: the tabs, then the bars and the palette over them.
    let contentArea = NSView()
    let split = NSSplitViewController()
    var palette: Palette?
    var paletteHost: NSView?
    let paletteField = PaletteField()
    /// Who had the keyboard before the palette opened.
    var paletteReturn: NSResponder?
    /// nonisolated(unsafe) so deinit, which is not on the main actor, can remove it.
    nonisolated(unsafe) private var keyMonitor: Any?
    /// The person's 1Password picker while it is open.
    var onePasswordPanel: OnePasswordPickerPanel?
    private let frameKey: String
    /// Beside the frame, per root, so a test root never changes the person's own theme or chrome size.
    private let themeKey: String
    private let chromeScaleKey: String
    /// The appearance values in UserDefaults; written only when the person changes them, so a test leaves no key behind.
    private var persistedTheme: SettingsTheme
    private var persistedChromeScale: Double
    private var sidebarItem: NSSplitViewItem?
    /// The Dock badge and the notifications for workspaces waiting on `autoweb ask`.
    private var askNotifications: AskNotifications?

    static let defaultSize = NSSize(width: 1280, height: 820)

    /// `frameKey` names the UserDefaults entry for the window frame. It differs per root, so a test root never moves
    /// the person's own window.
    init(model: BrowserModel, usage: UsageSampler, thumbnails: ThumbnailStore, frameKey: String) {
        self.model = model
        self.usage = usage
        self.thumbnails = thumbnails
        self.frameKey = frameKey
        let keyPrefix = frameKey.hasSuffix(".windowFrame")
            ? String(frameKey.dropLast(".windowFrame".count)) : frameKey
        themeKey = keyPrefix + ".theme"
        chromeScaleKey = keyPrefix + ".chromeScale"
        if let saved = UserDefaults.standard.string(forKey: themeKey).flatMap(SettingsTheme.init(rawValue:)) {
            model.appearance.theme = saved
        }
        if let savedScale = UserDefaults.standard.object(forKey: chromeScaleKey) as? Double {
            model.appearance.chromeScale = SettingsAppearance.clampedChromeScale(savedScale)
        }
        persistedTheme = model.appearance.theme
        persistedChromeScale = model.appearance.chromeScale
        window = NonActivatingWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        super.init()

        let placeholder = NSHostingView(rootView: EmptyTabView())
        placeholder.frame = tabContainer.bounds
        placeholder.autoresizingMask = [.width, .height]
        tabContainer.addSubview(placeholder)
        // Opaque, so a page resized smaller never shows the window's material behind it.
        tabContainer.wantsLayer = true
        tabContainer.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        tabContainer.translatesAutoresizingMaskIntoConstraints = false
        contentArea.addSubview(tabContainer)
        NSLayoutConstraint.activate([
            // To the window's top edge: the title bar over the page is see-through.
            tabContainer.topAnchor.constraint(equalTo: contentArea.topAnchor),
            tabContainer.bottomAnchor.constraint(equalTo: contentArea.bottomAnchor),
            tabContainer.leadingAnchor.constraint(equalTo: contentArea.leadingAnchor),
            tabContainer.trailingAnchor.constraint(equalTo: contentArea.trailingAnchor),
        ])
        findBarHost = installFindBar()
        askBarHost = installAskBar()
        activityHost = installActivityDrawer()
        modalHost = installModal()

        let sidebarHost = NSHostingController(rootView: SidebarView(model: model, window: self))
        // The sidebar reaches the window's top edge, so its buttons sit beside the traffic lights.
        sidebarHost.safeAreaRegions = []
        // The person's drag sets its width, never its text.
        sidebarHost.sizingOptions = []
        let sidebar = NSSplitViewItem(sidebarWithViewController: sidebarHost)
        sidebar.minimumThickness = max(180, (180 * model.appearance.chromeScale).rounded())
        sidebar.maximumThickness = max(360, (360 * model.appearance.chromeScale).rounded())
        sidebar.canCollapse = true
        self.sidebarItem = sidebar
        let content = NSViewController()
        content.view = contentArea
        split.addSplitViewItem(sidebar)
        split.addSplitViewItem(NSSplitViewItem(viewController: content))

        window.contentViewController = split
        window.title = "Autoweb"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        // Swift holds the window; AppKit must not release it a second time on close.
        window.isReleasedWhenClosed = false
        // Workspaces belong to the agents; AppKit's restore would reopen a quit test instance's window.
        window.isRestorable = false
        window.setContentSize(Self.defaultSize)
        split.splitView.setPosition(230, ofDividerAt: 0)
        window.center()
        if let saved = UserDefaults.standard.string(forKey: frameKey).map(NSRectFromString),
           saved.width >= 400, saved.height >= 300,
           NSScreen.screens.contains(where: { $0.visibleFrame.intersects(saved) }) {
            window.setFrame(saved, display: false)
        }
        // Nothing takes the keyboard when the window first shows; AppKit would pick a view of its own.
        window.initialFirstResponder = tabContainer
        // After the frame is set, so the first layout does not count as the person's move.
        window.delegate = self
        NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged(_:)),
                                               name: NSWindow.didChangeOcclusionStateNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(appBecameActive(_:)),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged, .leftMouseDown, .otherMouseDown]) { [weak self] event in
            // Local monitors run on the main thread.
            nonisolated(unsafe) let seen = event
            let handled = MainActor.assumeIsolated { self?.handleKey(seen) ?? false }
            return handled ? nil : event
        }
        trackUIState()
        askNotifications = AskNotifications(model: model, window: self)
    }

    deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        NotificationCenter.default.removeObserver(self)
    }

    /// For a launch or an agent's `show`: on screen behind every other window, never key, never activating.
    func showQuietly() {
        if !window.isVisible { window.orderBack(nil) }
        updateVisibility()
    }

    /// CPU sampling and tab pictures run only while some of the window can be seen: not hidden, minimized or covered.
    func updateVisibility() {
        let visible = window.isVisiblyOnScreen
        usage.setVisible(visible)
        thumbnails.setVisible(visible)
    }

    @objc private func visibilityChanged(_ notification: Notification) { updateVisibility() }

    @objc private func appBecameActive(_ notification: Notification) {
        guard let deadline = pendingDeepLinkRaiseDeadline else { return }
        pendingDeepLinkRaiseDeadline = nil
        if ContinuousClock.now <= deadline { showForPerson(nil) }
    }

    /// The person's own Show Browser or Dock click. Only while Autoweb is already the active app does the window come
    /// forward; otherwise it stays behind, as for an agent.
    @objc func showForPerson(_ sender: Any?) {
        if window.isMiniaturized, NSApp.isActive { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: NSWindowDelegate

    /// The close button hides the window: agents keep working, and `show` or the Dock brings it back.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        closePalette(restore: false)
        sender.orderOut(nil)
        updateVisibility()
        return false
    }

    func windowDidMiniaturize(_ notification: Notification) { updateVisibility() }
    func windowDidDeminiaturize(_ notification: Notification) { updateVisibility() }

    func windowDidMove(_ notification: Notification) { saveFrame() }
    func windowDidResize(_ notification: Notification) { saveFrame() }
    /// The person switched away: a held ⌃⇥ is let go there, so nothing is picked.
    func windowDidResignKey(_ notification: Notification) { closePalette(restore: false) }

    private func saveFrame() {
        UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: frameKey)
    }

    /// `autoweb.root.<path>.windowFrame`, the path with every character outside [A-Za-z0-9] as `_`.
    static func frameKey(root: URL) -> String {
        let path = String(root.path.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "_" })
        return "autoweb.root.\(path).windowFrame"
    }

    // MARK: Person actions, from the menus, the sidebar and the palette

    var displayedTab: Tab? { model.displayedTab }

    /// The tab shown under no Dashboard or Settings: the one the person's page actions apply to.
    private var actionTab: Tab? { model.hasModal ? nil : displayedTab }

    @objc func goBack(_ sender: Any?) { if let tab = actionTab { browser?.personGoBack(tab) } }
    @objc func goForward(_ sender: Any?) { if let tab = actionTab { browser?.personGoForward(tab) } }
    @objc func reloadPage(_ sender: Any?) { if let tab = actionTab { browser?.personReload(tab) } }
    @objc func openLocation(_ sender: Any?) { openAddressPalette(newTab: false) }
    @objc func newTab(_ sender: Any?) { openAddressPalette(newTab: true) }
    @objc func toggleSidebar(_ sender: Any?) { split.toggleSidebar(sender) }

    /// ⌘W closes a sheet or other window in front first, as in any Mac app.
    @objc func closeTab(_ sender: Any?) {
        // A sheet's close button would only order it out and leave the window waiting on it.
        if let sheet = window.attachedSheet, NSApp.keyWindow === sheet {
            window.endSheet(sheet)
            return
        }
        if let front = NSApp.keyWindow, front !== window {
            front.performClose(sender)
            return
        }
        closePalette(restore: false)
        if let tab = displayedTab { browser?.personClose(tab) }
    }

    func show(_ id: Int) {
        closePalette(restore: false)
        closeFind(restoreResponder: false)
        model.modal = .none
        browser?.personShow(id)
    }

    /// Every tab in sidebar order.
    var tabOrder: [Int] { model.allTabs.map(\.id) }

    /// ⌘1…⌘8 show that tab in sidebar order and ⌘9 the last, as in Safari; the menu item's tag is the number.
    @objc func showTabNumber(_ sender: NSMenuItem) {
        let tabs = tabOrder
        guard let id = sender.tag == 9 ? tabs.last : tabs.dropFirst(sender.tag - 1).first else { return }
        show(id)
    }

    @objc func showNextTab(_ sender: Any?) { stepTab(1) }
    @objc func showPreviousTab(_ sender: Any?) { stepTab(-1) }

    private func stepTab(_ step: Int) {
        let tabs = tabOrder
        guard !tabs.isEmpty else { return }
        let index = tabs.firstIndex { $0 == model.displayedTabID }.map { ($0 + step + tabs.count) % tabs.count } ?? 0
        show(tabs[index])
    }

    @objc func newWorkspace(_ sender: Any?) {
        guard window.attachedSheet == nil else { return }
        let sheet = NonActivatingWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 180),
                                        styleMask: [.titled, .closable], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        sheet.appearance = model.appearance.theme.nsAppearance
        sheet.contentView = NSHostingView(rootView: NewWorkspaceForm(
            name: model.nextWorkspaceName(),
            create: { [weak self, weak sheet] name, profile in
                guard let self, let browser = self.browser else { return "Autoweb is not ready yet" }
                do {
                    try browser.personNewWorkspace(name: name, profile: profile)
                } catch {
                    return "\(error)"
                }
                if let sheet { self.window.endSheet(sheet) }
                return nil
            },
            cancel: { [weak self, weak sheet] in
                guard let self, let sheet else { return }
                self.window.endSheet(sheet)
            }))
        window.beginSheet(sheet)
    }
}

// MARK: - Dashboard, Settings, find, zoom and links

extension NSWindow {
    /// Some of the window can be seen: not hidden, minimized or covered.
    var isVisiblyOnScreen: Bool { isVisible && !isMiniaturized && occlusionState.contains(.visible) }
}

extension MainWindow {
    /// Pinned to the top right, sized by its SwiftUI content.
    fileprivate func installFindBar() -> NSView {
        let host = NSHostingView(rootView: FindBarHost(window: self))
        host.sizingOptions = [.intrinsicContentSize]
        host.translatesAutoresizingMaskIntoConstraints = false
        host.isHidden = true
        contentArea.addSubview(host)
        NSLayoutConstraint.activate([
            host.topAnchor.constraint(equalTo: contentArea.topAnchor, constant: 44),
            host.trailingAnchor.constraint(equalTo: contentArea.trailingAnchor, constant: -16),
        ])
        return host
    }

    /// Pinned to the bottom right, sized by its SwiftUI content; hidden while closed, so it takes no clicks.
    fileprivate func installActivityDrawer() -> NSView {
        let host = NSHostingView(rootView: ActivityDrawerHost(window: self))
        host.sizingOptions = [.intrinsicContentSize]
        host.translatesAutoresizingMaskIntoConstraints = false
        host.isHidden = true
        contentArea.addSubview(host)
        NSLayoutConstraint.activate([
            host.bottomAnchor.constraint(equalTo: contentArea.bottomAnchor, constant: -12),
            host.trailingAnchor.constraint(equalTo: contentArea.trailingAnchor, constant: -12),
        ])
        return host
    }

    /// The Dashboard or Settings over the whole content area, the title bar's band included, so no strip of the live
    /// page shows above it. The panels inset their own controls below that band, which drags the window.
    fileprivate func installModal() -> NSView {
        let host = NSHostingView(rootView: ModalPanel(model: model, window: self))
        host.safeAreaRegions = []
        // The constraints size it; its content, empty while closed, must never size the window.
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        host.isHidden = true
        contentArea.addSubview(host)
        NSLayoutConstraint.activate([
            host.topAnchor.constraint(equalTo: contentArea.topAnchor),
            host.bottomAnchor.constraint(equalTo: contentArea.bottomAnchor),
            host.leadingAnchor.constraint(equalTo: contentArea.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: contentArea.trailingAnchor),
        ])
        return host
    }

    /// Shows and hides the hosts as the model changes, closes a find bar whose tab is gone from view, and applies the
    /// theme. A hidden NSHostingView takes no clicks, so a bar with nothing to show never blocks the page.
    fileprivate func trackUIState() {
        let findIsStale = withObservationTracking {
            modalHost.isHidden = !model.hasModal
            findBarHost.isHidden = !find.isOpen || model.hasModal
            askBarHost.isHidden = model.hasModal || model.displayedTab?.askMessage == nil
            activityHost.isHidden = !model.isActivityOpen || model.hasModal
            applyAppearance(model.appearance)
            // An agent's display, a closed tab or `autoweb dashboard` moved the page out from under the bar.
            return find.isOpen && (model.hasModal || model.displayedTabID == nil || findTab?.id != model.displayedTabID)
        } onChange: { [weak self] in
            Task { @MainActor in self?.trackUIState() }
        }
        // After tracking, so closing the bar is a change the next round sees.
        if findIsStale { closeFind(restoreResponder: false) }
    }

    private func applyAppearance(_ appearance: SettingsAppearance) {
        let theme = appearance.theme
        if theme != persistedTheme {
            persistedTheme = theme
            if theme == .system {
                UserDefaults.standard.removeObject(forKey: themeKey)
            } else {
                UserDefaults.standard.set(theme.rawValue, forKey: themeKey)
            }
        }
        let scale = SettingsAppearance.clampedChromeScale(appearance.chromeScale)
        if abs(scale - persistedChromeScale) > 0.001 {
            persistedChromeScale = scale
            if abs(scale - 1.0) <= 0.001 {
                UserDefaults.standard.removeObject(forKey: chromeScaleKey)
            } else {
                UserDefaults.standard.set(scale, forKey: chromeScaleKey)
            }
        }
        if let sidebarItem {
            let minW = max(180, (180 * scale).rounded())
            let maxW = max(360, (360 * scale).rounded())
            if sidebarItem.minimumThickness != minW { sidebarItem.minimumThickness = minW }
            if sidebarItem.maximumThickness != maxW { sidebarItem.maximumThickness = maxW }
        }
        window.appearance = theme.nsAppearance
        window.attachedSheet?.appearance = theme.nsAppearance
        onePasswordPanel?.appearance = theme.nsAppearance
    }

    // MARK: Dashboard

    @objc func toggleDashboard(_ sender: Any?) {
        closePalette(restore: false)
        if model.isDashboardOpen {
            model.modal = .none
        } else {
            closeFind(restoreResponder: false)
            model.modal = .dashboard
        }
        browser?.refreshStaleThumbnails()
    }

    // MARK: Activity

    /// Shows or hides the activity drawer. The person's toggle only: it never moves or activates the window.
    @objc func toggleActivity(_ sender: Any?) {
        model.isActivityOpen.toggle()
    }

    // MARK: Settings

    @objc func showSettings(_ sender: Any?) { openSettings(model.activeSettingsSection) }

    func openSettings(_ section: SettingsSection) {
        closePalette(restore: false)
        closeFind(restoreResponder: false)
        model.modal = .settings(section)
    }

    /// Sets or clears one global config value. false, with a beep, when the value does not parse; the row then shows
    /// the old value again.
    func setGlobalConfig(_ key: ConfigKey, _ raw: String?) -> Bool {
        do {
            guard let browser else { throw Failure("Autoweb is not ready yet") }
            try browser.setGlobalConfigFromUI(key, rawValue: raw)
            return true
        } catch {
            NSSound.beep()
            return false
        }
    }

    func removeExtension(_ id: String) {
        do {
            guard let browser else { throw Failure("Autoweb is not ready yet") }
            try browser.removeExtensionFromUI(id)
        } catch {
            NSSound.beep()
        }
    }

    /// Browser takes the passkey out of the open tabs too, and the list redraws as soon as the file changes.
    func deletePasskey(_ id: String, profile: String) {
        guard let browser else { return NSSound.beep() }
        Task {
            do { try await browser.deletePasskey(id: id, profile: profile) } catch { NSSound.beep() }
        }
    }

    // MARK: Find

    /// ⌘F: opens the bar and puts the keyboard in its field. Only the person sends it, so the window is already key.
    @objc func showFind(_ sender: Any?) {
        guard !model.hasModal, let tab = displayedTab else { return }
        if !find.isOpen { findReturn = window.firstResponder }
        findTab = tab
        find.isOpen = true
        find.focusRequest += 1
    }

    @objc func findNext(_ sender: Any?) { search(step: 1) }
    @objc func findPrevious(_ sender: Any?) { search(step: -1) }

    /// Clears the highlights wherever the bar searched. `restoreResponder` gives the keyboard back to where it was
    /// before ⌘F, but only while the person is in this window: a close an agent caused must never move focus.
    func closeFind(restoreResponder: Bool = true) {
        if let tab = findTab { Self.stopFinding(in: tab) }
        if let tab = displayedTab, tab !== findTab { Self.stopFinding(in: tab) }
        findTab = nil
        let wasOpen = find.isOpen
        find.isOpen = false
        findBarHost.isHidden = true
        find.activeMatch = 0
        find.totalMatches = 0
        let back = findReturn
        findReturn = nil
        guard wasOpen, restoreResponder, NSApp.isActive, window.isKeyWindow else { return }
        if let view = back as? NSView, view.window === window, !view.isHiddenOrHasHiddenAncestor, !(view is NSText) {
            window.makeFirstResponder(view)
        } else if let view = (back as? NSText)?.delegate as? NSView, view.window === window, !view.isHiddenOrHasHiddenAncestor {
            // A field's editor: the field itself takes the keyboard back.
            window.makeFirstResponder(view)
        } else {
            window.makeFirstResponder(tabContainer)
        }
    }

    private static func stopFinding(in tab: Tab) {
        tab.view?.stopFindingClearSelection(true)
        tab.session?.onFindResult = nil
    }

    /// Chromium's own find: it highlights every match, scrolls to the active one and reports the counts through
    /// `didUpdateFindCount`. `step` 0 searches anew; 1 and -1 move to the next or previous match.
    func search(step: Int) {
        guard find.isOpen, !model.hasModal, let tab = displayedTab, let session = tab.session else { return }
        if findTab !== tab {
            if let old = findTab { Self.stopFinding(in: old) }
            findTab = tab
        }
        let view = session.view
        let query = find.query
        guard !query.isEmpty else {
            view.stopFindingClearSelection(true)
            find.activeMatch = 0
            find.totalMatches = 0
            return
        }
        session.onFindResult = { [weak self] count, active in
            guard let self, self.find.query == query else { return }
            self.find.totalMatches = count
            self.find.activeMatch = count == 0 ? 0 : active
        }
        view.findText(query, forward: step >= 0, matchCase: false, findNext: step != 0)
    }

    // MARK: Zoom

    @objc func zoomIn(_ sender: Any?) { zoom(by: 1) }
    @objc func zoomOut(_ sender: Any?) { zoom(by: -1) }
    @objc func actualSize(_ sender: Any?) { zoom(by: 0) }

    /// With the Dashboard open, larger tiles are fewer columns. On a tab, Chromium's own zoom, which stays as the tab
    /// moves to other pages.
    private func zoom(by step: Int) {
        if model.isDashboardOpen {
            let current = model.dashboardColumns == 0 ? 3 : model.dashboardColumns
            model.dashboardColumns = step == 0 ? 0 : min(6, max(1, current - step))
            return
        }
        if let tab = actionTab { browser?.personZoom(tab, by: step) }
    }

    // MARK: DevTools

    @objc func toggleDevTools(_ sender: Any?) { if let tab = actionTab { toggleDevTools(for: tab) } }

    /// Chrome's DevTools window for a loaded tab. An unloaded tab has no page to inspect, so this does nothing.
    func toggleDevTools(for tab: Tab) {
        guard let view = tab.view, view.isAttached else { return }
        if view.hasDevTools { view.closeDevTools() } else { view.showDevTools() }
    }

    // MARK: Mouse

    /// The side buttons: 3 goes back and 4 forward, as in Safari and Chrome. true when the click was used.
    func handleSideButton(_ event: NSEvent) -> Bool {
        guard event.window === window, !model.hasModal else { return false }
        switch event.buttonNumber {
        case 3: goBack(nil)
        case 4: goForward(nil)
        default: return false
        }
        return true
    }

    // MARK: Links

    /// An `autoweb://` link or a web page another app handed over. The person opened it, so the window comes
    /// forward if Autoweb is the active app now or becomes it within two seconds (LaunchServices activates it a
    /// moment after handing the link over). Autoweb never activates itself.
    func open(_ link: DeepLink) {
        switch link {
        case .tab(let id):
            guard model.tab(id: id) != nil else { return }
            show(id)
        case .settings(let section):
            openSettings(section)
        case .web(let url):
            closePalette(restore: false)
            closeFind(restoreResponder: false)
            model.modal = .none
            browser?.personOpenLink(url)
        }
        showForPerson(nil)
        if !NSApp.isActive { pendingDeepLinkRaiseDeadline = ContinuousClock.now + .seconds(2) }
    }
}

/// The Dashboard or Settings, whichever `model.modal` names. Both start below the title bar's 38 pt band.
private struct ModalPanel: View {
    let model: BrowserModel
    let window: MainWindow

    var body: some View {
        let scale = CGFloat(model.appearance.chromeScale)
        switch model.modal {
        case .none:
            EmptyView()
        case .dashboard:
            // Reads the model, the pictures and the usage line, so SwiftUI redraws when any of them changes.
            let tiles = window.browser?.dashboardTiles() ?? []
            let _ = window.thumbnails.images.count
            DashboardView(
                tiles: tiles,
                columns: Binding(get: { model.dashboardColumns }, set: { model.dashboardColumns = $0 }),
                usageLine: window.usage.summary,
                onSelect: { window.show($0) },
                onClose: { id in if let tab = model.tab(id: id) { window.browser?.personClose(tab) } },
                onToggleMute: { window.browser?.personToggleMute($0) },
                onDismiss: { model.modal = .none },
                topInset: 38)
            .environment(\.chromeScale, scale)
        case .settings(let section):
            // Bumped by every config, extension or passkey change, the CLI's included, so the lists read them again.
            let _ = model.settingsRevision
            SettingsView(
                section: Binding(get: { section }, set: { model.modal = .settings($0) }),
                appearance: Binding(get: { model.appearance }, set: { model.appearance = $0 }),
                state: window.browser?.settingsState() ?? SettingsState(),
                onSetConfig: { window.setGlobalConfig($0, $1) },
                onRemoveExtension: { window.removeExtension($0) },
                onDeletePasskey: { window.deletePasskey($0, profile: $1) },
                onClose: { model.modal = .none },
                topInset: 38)
            .environment(\.chromeScale, scale)
        }
    }
}

private struct ActivityDrawerHost: View {
    let window: MainWindow

    var body: some View {
        let model = window.model
        if model.isActivityOpen {
            ActivityDrawerView(model: model) { model.isActivityOpen = false }
                .environment(\.chromeScale, CGFloat(model.appearance.chromeScale))
        }
    }
}

private struct FindBarHost: View {
    let window: MainWindow

    var body: some View {
        let find = window.find
        if find.isOpen {
            FindBar(state: find, onNext: { window.search(step: 1) }, onPrevious: { window.search(step: -1) },
                    onClose: { window.closeFind() })
                .environment(\.chromeScale, CGFloat(window.model.appearance.chromeScale))
                .onChange(of: find.query) { window.search(step: 0) }
                .padding(4)
        }
    }
}

/// Under every tab: what shows while no tab is displayed.
private struct EmptyTabView: View {
    var body: some View {
        VStack(spacing: 8) {
            Text("No tabs yet").font(.title3).foregroundStyle(.secondary)
            Text("Agents: autoweb -w <workspace> open <url>    You: ⌘T").font(.callout).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
