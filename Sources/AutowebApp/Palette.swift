import AppKit
import AutowebCore
import Observation
import SwiftUI

/// A field over the content area with a list under it, filtered as the person types: the address (⌘L, ⌘T), the
/// fuzzy tab switcher (⌘K) and the most-recently-used switcher (⌃⇥, no field, picked when ⌃ is let go). The page
/// behind dims; Esc, a click beside it or the window losing key status closes it. Only the person opens it.
@Observable @MainActor
final class Palette {
    struct Item: Identifiable {
        let id: Int
        let title: String
        let detail: String
    }

    let placeholder: String
    let items: [Item]
    var query: String { didSet { if query != oldValue { refilter() } } }
    private(set) var shown: [Item] = []
    var selectedID: Int?
    /// false for ⌃⇥'s list, which is only stepped and picked on letting go.
    @ObservationIgnored var showsField = true
    /// The modifier ⌃⇥ holds; letting it go picks the selected row.
    @ObservationIgnored var held: NSEvent.ModifierFlags?
    /// A row picked by a click, Return, or letting go of `held`.
    @ObservationIgnored let choose: ((Item) -> Void)?
    /// Return in the address palette: the typed text.
    @ObservationIgnored let submit: ((String) -> Void)?

    init(placeholder: String, query: String = "", items: [Item] = [], selected: Int = 0,
         choose: ((Item) -> Void)? = nil, submit: ((String) -> Void)? = nil) {
        (self.placeholder, self.query, self.items, self.choose, self.submit) = (placeholder, query, items, choose, submit)
        refilter()
        selectedID = shown.indices.contains(selected) ? shown[selected].id : shown.first?.id
    }

    /// A list of rows to step through, as opposed to the address field.
    var isList: Bool { choose != nil }

    private func refilter() {
        // The address palette has no rows; typing there must not filter anything.
        guard isList else { return }
        shown = Fuzzy.rank(query, items.map { "\($0.title) \($0.detail)" }).map { items[$0] }
        // Typing puts the best match first, as fzf does.
        selectedID = shown.first?.id
    }

    func step(_ by: Int) {
        guard !shown.isEmpty else { return }
        let index = shown.firstIndex { $0.id == selectedID } ?? 0
        selectedID = shown[Fuzzy.step(index, by: by, count: shown.count)].id
    }

    /// What Return does now; nil when there is nothing to pick or an empty address.
    var pick: (() -> Void)? {
        if let choose {
            guard let item = shown.first(where: { $0.id == selectedID }) else { return nil }
            return { choose(item) }
        }
        guard let submit, query.contains(where: { !$0.isWhitespace }) else { return nil }
        return { [query] in submit(query) }
    }

    /// A URL for what the person typed: an address as `Address.url` reads it, or a DuckDuckGo search for words.
    static func destination(_ text: String) -> String {
        let text = text.trimmingCharacters(in: .whitespaces)
        let looksLikeAddress = !text.contains(" ")
            && (text.contains(".") || text.contains(":") || text.hasPrefix("/") || text.lowercased().hasPrefix("localhost"))
        if looksLikeAddress, let url = try? Address.url(text) { return url.absoluteString }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=?#")
        return "https://duckduckgo.com/?q=" + (text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text)
    }
}

struct PaletteView: View {
    let palette: Palette
    let field: NSTextField
    let cancel: () -> Void
    let pick: (Palette.Item) -> Void
    @Environment(\.chromeScale) private var scale

    var body: some View {
        GeometryReader { area in
            ZStack(alignment: .top) {
                // Dims the page; a click on it closes the palette.
                Color.black.opacity(0.22).contentShape(Rectangle()).onTapGesture(perform: cancel)
                VStack(spacing: 0) {
                    if palette.showsField {
                        HStack(spacing: 8) {
                            Image(systemName: palette.isList ? "magnifyingglass" : "globe")
                                .font(.system(size: (15 * scale).rounded())).foregroundStyle(.secondary)
                            PaletteFieldHost(field: field).frame(height: (24 * scale).rounded())
                        }
                        .padding(.horizontal, 14).padding(.vertical, (11 * scale).rounded())
                    }
                    if !palette.shown.isEmpty {
                        if palette.showsField { Divider() }
                        rows
                    }
                }
                .frame(width: max(200, min(640, area.size.width - 40)))
                .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.12)))
                .shadow(color: .black.opacity(0.3), radius: 24, y: 10)
                .padding(.top, max(40, area.size.height * 0.12))
            }
        }
    }

    private var rows: some View {
        let rowHeight = (28 * scale).rounded()
        return ScrollViewReader { scroller in
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(palette.shown) { item in
                        PaletteRow(item: item, selected: item.id == palette.selectedID)
                            .id(item.id)
                            .onTapGesture { pick(item) }
                    }
                }
                .padding(6)
            }
            // Ten rows, then it scrolls.
            .frame(maxHeight: CGFloat(min(palette.shown.count, 10)) * rowHeight + 12)
            .onChange(of: palette.selectedID, initial: true) { _, id in scroller.scrollTo(id) }
        }
    }
}

private struct PaletteRow: View {
    let item: Palette.Item
    let selected: Bool
    @Environment(\.chromeScale) private var scale

    var body: some View {
        HStack(spacing: 10) {
            Text(item.title).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 12)
            Text(item.detail).lineLimit(1).truncationMode(.middle).opacity(0.65)
                .font(.system(size: (12 * scale).rounded()))
        }
        .font(.system(size: (14 * scale).rounded()))
        .padding(.horizontal, 10)
        .frame(height: (28 * scale).rounded())
        .foregroundStyle(selected ? Color.white : Color.primary)
        .background(RoundedRectangle(cornerRadius: 7).fill(selected ? Color.accentColor : .clear))
        .contentShape(Rectangle())
    }
}

/// The palette's AppKit field, so MainWindow can make it first responder and read its keys first.
private struct PaletteFieldHost: NSViewRepresentable {
    let field: NSTextField
    func makeNSView(context: Context) -> NSTextField { field }
    func updateNSView(_ view: NSTextField, context: Context) {}
}

/// The palette's field: plain, on the palette's background.
final class PaletteField: NSTextField {
    convenience init() {
        self.init(frame: .zero)
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        usesSingleLineMode = true
        font = .systemFont(ofSize: 17)
        cell?.isScrollable = true
        cell?.wraps = false
    }
}

extension MainWindow: NSTextFieldDelegate {
    /// Shows `palette` over the content area with its field taking the keyboard. Only the person's own shortcut or
    /// click gets here, while Autoweb is the active app, so the window is already key: nothing is activated.
    func open(_ palette: Palette) {
        guard NSApp.isActive else { return }
        // A shortcut from the menu bar while the window was closed: the person asked for it, and Autoweb is active.
        if !window.isKeyWindow { showForPerson(nil) }
        let returnTo = self.palette != nil ? paletteReturn : window.firstResponder
        closePalette(restore: false)
        paletteReturn = returnTo
        self.palette = palette
        let scale = CGFloat(model.appearance.chromeScale)
        paletteField.font = .systemFont(ofSize: (17 * scale).rounded())
        paletteField.stringValue = palette.query
        paletteField.placeholderString = palette.placeholder
        paletteField.delegate = self
        let host = NSHostingView(rootView: PaletteView(
            palette: palette, field: paletteField,
            cancel: { [weak self] in self?.closePalette(restore: true) },
            pick: { [weak self, weak palette] item in
                palette?.selectedID = item.id
                self?.commitPalette()
            })
            .environment(\.chromeScale, scale))
        host.safeAreaRegions = []
        host.frame = contentArea.bounds
        host.autoresizingMask = [.width, .height]
        contentArea.addSubview(host, positioned: .above, relativeTo: nil)
        paletteHost = host
        host.layoutSubtreeIfNeeded()
        // Without a field nothing holds the keyboard, so the page under the list gets no keys meanwhile.
        window.makeFirstResponder(palette.showsField ? paletteField : nil)
        paletteField.currentEditor()?.selectAll(nil)
    }

    /// Removed, not hidden: a hidden NSHostingView still takes clicks.
    func closePalette(restore: Bool) {
        guard let host = paletteHost else { return }
        host.removeFromSuperview()
        paletteHost = nil
        palette = nil
        let back = paletteReturn
        paletteReturn = nil
        guard restore else { return }
        if let view = back as? NSView, view.window === window, !view.isHiddenOrHasHiddenAncestor, !(view is NSText) {
            window.makeFirstResponder(view)
        } else {
            window.makeFirstResponder(nil)
        }
    }

    /// Return, a click on a row, or letting go of ⌃; a filter that left no row keeps the palette open.
    func commitPalette() {
        guard let pick = palette?.pick else { return }
        closePalette(restore: false)
        window.makeFirstResponder(nil)
        pick()
    }

    func controlTextDidChange(_ notification: Notification) {
        guard notification.object as? NSTextField === paletteField else { return }
        palette?.query = paletteField.stringValue
    }

    /// The person's keys and clicks in this window, before the field or a page sees them: ⌃⇥ anywhere, and the
    /// palette's own keys while it shows. Returns true when the event is used up here.
    func handleKey(_ event: NSEvent) -> Bool {
        guard event.window === window else { return false }
        if [.keyDown, .leftMouseDown].contains(event.type) { model.lastHumanInputAt = Date() }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        switch event.type {
        case .flagsChanged:
            guard let palette, let held = palette.held, !event.modifierFlags.contains(held) else { return false }
            palette.held = nil
            commitPalette()
            return false
        case .leftMouseDown:
            // A click outside the palette (the sidebar, the window's buttons) closes it; the click goes on.
            if let host = paletteHost, let frame = window.contentView?.superview,
               let view = frame.hitTest(event.locationInWindow), !view.isDescendant(of: host) {
                closePalette(restore: false)
            }
            return false
        case .otherMouseDown:
            return handleSideButton(event)
        case .keyDown:
            break
        default:
            return false
        }
        // ⌃⇥ next, ⌃⇧⇥ back; letting go of ⌃ picks.
        if event.keyCode == 48, flags.subtracting(.shift) == .control {
            stepRecentTabs(back: flags.contains(.shift))
            return true
        }
        guard let palette else {
            guard event.keyCode == 53, flags.isEmpty else { return false }
            // An input method still composing takes Esc to cancel the composition.
            if (window.firstResponder as? NSTextView)?.hasMarkedText() == true { return false }
            // Esc closes the Dashboard or Settings first, then the find bar, wherever the keyboard is in the window.
            if model.hasModal {
                model.modal = .none
                return true
            }
            if find.isOpen {
                closeFind(restoreResponder: true)
                return true
            }
            return false
        }
        // A key still being composed by an input method belongs to the field.
        if (paletteField.currentEditor() as? NSTextView)?.hasMarkedText() == true { return false }
        switch event.keyCode {
        case 53: closePalette(restore: true)                                  // Esc
        case 36, 76: commitPalette()                                          // Return, Enter
        case 125 where palette.isList: palette.step(1)                        // ↓
        case 126 where palette.isList: palette.step(-1)                       // ↑
        case 48 where flags.isEmpty || flags == .shift: break                 // ⇥ would leave the field
        // fzf's ⌃N ⌃J down and ⌃P ⌃K up, only with rows: in the address field ⌃K deletes to the end.
        case _ where flags == .control && palette.isList && ["n", "j", "p", "k"].contains(Self.letter(event)):
            palette.step(["n", "j"].contains(Self.letter(event)) ? 1 : -1)
        default: return false
        }
        return true
    }

    /// The letter on Latin layouts (Dvorak, Colemak), else the QWERTY key at that position.
    private static func letter(_ event: NSEvent) -> String {
        if let typed = event.charactersIgnoringModifiers?.lowercased(), typed.count == 1,
           let first = typed.first, first.isASCII, first.isLetter {
            return typed
        }
        return [45: "n", 38: "j", 35: "p", 40: "k"][event.keyCode] ?? ""
    }

    private func tabItems(_ tabs: [Tab]) -> [Palette.Item] {
        tabs.map { tab in
            let host = URLDisplay.host(tab.url)
            let title = URLDisplay.tabTitle(title: tab.title, url: tab.url)
            let detail = [host, tab.workspace?.name ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
            return Palette.Item(id: tab.id, title: title, detail: detail)
        }
    }

    /// ⌘K opens the fuzzy tab switcher over every tab in sidebar order, or closes it.
    @objc func switchTab(_ sender: Any?) {
        if palette?.isList == true, palette?.showsField == true {
            closePalette(restore: true)
            return
        }
        let items = tabItems(model.allTabs)
        guard !items.isEmpty else { return }
        let selected = items.firstIndex { $0.id == model.displayedTabID } ?? 0
        open(Palette(placeholder: "Switch to tab", items: items, selected: selected,
                     choose: { [weak self] item in self?.show(item.id) }))
    }

    /// ⌃⇥ and ⌃⇧⇥: the tabs, most recently displayed first. The first press opens the list on the tab before the
    /// displayed one (⌃⇧⇥: the oldest); each further press steps; letting go of ⌃ shows the selected tab.
    func stepRecentTabs(back: Bool) {
        if let palette, palette.held != nil {
            palette.step(back ? -1 : 1)
            return
        }
        let items = tabItems(model.recentTabs)
        guard items.count > 1 else { return }
        let palette = Palette(placeholder: "", items: items, selected: back ? items.count - 1 : 1,
                              choose: { [weak self] item in self?.show(item.id) })
        palette.showsField = false
        palette.held = .control
        open(palette)
        // A quick ⌃⇥ needs nothing more: ⌃'s release follows the ⇥ in the event queue and picks the row then.
    }

    /// ⌃⇥ from the Window menu, clicked with the mouse: no ⌃ to let go of, so it stays open until Return or a click.
    @objc func showRecentTabs(_ sender: Any?) {
        let items = tabItems(model.recentTabs)
        guard !items.isEmpty else { return }
        open(Palette(placeholder: "Recent tabs", items: items, selected: min(1, items.count - 1),
                     choose: { [weak self] item in self?.show(item.id) }))
    }

    /// ⌘L and a click on the sidebar's address load into the displayed tab; ⌘T, the plus button and New Tab open a
    /// new tab in `workspace` (by default the displayed tab's). With no tab shown, ⌘L acts as ⌘T.
    func openAddressPalette(newTab: Bool, in workspace: Workspace? = nil) {
        let target = newTab ? nil : model.displayedTab
        let url = target?.url ?? ""
        let palette = Palette(placeholder: "Search or enter address", query: url == "about:blank" ? "" : url,
                              submit: { [weak self, weak target, weak workspace] text in
            guard let self, let browser = self.browser else { return }
            let destination = Palette.destination(text)
            if let target, !target.isClosed {
                browser.personLoad(destination, in: target)
            } else {
                browser.personNewTab(in: workspace ?? self.model.displayedTab?.workspace, url: destination)
            }
        })
        open(palette)
    }
}
