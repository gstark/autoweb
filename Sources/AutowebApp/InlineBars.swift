import AppKit
import SwiftUI

extension MainWindow {
    /// The ask bar floats over the bottom of the content area and the login bar over its top. Each host is always in
    /// place and sizes to its SwiftUI content, so with no bar it is empty and zero-sized and takes no clicks. Showing a
    /// bar changes only the model: no window is ordered, made key or activated, and no field takes the keyboard.
    func installInlineBars() {
        let ask = NSHostingView(rootView: AskBarHost(model: model) { [weak self] in self?.openOnePassword(for: $0, into: .page) })
        let login = NSHostingView(rootView: LoginBarHost(model: model) { [weak self] in self?.openOnePassword(for: $0, into: .httpLogin) })
        for bar in [ask, login] as [NSView] {
            bar.translatesAutoresizingMaskIntoConstraints = false
            contentArea.addSubview(bar, positioned: .above, relativeTo: tabContainer)
        }
        ask.sizingOptions = [.intrinsicContentSize]
        login.sizingOptions = [.intrinsicContentSize]
        NSLayoutConstraint.activate([
            ask.centerXAnchor.constraint(equalTo: contentArea.centerXAnchor),
            ask.bottomAnchor.constraint(equalTo: contentArea.bottomAnchor, constant: -16),
            ask.widthAnchor.constraint(lessThanOrEqualTo: contentArea.widthAnchor, constant: -32),
            login.centerXAnchor.constraint(equalTo: contentArea.centerXAnchor),
            // Below the see-through title bar, whose band takes clicks for dragging the window.
            login.topAnchor.constraint(equalTo: contentArea.topAnchor, constant: 40),
            login.widthAnchor.constraint(lessThanOrEqualTo: contentArea.widthAnchor, constant: -32),
        ])
    }
}

private struct AskBarHost: View {
    let model: BrowserModel
    let onePassword: (Tab) -> Void

    var body: some View {
        if let tab = model.displayedTab, let message = tab.askMessage {
            AskBar(message: message, onePassword: { onePassword(tab) }) { tab.completeAsk() }
        }
    }
}

private struct LoginBarHost: View {
    let model: BrowserModel
    let onePassword: (Tab) -> Void

    var body: some View {
        if let tab = model.displayedTab, let challenge = tab.loginChallenge {
            LoginBar(challenge: challenge,
                     signIn: { tab.submitLogin(username: $0, password: $1) },
                     onePassword: { onePassword(tab) },
                     cancel: { tab.cancelLogin() })
                // A new challenge starts with empty fields.
                .id(ObjectIdentifier(challenge))
        }
    }
}

/// The agent's question while it waits for the person, with 1Password to fill a sign-in and Done to hand control back.
struct AskBar: View {
    let message: String
    let onePassword: () -> Void
    let done: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
            Text(message).lineLimit(3).frame(maxWidth: 480, alignment: .leading)
            Button(action: onePassword) { Label("1Password", systemImage: "key.fill") }
                .help("Fill a login from 1Password into this page (⌘\\)")
            // No Return shortcut: it would take Enter from a form in the page under the bar.
            Button("Done", action: done)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
        .fixedSize()
    }
}

/// An HTTP Basic or Digest login for a site that answered 401.
struct LoginBar: View {
    let challenge: LoginChallenge
    let signIn: (String, String) -> Void
    let onePassword: () -> Void
    let cancel: () -> Void
    @State private var username = ""
    @State private var password = ""

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "key.fill").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 0) {
                Text("\(challenge.site) asks for a login").lineLimit(1)
                if !challenge.realm.isEmpty {
                    Text(challenge.realm).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            TextField("Username", text: $username).frame(width: 130)
            SecureField("Password", text: $password).frame(width: 130).onSubmit(submit)
            Button(action: onePassword) { Label("1Password", systemImage: "key.fill") }
                .help("Sign in with a login from 1Password")
            Button("Cancel", action: cancel)
            Button("Sign In", action: submit).disabled(username.isEmpty)
        }
        .textFieldStyle(.roundedBorder)
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
        .fixedSize()
    }

    private func submit() {
        guard !username.isEmpty else { return }
        signIn(username, password)
    }
}
