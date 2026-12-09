import AppKit
import SwiftUI

extension MainWindow {
    /// The ask bar floats over the bottom of the content area. Its host is always in place and sizes to its SwiftUI
    /// content, so with no bar it is empty and zero-sized and takes no clicks. Showing the bar changes only the model:
    /// no window is ordered, made key or activated, and no field takes the keyboard.
    /// Hidden while there is no question or the Dashboard or Settings covers the page.
    func installAskBar() -> NSView {
        let ask = NSHostingView(rootView: AskBarHost(model: model) { [weak self] in self?.openOnePassword(for: $0) })
        ask.translatesAutoresizingMaskIntoConstraints = false
        ask.isHidden = true
        contentArea.addSubview(ask)
        ask.sizingOptions = [.intrinsicContentSize]
        NSLayoutConstraint.activate([
            ask.centerXAnchor.constraint(equalTo: contentArea.centerXAnchor),
            ask.bottomAnchor.constraint(equalTo: contentArea.bottomAnchor, constant: -16),
            ask.widthAnchor.constraint(lessThanOrEqualTo: contentArea.widthAnchor, constant: -32),
        ])
        return ask
    }
}

private struct AskBarHost: View {
    let model: BrowserModel
    let onePassword: (Tab) -> Void

    var body: some View {
        if !model.hasModal, let tab = model.displayedTab, let message = tab.askMessage {
            AskBar(message: message, onePassword: { onePassword(tab) }) { tab.completeAsk() }
                .environment(\.chromeScale, CGFloat(model.appearance.chromeScale))
        }
    }
}

/// The agent's question while it waits for the person, with 1Password to fill a sign-in and Done to hand control back.
struct AskBar: View {
    let message: String
    let onePassword: () -> Void
    let done: () -> Void
    @Environment(\.chromeScale) private var scale

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
            Text(message).lineLimit(3).frame(maxWidth: 480, alignment: .leading)
            Button(action: onePassword) { Label("1Password", systemImage: "key.fill") }
                .controlSize(chromeControlSize(for: scale))
                .help("Fill a login from 1Password into this page (⌘\\)")
            // No Return shortcut: it would take Enter from a form in the page under the bar.
            Button("Done", action: done)
                .controlSize(chromeControlSize(for: scale))
        }
        .font(.system(size: (13 * scale).rounded()))
        .padding(.horizontal, (14 * scale).rounded()).padding(.vertical, (10 * scale).rounded())
        .background(.regularMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
        .fixedSize()
    }
}
