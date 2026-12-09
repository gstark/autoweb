import AppKit
import AutowebCore
import Observation
import SwiftUI

/// The person's 1Password login picker for the displayed page: logins that match the page first, a search field over
/// every login, and Refresh. Only the person opens it, and only their pick reads a secret from `op`.
@Observable @MainActor
final class OnePasswordPicker {
    enum State: Equatable {
        case loading
        case ready
        case problem(OnePasswordProblem)
        /// The picked login is going into the page.
        case filling(String)
    }

    struct Row: Identifiable, Equatable {
        let item: OnePasswordItem
        let rank: OnePasswordMatchRank
        var id: String { item.id }
    }

    @ObservationIgnored let runner: OnePasswordRunner
    /// The displayed page's address, which orders and badges the rows.
    let pageURL: String?
    var query = "" { didSet { if query != oldValue { refilter() } } }
    private(set) var items: [OnePasswordItem] = []
    private(set) var rows: [Row] = []
    var selectedID: String?
    private(set) var state: State = .loading
    /// The person picked a row (click or Return). The caller reads the secret and fills the page.
    @ObservationIgnored let choose: (OnePasswordItem) -> Void
    /// Esc, a click outside, or the panel losing key status.
    @ObservationIgnored let cancel: () -> Void

    init(runner: OnePasswordRunner, pageURL: String?, choose: @escaping (OnePasswordItem) -> Void,
         cancel: @escaping () -> Void) {
        (self.runner, self.pageURL, self.choose, self.cancel) = (runner, pageURL, choose, cancel)
    }

    /// Reads the list (from memory while it is fresh).
    func load() async {
        await read { try await $0.items() }
    }

    /// Reads the list from `op` again.
    func refresh() async {
        await read { try await $0.refresh() }
    }

    private func read(_ fetch: (OnePasswordRunner) async throws -> [OnePasswordItem]) async {
        state = .loading
        do {
            items = try await fetch(runner)
            state = .ready
        } catch let problem as OnePasswordProblem {
            items = []
            state = .problem(problem)
        } catch {
            items = []
            state = .problem(.failed(String(describing: error)))
        }
        refilter()
    }

    /// The rows that match the page lead; typing searches every login, best first.
    private func refilter() {
        let found = OnePasswordMatcher.search(items: items, query: query, pageURL: pageURL)
        rows = found.map { item in
            Row(item: item, rank: pageURL.map { OnePasswordMatcher.rank(item: item, forPageURL: $0) } ?? .none)
        }
        selectedID = rows.first?.id
    }

    var matchCount: Int { rows.filter { $0.rank != .none }.count }

    func step(_ by: Int) {
        guard !rows.isEmpty else { return }
        let index = rows.firstIndex { $0.id == selectedID } ?? 0
        selectedID = rows[Fuzzy.step(index, by: by, count: rows.count)].id
    }

    /// The pick could not go into the page; the panel shows why.
    func fail(_ problem: OnePasswordProblem) {
        state = .problem(problem)
    }

    /// Return or a click: picks the selected row.
    func commit() {
        guard state == .ready, let row = rows.first(where: { $0.id == selectedID }) else { return }
        state = .filling(row.item.title)
        choose(row.item)
    }
}

// MARK: - Panel

/// A floating panel that takes the keyboard for its search field without activating Autoweb or raising the window
/// under it. Up, Down, Return and Esc reach the picker before the field.
final class OnePasswordPickerPanel: NSPanel {
    static let size = NSSize(width: 520, height: 420)
    private let picker: OnePasswordPicker

    init(picker: OnePasswordPicker) {
        self.picker = picker
        super.init(contentRect: NSRect(origin: .zero, size: Self.size),
                   styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView], backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .floating
        becomesKeyOnlyIfNeeded = false
        hidesOnDeactivate = true
        isReleasedWhenClosed = false
        backgroundColor = .clear
        isOpaque = false
        // The SwiftUI card draws its own shadow.
        hasShadow = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let host = NSHostingView(rootView: OnePasswordPickerView(picker: picker))
        host.safeAreaRegions = []
        contentView = host
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Shows the panel near the top of `window`'s content, centered, and gives it the keyboard.
    func present(over window: NSWindow) {
        let area = window.contentLayoutRect.offsetBy(dx: window.frame.minX, dy: window.frame.minY)
        let origin = NSPoint(x: area.midX - Self.size.width / 2,
                             y: area.maxY - max(40, area.height * 0.12) - Self.size.height + OnePasswordPickerView.margin)
        setFrame(NSRect(origin: origin, size: Self.size), display: false)
        orderFrontRegardless()
        makeKey()
    }

    override func resignKey() {
        super.resignKey()
        // A click elsewhere ends the pick; one already going into the page carries on.
        if case .filling = picker.state { return }
        picker.cancel()
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, handleKey(event) { return }
        super.sendEvent(event)
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        // A key still being composed by an input method belongs to the field.
        if (firstResponder as? NSTextView)?.hasMarkedText() == true { return false }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        switch event.keyCode {
        case 53: picker.cancel()                                 // Esc
        case 36, 76: picker.commit()                             // Return, Enter
        case 125: picker.step(1)                                 // ↓
        case 126: picker.step(-1)                                // ↑
        case 15 where flags == .command:                         // ⌘R
            Task { await picker.refresh() }
        default: return false
        }
        return true
    }
}

// MARK: - View

struct OnePasswordPickerView: View {
    /// Clear space around the card for its shadow.
    static let margin: CGFloat = 20
    let picker: OnePasswordPicker
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.12)))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .shadow(color: .black.opacity(0.3), radius: 16, y: 6)
        .padding(Self.margin)
        .frame(width: OnePasswordPickerPanel.size.width, height: OnePasswordPickerPanel.size.height)
        .task { await picker.load() }
        .onAppear { fieldFocused = true }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "key.fill").font(.system(size: 14)).foregroundStyle(.secondary)
            TextField("Search 1Password logins", text: Bindable(picker).query)
                .textFieldStyle(.plain)
                .font(.system(size: 16))
                .focused($fieldFocused)
            Button {
                Task { await picker.refresh() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("Refresh the list from 1Password (⌘R)")
            .disabled(picker.state == .loading)
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
    }

    @ViewBuilder private var content: some View {
        switch picker.state {
        case .loading:
            VStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Reading 1Password. Approve the Touch ID prompt if one shows.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .padding(20)
        case .problem(let problem):
            OnePasswordSetupHint(problem: problem)
        case .filling(let title):
            VStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Filling \(title)…").font(.callout).foregroundStyle(.secondary)
            }
        case .ready where picker.rows.isEmpty:
            Text(picker.items.isEmpty ? "1Password has no logins." : "No login matches \(picker.query.debugDescription).")
                .font(.callout).foregroundStyle(.secondary)
        case .ready:
            rows
        }
    }

    private var rows: some View {
        ScrollViewReader { scroller in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(picker.rows) { row in
                        OnePasswordPickerRow(row: row, selected: row.id == picker.selectedID)
                            .id(row.id)
                            .onTapGesture {
                                picker.selectedID = row.id
                                picker.commit()
                            }
                    }
                }
                .padding(6)
            }
            .onChange(of: picker.selectedID, initial: true) { _, id in
                guard let id else { return }
                scroller.scrollTo(id)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if picker.state == .ready {
                Text(picker.matchCount == 1 ? "1 login for this site" : "\(picker.matchCount) logins for this site")
            }
            Spacer()
            Text("↑↓ choose  ⏎ fill  esc close")
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14).padding(.vertical, 7)
    }
}

private struct OnePasswordPickerRow: View {
    let row: OnePasswordPicker.Row
    let selected: Bool

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.item.title.isEmpty ? "Untitled" : row.item.title)
                    .font(.system(size: 14)).lineLimit(1).truncationMode(.tail)
                Text(row.item.username.isEmpty ? "No username" : row.item.username)
                    .font(.system(size: 12)).lineLimit(1).truncationMode(.middle).opacity(0.7)
            }
            Spacer(minLength: 12)
            if let badge = Self.badge(row.rank) {
                Text(badge)
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(selected ? Color.white.opacity(0.25) : Color.accentColor.opacity(0.18)))
            }
            Text(row.item.vault).font(.system(size: 11)).lineLimit(1).opacity(0.6)
        }
        .padding(.horizontal, 10)
        .frame(height: 42)
        .foregroundStyle(selected ? Color.white : Color.primary)
        .background(RoundedRectangle(cornerRadius: 7).fill(selected ? Color.accentColor : .clear))
        .contentShape(Rectangle())
    }

    static func badge(_ rank: OnePasswordMatchRank) -> String? {
        switch rank {
        case .exactHost: return "This site"
        case .subdomain: return "Subdomain"
        case .sameSite: return "Same site"
        case .equivalentDomain: return "Related site"
        case .none: return nil
        }
    }
}

/// What the person must do before the picker can read 1Password.
private struct OnePasswordSetupHint: View {
    let problem: OnePasswordProblem

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.orange)
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(index + 1).").monospacedDigit().foregroundStyle(.secondary)
                    Text(LocalizedStringKey(step)).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let detail {
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled)
            }
        }
        .font(.callout)
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var title: String {
        switch problem {
        case .notInstalled: return "Install the 1Password CLI"
        case .notSignedIn: return "Turn on 1Password CLI integration"
        case .failed: return "1Password did not answer"
        }
    }

    private var steps: [String] {
        let integration = "In the 1Password app, open Settings › Developer and turn on Integrate with 1Password CLI."
        switch problem {
        case .notInstalled:
            return ["Run `brew install 1password-cli` in Terminal.", integration, "Press Refresh (⌘R)."]
        case .notSignedIn:
            return [integration, "Unlock 1Password, then press Refresh (⌘R) and approve the Touch ID prompt."]
        case .failed:
            return ["Unlock 1Password, then press Refresh (⌘R)."]
        }
    }

    private var detail: String? {
        switch problem {
        case .notInstalled: return nil
        case .notSignedIn(let text), .failed(let text): return text
        }
    }
}
