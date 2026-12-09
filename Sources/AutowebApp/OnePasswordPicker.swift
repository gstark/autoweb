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
    /// The rows that match the page, counted when the rows change rather than on every redraw.
    private(set) var matchCount = 0
    var selectedID: String?
    private(set) var state: State = .loading
    /// Reads the picked item's secret and fills the page. The picker owns the task, so closing it stops the fill.
    @ObservationIgnored private let onPick: (OnePasswordItem) async throws -> Void
    /// The pick went into the page.
    @ObservationIgnored private let onComplete: () -> Void
    /// Esc, ⌘W, a click outside, or the panel losing key status.
    @ObservationIgnored private let onCancel: () -> Void
    /// Called when a load ends, so the panel can take the keyboard back after a Touch ID prompt.
    @ObservationIgnored var onLoaded: (() -> Void)?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var fillTask: Task<Void, Never>?

    init(runner: OnePasswordRunner, pageURL: String?, onPick: @escaping (OnePasswordItem) async throws -> Void,
         onComplete: @escaping () -> Void, onCancel: @escaping () -> Void) {
        (self.runner, self.pageURL, self.onPick, self.onComplete, self.onCancel) = (runner, pageURL, onPick, onComplete, onCancel)
    }

    /// Reads the list (from memory while it is fresh).
    func load() {
        read { try await $0.items() }
    }

    /// Reads the list from `op` again.
    func refresh() {
        read { try await $0.refresh() }
    }

    /// Starts a read in place of any earlier one. A pick going into the page is left alone.
    private func read(_ fetch: @escaping @MainActor (OnePasswordRunner) async throws -> [OnePasswordItem]) {
        if case .filling = state { return }
        loadTask?.cancel()
        state = .loading
        let runner = runner
        loadTask = Task { [weak self] in
            let items: [OnePasswordItem]
            let state: State
            do {
                (items, state) = (try await fetch(runner), .ready)
            } catch is CancellationError {
                return
            } catch let problem as OnePasswordProblem {
                (items, state) = ([], .problem(problem))
            } catch {
                (items, state) = ([], .problem(.failed(String(describing: error))))
            }
            guard let self, !Task.isCancelled else { return }
            self.items = items
            self.state = state
            self.loadTask = nil
            self.refilter()
            self.onLoaded?()
        }
    }

    /// The rows that match the page lead; typing searches every login, best first. Each item is ranked once.
    private func refilter() {
        rows = OnePasswordMatcher.searchRanked(items: items, query: query, pageURL: pageURL)
            .map { Row(item: $0.item, rank: $0.rank) }
        matchCount = rows.reduce(0) { $0 + ($1.rank == .none ? 0 : 1) }
        selectedID = rows.first?.id
    }

    func step(_ by: Int) {
        guard !rows.isEmpty else { return }
        let index = rows.firstIndex { $0.id == selectedID } ?? 0
        selectedID = rows[Fuzzy.step(index, by: by, count: rows.count)].id
    }

    /// Return or a click: fills the page with the selected row. A failure shows in the panel.
    func commit() {
        guard state == .ready, let row = rows.first(where: { $0.id == selectedID }) else { return }
        state = .filling(row.item.title)
        fillTask?.cancel()
        let item = row.item, onPick = onPick
        fillTask = Task { [weak self] in
            let problem: OnePasswordProblem
            do {
                try await onPick(item)
                guard let self, !Task.isCancelled else { return }
                self.fillTask = nil
                self.onComplete()
                return
            } catch is CancellationError {
                return
            } catch let error as OnePasswordProblem {
                problem = error
            } catch {
                problem = .failed("\(error)")
            }
            guard let self, !Task.isCancelled else { return }
            self.fillTask = nil
            self.state = .problem(problem)
        }
    }

    /// Esc and the other ways out: stops any read or fill, then closes.
    func cancel() {
        cancelTasks()
        onCancel()
    }

    /// Stops the read and the fill without closing; closing the panel calls this, so no login goes into the page
    /// after the panel is gone.
    func cancelTasks() {
        loadTask?.cancel()
        loadTask = nil
        fillTask?.cancel()
        fillTask = nil
    }

    var isBusy: Bool {
        switch state {
        case .loading, .filling: return true
        case .ready, .problem: return false
        }
    }
}

// MARK: - Panel

/// A floating panel that takes the keyboard for its search field without activating Autoweb or raising the window
/// under it. Up, Down, Return and Esc reach the picker before the field.
final class OnePasswordPickerPanel: NSPanel {
    static let size = NSSize(width: 520, height: 420)
    let picker: OnePasswordPicker

    init(picker: OnePasswordPicker) {
        self.picker = picker
        super.init(contentRect: NSRect(origin: .zero, size: Self.size),
                   styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView], backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .floating
        becomesKeyOnlyIfNeeded = false
        // Touch ID and 1Password's own prompt activate another app while `op` waits; hiding then would lose the
        // pick. `resignKey` closes the panel when nothing is waiting.
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        backgroundColor = .clear
        isOpaque = false
        // The SwiftUI card draws its own shadow.
        hasShadow = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let host = NSHostingView(rootView: OnePasswordPickerView(picker: picker))
        host.safeAreaRegions = []
        contentView = host
        picker.onLoaded = { [weak self] in self?.loaded() }
    }

    /// After Touch ID, the keyboard comes back to the search field, but only while Autoweb is the active app: the
    /// panel never pulls the person out of another app.
    private func loaded() {
        guard isVisible, NSApp.isActive else { return }
        makeKey()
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
        // A click elsewhere ends the pick. A read or a fill waiting on Touch ID carries on: the prompt took the key.
        if picker.isBusy { return }
        picker.cancel()
    }

    /// The search field takes login names and addresses: a smart quote or an autocorrected word breaks them.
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
        case 13 where flags == .command: picker.cancel()         // ⌘W
        case 15 where flags == .command:                         // ⌘R
            if case .filling = picker.state { break }
            picker.refresh()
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
                picker.refresh()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("Refresh the list from 1Password (⌘R)")
            .disabled(picker.isBusy)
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
