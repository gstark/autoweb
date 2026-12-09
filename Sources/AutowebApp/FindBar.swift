import Observation
import SwiftUI

/// The state of the ⌘F bar. The owner runs the search and writes `activeMatch` (1-based, 0 when none) and
/// `totalMatches` back.
@Observable @MainActor
final class FindBarState {
    var isOpen = false
    var query = ""
    var activeMatch = 0
    var totalMatches = 0
    /// Bumped by ⌘F, so the field takes the keyboard even when the bar is already open.
    var focusRequest = 0

    /// The counter text: empty with no query, "No matches", or "N of M".
    var counter: String {
        if query.trimmingCharacters(in: .whitespaces).isEmpty { return "" }
        return totalMatches == 0 ? "No matches" : "\(activeMatch) of \(totalMatches)"
    }
}

/// A capsule that floats at the top right of the page. It does not activate the window by itself: the owner decides
/// when the field takes the keyboard.
struct FindBar: View {
    @Bindable var state: FindBarState
    let onNext: () -> Void
    let onPrevious: () -> Void
    let onClose: () -> Void
    @FocusState private var fieldFocused: Bool
    @Environment(\.chromeScale) private var scale

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find on page", text: $state.query)
                .textFieldStyle(.plain)
                .frame(width: (170 * scale).rounded())
                .focused($fieldFocused)
                .onSubmit(onNext)
                .onKeyPress(.return, phases: .down) { press in
                    press.modifiers.contains(.shift) ? onPrevious() : onNext()
                    return .handled
                }
            // A fixed width, so the bar keeps its size as the counter changes.
            Text(state.counter)
                .font(.system(size: (11 * scale).rounded()).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: (84 * scale).rounded(), alignment: .trailing)
            Button(action: onPrevious) { Image(systemName: "chevron.up") }
                .help("Previous (⇧↩)")
                .disabled(state.totalMatches == 0)
            Button(action: onNext) { Image(systemName: "chevron.down") }
                .help("Next (↩)")
                .disabled(state.totalMatches == 0)
            Button(action: onClose) { Image(systemName: "xmark") }
                .help("Done (⎋)")
                .keyboardShortcut(.cancelAction)
        }
        .font(.system(size: (13 * scale).rounded()))
        .buttonStyle(.borderless)
        .padding(.horizontal, (12 * scale).rounded()).padding(.vertical, (7 * scale).rounded())
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.separator))
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
        .fixedSize()
        .onExitCommand(perform: onClose)
        .onAppear { fieldFocused = true }
        .onChange(of: state.focusRequest) { fieldFocused = true }
    }
}
