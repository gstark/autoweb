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
/// same frame with only the displayed one unhidden. The palette and the ask and login bars float over the content.
@MainActor
final class MainWindow: NSObject, NSWindowDelegate {
    let window: NonActivatingWindow
    let model: BrowserModel
    /// Shared with Browser: the sidebar's usage line and the Dashboard's pictures.
    let usage: UsageSampler
    let thumbnails: ThumbnailStore
    /// The ⌘F bar over the displayed tab.
    let find = FindBarState()
    /// The Dashboard, the Settings tab and the find bar, each over the tabs; hidden while closed.
    private var panelHosts: [NSView] = []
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
    private var keyMonitor: Any?
    private let frameKey: String

    static let defaultSize = NSSize(width: 1280, height: 820)

    /// `frameKey` names the UserDefaults entry for the window frame. It differs per root, so a test root never moves
    /// the person's own window.
    init(model: BrowserModel, usage: UsageSampler, thumbnails: ThumbnailStore, frameKey: String) {
        self.model = model
        self.usage = usage
        self.thumbnails = thumbnails
        self.frameKey = frameKey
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
        installInlineBars()
        installPanels()

        let sidebarHost = NSHostingController(rootView: SidebarView(model: model, window: self))
        // The sidebar reaches the window's top edge, so its buttons sit beside the traffic lights.
        sidebarHost.safeAreaRegions = []
        // The person's drag sets its width, never its text.
        sidebarHost.sizingOptions = []
        let sidebar = NSSplitViewItem(sidebarWithViewController: sidebarHost)
        sidebar.minimumThickness = 180
        sidebar.maximumThickness = 360
        sidebar.canCollapse = true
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
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged, .leftMouseDown, .otherMouseDown]) { [weak self] event in
            // Local monitors run on the main thread.
            nonisolated(unsafe) let seen = event
            let handled = MainActor.assumeIsolated { self?.handleKey(seen) ?? false }
            return handled ? nil : event
        }
    }

    /// For a launch or an agent's `show`: on screen behind every other window, never key, never activating.
    func showQuietly() {
        if !window.isVisible { window.orderBack(nil) }
        updateVisibility()
    }

    /// CPU sampling and tab pictures run only while some of the window can be seen: not hidden, minimized or covered.
    func updateVisibility() {
        let visible = window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
        usage.setVisible(visible)
        thumbnails.setVisible(visible)
    }

    @objc private func visibilityChanged(_ notification: Notification) { updateVisibility() }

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

    @objc func goBack(_ sender: Any?) { displayedTab?.view.goBack() }
    @objc func goForward(_ sender: Any?) { displayedTab?.view.goForward() }
    @objc func reloadPage(_ sender: Any?) { displayedTab?.view.reloadIgnoringCache(false) }
    @objc func openLocation(_ sender: Any?) { openAddressPalette(newTab: false) }
    @objc func newTab(_ sender: Any?) { openAddressPalette(newTab: true) }
    @objc func toggleSidebar(_ sender: Any?) { split.toggleSidebar(sender) }

    /// ⌘W closes a sheet or other window in front first, as in any Mac app.
    @objc func closeTab(_ sender: Any?) {
        if let front = NSApp.keyWindow, front !== window {
            front.performClose(sender)
            return
        }
        closePalette(restore: false)
        if let tab = displayedTab { browser?.personClose(tab) }
    }

    func show(_ id: Int) {
        closePalette(restore: false)
        model.dashboardOpen = false
        model.settingsShown = false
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
                                        styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        let taken = Set(model.workspaces.map(\.name))
        let suggested = (1...).lazy.map { "workspace-\($0)" }.first { !taken.contains($0) }!
        sheet.contentView = NSHostingView(rootView: NewWorkspaceForm(
            name: suggested,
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

extension MainWindow {
    /// Each panel's host always sits over the tabs and is hidden while its panel is closed, so it takes no clicks.
    fileprivate func installPanels() {
        let dashboard = NSHostingView(rootView: DashboardPanel(model: model, window: self))
        let settings = NSHostingView(rootView: SettingsPanel(model: model, window: self))
        let findBar = NSHostingView(rootView: FindBarHost(window: self))
        findBar.sizingOptions = [.intrinsicContentSize]
        // The constraints size the panels; their content, empty while closed, must never size the window.
        dashboard.sizingOptions = []
        settings.sizingOptions = []
        for host in [settings, dashboard, findBar] as [NSView] {
            host.translatesAutoresizingMaskIntoConstraints = false
            host.isHidden = true
            contentArea.addSubview(host, positioned: .above, relativeTo: tabContainer)
        }
        for panel in [settings, dashboard] as [NSView] {
            NSLayoutConstraint.activate([
                // Below the see-through title bar, whose band takes clicks for dragging the window.
                panel.topAnchor.constraint(equalTo: contentArea.topAnchor, constant: 38),
                panel.bottomAnchor.constraint(equalTo: contentArea.bottomAnchor),
                panel.leadingAnchor.constraint(equalTo: contentArea.leadingAnchor),
                panel.trailingAnchor.constraint(equalTo: contentArea.trailingAnchor),
            ])
        }
        NSLayoutConstraint.activate([
            findBar.topAnchor.constraint(equalTo: contentArea.topAnchor, constant: 44),
            findBar.trailingAnchor.constraint(equalTo: contentArea.trailingAnchor, constant: -16),
        ])
        panelHosts = [dashboard, settings, findBar]
        trackPanels()
    }

    /// Shows and hides the hosts as the model changes, and applies the theme.
    private func trackPanels() {
        withObservationTracking {
            let (dashboard, settings, findBar) = (panelHosts[0], panelHosts[1], panelHosts[2])
            dashboard.isHidden = !model.dashboardOpen
            settings.isHidden = !model.settingsShown || model.dashboardOpen
            findBar.isHidden = !find.isOpen || model.dashboardOpen || model.settingsShown
            switch model.appearance.theme {
            case .system: window.appearance = nil
            case .light: window.appearance = NSAppearance(named: .aqua)
            case .dark: window.appearance = NSAppearance(named: .darkAqua)
            }
        } onChange: { [weak self] in
            Task { @MainActor in self?.trackPanels() }
        }
    }

    // MARK: Dashboard

    @objc func toggleDashboard(_ sender: Any?) {
        closePalette(restore: false)
        model.dashboardOpen.toggle()
        if model.dashboardOpen { model.settingsShown = false }
    }

    // MARK: Settings

    @objc func showSettings(_ sender: Any?) { openSettings(model.settingsSection) }

    func openSettings(_ section: SettingsSection) {
        closePalette(restore: false)
        model.settingsSection = section
        model.dashboardOpen = false
        model.settingsShown = true
    }

    /// What the Settings tab lists now: the global config values, the extensions and the stored passkeys.
    func settingsState() -> SettingsState {
        let file = FileManager.default.contents(atPath: Autoweb.paths.configFile.path).flatMap(ConfigFile.read)
        let extensions = (browser?.extensions.records ?? []).map {
            SettingsExtensionItem(id: $0.id, name: $0.name, version: $0.version, path: $0.sourcePath)
        }
        let passkeys = ((try? PasskeyStore(root: Autoweb.root).list()) ?? []).map(SettingsPasskeyItem.init)
        return SettingsState(globalValues: file?.global ?? [:], extensions: extensions, passkeys: passkeys)
    }

    /// Sets or clears one global config value. A value that does not parse is dropped; the row shows the old one.
    func setGlobalConfig(_ key: ConfigKey, _ raw: String?) {
        let url = Autoweb.paths.configFile
        do {
            let value = try raw.map { try ConfigValue.validate(key: key, rawValue: $0, requireCompleteProxyCredentials: true) }
            let data = try ConfigFile.setting(key, to: value, scope: .global, in: FileManager.default.contents(atPath: url.path))
            try ConfigFile.save(data, to: url)
        } catch {
            NSSound.beep()
        }
    }

    func removeExtension(_ id: String) {
        if (try? browser?.extensions.remove(id)) == nil { NSSound.beep() }
    }

    func deletePasskey(_ id: String, profile: String) {
        if (try? PasskeyStore(root: Autoweb.root).delete(id: id, profile: profile)) != true { NSSound.beep() }
    }

    // MARK: Find

    /// ⌘F: opens the bar and puts the keyboard in its field. Only the person sends it, so the window is already key.
    @objc func showFind(_ sender: Any?) {
        guard !model.dashboardOpen, !model.settingsShown, displayedTab != nil else { return }
        find.isOpen = true
        find.focusRequest += 1
    }

    @objc func findNext(_ sender: Any?) { search(step: 1) }
    @objc func findPrevious(_ sender: Any?) { search(step: -1) }

    func closeFind() {
        guard find.isOpen else { return }
        find.isOpen = false
        if let tab = displayedTab { Task { _ = try? await tab.cdp.evaluate(PageFind.clear) } }
        find.activeMatch = 0
        find.totalMatches = 0
        window.makeFirstResponder(tabContainer)
    }

    /// `step` 0 searches anew from the first match; 1 and -1 move to the next or previous one.
    func search(step: Int) {
        guard find.isOpen, let tab = displayedTab else { return }
        let query = find.query
        Task { @MainActor [weak self] in
            let reply = try? await tab.cdp.evaluate(PageFind.script(query: query, step: step), timeout: .seconds(5))
            guard let self, self.find.query == query else { return }
            let numbers = (reply ?? "").split(separator: ",").compactMap { Int($0) }
            self.find.activeMatch = numbers.first ?? 0
            self.find.totalMatches = numbers.count == 2 ? numbers[1] : 0
        }
    }

    // MARK: Zoom

    static let zoomSteps: [Double] = [0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3]

    @objc func zoomIn(_ sender: Any?) { zoom(by: 1) }
    @objc func zoomOut(_ sender: Any?) { zoom(by: -1) }
    @objc func actualSize(_ sender: Any?) { zoom(by: 0) }

    /// With the Dashboard open, larger tiles are fewer columns. On a tab, the page's CSS zoom; a new page starts at 100%.
    private func zoom(by step: Int) {
        if model.dashboardOpen {
            let current = model.dashboardColumns == 0 ? 3 : model.dashboardColumns
            model.dashboardColumns = step == 0 ? 0 : min(6, max(1, current - step))
            return
        }
        guard !model.settingsShown, let tab = displayedTab else { return }
        let steps = Self.zoomSteps
        let index = steps.firstIndex { $0 >= tab.zoom - 0.001 } ?? steps.count - 1
        tab.zoom = step == 0 ? 1 : steps[min(steps.count - 1, max(0, index + step))]
        Task { _ = try? await tab.cdp.evaluate("document.documentElement.style.zoom = \(tab.zoom == 1 ? "''" : String(tab.zoom)); 0") }
    }

    // MARK: Mouse

    /// The side buttons: 3 goes back and 4 forward, as in Safari and Chrome. true when the click was used.
    func handleSideButton(_ event: NSEvent) -> Bool {
        guard event.window === window, !model.dashboardOpen, !model.settingsShown else { return false }
        switch event.buttonNumber {
        case 3: goBack(nil)
        case 4: goForward(nil)
        default: return false
        }
        return true
    }

    // MARK: Links

    /// An `autoweb://` link or a web page another app handed over. The person opened it, so the window comes
    /// forward only if Autoweb is already the active app.
    func open(_ link: DeepLink) {
        switch link {
        case .tab(let id):
            guard model.tab(id: id) != nil else { return }
            show(id)
        case .settings(let section):
            openSettings(section)
        case .web(let url):
            closePalette(restore: false)
            model.dashboardOpen = false
            model.settingsShown = false
            browser?.personOpenLink(url)
        }
        showForPerson(nil)
    }
}

/// The page side of the find bar: every match as a CSS highlight, so the page's DOM is never changed.
enum PageFind {
    /// Returns "active,total", active being 1-based and 0 with no match.
    static func script(query: String, step: Int) -> String {
        let quoted = (try? JSONSerialization.data(withJSONObject: [query], options: [])).map { String(decoding: $0, as: UTF8.self) } ?? "[\"\"]"
        return """
        (() => {
          const q = \(quoted)[0], step = \(step);
          if (!window.CSS || !CSS.highlights) return "0,0";
          const s = window.__autowebFind || (window.__autowebFind = { q: null, ranges: [], i: 0 });
          if (!s.sheet) {
            s.sheet = new CSSStyleSheet();
            s.sheet.replaceSync("::highlight(autoweb-find){background:rgba(255,213,0,.45)}::highlight(autoweb-find-active){background:#ff9632;color:#000}");
          }
          if (!document.adoptedStyleSheets.includes(s.sheet)) document.adoptedStyleSheets = [...document.adoptedStyleSheets, s.sheet];
          if (s.q !== q || step === 0) {
            s.q = q; s.ranges = []; s.i = 0;
            const needle = q.toLowerCase();
            if (needle.trim()) {
              const walker = document.createTreeWalker(document.body || document.documentElement, NodeFilter.SHOW_TEXT, {
                acceptNode: (n) => {
                  const p = n.parentElement;
                  if (!p || /^(SCRIPT|STYLE|NOSCRIPT|TEMPLATE)$/.test(p.tagName)) return NodeFilter.FILTER_REJECT;
                  return p.getClientRects().length ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_REJECT;
                },
              });
              outer: for (let n; (n = walker.nextNode());) {
                const text = n.data.toLowerCase();
                for (let at = text.indexOf(needle); at >= 0; at = text.indexOf(needle, at + needle.length)) {
                  const r = new Range(); r.setStart(n, at); r.setEnd(n, at + needle.length); s.ranges.push(r);
                  if (s.ranges.length >= 5000) break outer;
                }
              }
            }
          } else if (s.ranges.length) {
            s.i = (s.i + step + s.ranges.length) % s.ranges.length;
          }
          const total = s.ranges.length;
          CSS.highlights.set("autoweb-find", new Highlight(...s.ranges));
          if (total) {
            const active = s.ranges[s.i];
            CSS.highlights.set("autoweb-find-active", new Highlight(active));
            active.startContainer.parentElement.scrollIntoView({ block: "center", inline: "nearest" });
          } else {
            CSS.highlights.delete("autoweb-find-active");
          }
          return (total ? s.i + 1 : 0) + "," + total;
        })()
        """
    }

    static let clear = """
        (() => {
          const s = window.__autowebFind;
          if (window.CSS && CSS.highlights) { CSS.highlights.delete("autoweb-find"); CSS.highlights.delete("autoweb-find-active"); }
          if (s && s.sheet) document.adoptedStyleSheets = document.adoptedStyleSheets.filter((x) => x !== s.sheet);
          delete window.__autowebFind;
          return 0;
        })()
        """
}

private struct DashboardPanel: View {
    let model: BrowserModel
    let window: MainWindow

    var body: some View {
        if model.dashboardOpen {
            // Reads the model, the pictures and the usage line, so SwiftUI redraws when any of them changes.
            let tiles = window.browser?.dashboardTiles() ?? []
            let _ = window.thumbnails.images.count
            DashboardView(
                tiles: tiles,
                columns: Binding(get: { model.dashboardColumns }, set: { model.dashboardColumns = $0 }),
                usageLine: window.usage.summary,
                onSelect: { window.show($0) },
                onClose: { id in if let tab = model.tab(id: id) { window.browser?.personClose(tab) } },
                onDismiss: { model.dashboardOpen = false })
        }
    }
}

private struct SettingsPanel: View {
    let model: BrowserModel
    let window: MainWindow
    /// Bumped after each change, so the lists read the files again.
    @State private var revision = 0

    var body: some View {
        if model.settingsShown {
            let _ = revision
            SettingsView(
                section: Binding(get: { model.settingsSection }, set: { model.settingsSection = $0 }),
                appearance: Binding(get: { model.appearance }, set: { model.appearance = $0 }),
                state: window.settingsState(),
                onSetConfig: { key, value in window.setGlobalConfig(key, value); revision += 1 },
                onRemoveExtension: { window.removeExtension($0); revision += 1 },
                onDeletePasskey: { id, profile in window.deletePasskey(id, profile: profile); revision += 1 },
                onClose: { model.settingsShown = false })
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
