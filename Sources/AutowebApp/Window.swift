import AppKit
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
    init(model: BrowserModel, frameKey: String) {
        self.model = model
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
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged, .leftMouseDown]) { [weak self] event in
            // Local monitors run on the main thread.
            nonisolated(unsafe) let seen = event
            let handled = MainActor.assumeIsolated { self?.handleKey(seen) ?? false }
            return handled ? nil : event
        }
    }

    /// For a launch or an agent's `show`: on screen behind every other window, never key, never activating.
    func showQuietly() {
        if !window.isVisible { window.orderBack(nil) }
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
        return false
    }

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
