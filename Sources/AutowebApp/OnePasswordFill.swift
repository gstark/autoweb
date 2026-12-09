import AppKit
import AutowebCore
import Foundation

/// Where a picked 1Password login goes.
enum OnePasswordTarget {
    /// The page's own login form, through `OnePasswordAutofill`.
    case page
    /// The login bar's HTTP Basic or Digest challenge.
    case httpLogin
}

// The person's 1Password autofill: ⌘\, Edit › Autofill with 1Password…, and the 1Password buttons of the ask and
// login bars. No agent command reads or fills a 1Password login.
extension Browser {
    /// Hides `value` from every later reply to `workspace`'s commands, as for `fill --secret-cmd`.
    func registerSecret(_ value: String, in workspace: String) {
        guard !value.isEmpty else { return }
        secrets[workspace, default: []].insert(value)
    }

    /// Reads the picked item's secret and puts it into `tab`. The password and code are hidden from the workspace's
    /// replies before anything reaches the page, so a page that echoes them never shows them to the agent.
    ///
    /// `expectedURL` and `expectedChallenge` are what the person saw when they opened the picker; nil takes them from
    /// the tab now, before `op` runs. `op` can wait on Touch ID for a long time, so the fill refuses a tab that moved
    /// to another site, or a login bar that now holds another site's challenge.
    func fillOnePassword(_ item: OnePasswordItem, into target: OnePasswordTarget, tab: Tab, expectedURL: String? = nil,
                         expectedChallenge: LoginChallenge? = nil) async throws -> String {
        guard let workspace = tab.workspace, !tab.isClosed else { throw Failure("the tab closed") }
        let expectedURL = expectedURL ?? tab.url
        let expectedChallenge = expectedChallenge ?? (target == .httpLogin ? tab.loginChallenge : nil)
        if target == .page, OnePasswordAutofillPolicy.origin(of: expectedURL) == nil {
            throw Failure("1Password fills only http and https pages")
        }
        let secret = try await onePassword.secret(for: item)
        try Task.checkCancellation()
        guard !tab.isClosed else { throw Failure("the tab closed") }
        switch target {
        case .httpLogin:
            guard let challenge = tab.loginChallenge else { throw Failure("the site no longer asks for a login") }
            if let expectedChallenge, challenge !== expectedChallenge {
                throw Failure("the site asked for another login before 1Password could fill it")
            }
            if OnePasswordAutofillPolicy.origin(of: expectedURL) != nil,
               !OnePasswordAutofillPolicy.sameOrigin(tab.url, expectedURL),
               URLComponents(string: expectedURL)?.host?.lowercased() != challenge.host.lowercased() {
                throw Failure(OnePasswordAutofill.movedAway)
            }
            registerSecret(secret.password, in: workspace.name)
            if let otp = secret.otp { registerSecret(otp, in: workspace.name) }
            tab.submitLogin(username: secret.username, password: secret.password)
            return "signed in as \(secret.username)"
        case .page:
            guard OnePasswordAutofillPolicy.sameOrigin(tab.url, expectedURL) else { throw Failure(OnePasswordAutofill.movedAway) }
            registerSecret(secret.password, in: workspace.name)
            if let otp = secret.otp { registerSecret(otp, in: workspace.name) }
            try await ensureLoaded(tab)
            try await prepareInput(tab)
            let outcome = try await OnePasswordAutofill.fill(secret: secret, tab: tab, cdp: tab.cdp, item: item,
                                                             expectedURL: expectedURL)
            guard outcome.filledAnything else { throw Failure(outcome.summary) }
            return outcome.summary
        }
    }
}

extension MainWindow {
    /// ⌘\: the displayed tab's login bar when a site asks for one, otherwise its page.
    @objc func autofillWithOnePassword(_ sender: Any?) {
        guard let tab = displayedTab, !model.dashboardOpen, !model.settingsShown else { NSSound.beep(); return }
        openOnePassword(for: tab, into: tab.loginChallenge != nil ? .httpLogin : .page)
    }

    /// Opens the picker over the window. Only the person calls this, from a key, a menu or a bar's button. The page
    /// and the login challenge shown now are the ones the pick may fill.
    func openOnePassword(for tab: Tab, into target: OnePasswordTarget) {
        guard let browser else { return }
        closeOnePassword()
        closePalette(restore: false)
        let expectedURL = tab.url
        let expectedChallenge = target == .httpLogin ? tab.loginChallenge : nil
        let picker = OnePasswordPicker(
            runner: browser.onePassword, pageURL: tab.url,
            onPick: { [weak self, weak tab] item in
                guard let tab, let browser = self?.browser else { throw Failure("the tab closed") }
                _ = try await browser.fillOnePassword(item, into: target, tab: tab, expectedURL: expectedURL,
                                                      expectedChallenge: expectedChallenge)
            },
            onComplete: { [weak self] in self?.closeOnePassword() },
            onCancel: { [weak self] in self?.closeOnePassword() })
        let panel = OnePasswordPickerPanel(picker: picker)
        onePasswordPanel = panel
        panel.present(over: window)
        picker.load()
    }

    func closeOnePassword() {
        guard let panel = onePasswordPanel else { return }
        onePasswordPanel = nil
        panel.picker.cancelTasks()
        panel.orderOut(nil)
        // The person was working in the window; the keyboard goes back to the page.
        if NSApp.isActive, window.isVisible { window.makeKey() }
    }
}

/// A `.test` build's way to run the 1Password fill without the picker panel, which a test cannot click and which
/// would take the keyboard. Any local process can post a distributed notification, so `start` does nothing unless
/// the bundle ID ends with `.test`; the CLI has no such command in any build.
///
/// userInfo: "workspace" and "item" (an item title or id). Writes one stderr line:
/// "autoweb: onepassword-fill <workspace> <item> ok <summary>" or "... error=<message>".
@MainActor
final class OnePasswordTestHook: NSObject {
    private let browser: Browser

    private init(browser: Browser) {
        self.browser = browser
    }

    static func start(browser: Browser) -> OnePasswordTestHook? {
        guard Autoweb.isTestBuild(Autoweb.bundleIdentifier) else { return nil }
        let hook = OnePasswordTestHook(browser: browser)
        DistributedNotificationCenter.default().addObserver(
            hook, selector: #selector(received(_:)), name: Notification.Name("\(Autoweb.bundleIdentifier).onepassword-fill"),
            object: nil, suspensionBehavior: .deliverImmediately)
        return hook
    }

    @objc private func received(_ notification: Notification) {
        let workspace = (notification.userInfo?["workspace"] as? String) ?? ""
        let name = (notification.userInfo?["item"] as? String) ?? ""
        Task { @MainActor in
            let result: String
            do {
                result = "ok " + (try await self.fill(workspace: workspace, item: name))
            } catch {
                result = "error=\(error)"
            }
            FileHandle.standardError.write(Data("autoweb: onepassword-fill \(workspace) \(name) \(result)\n".utf8))
        }
    }

    private func fill(workspace name: String, item title: String) async throws -> String {
        guard let tab = browser.model.workspace(named: name)?.currentTab else { throw Failure("workspace \(name) has no tab") }
        // As the picker does, the page is the one shown before `op` runs.
        let expectedURL = tab.url
        let items = try await browser.onePassword.refresh()
        guard let item = items.first(where: { $0.title == title || $0.id == title }) else {
            throw Failure("no 1Password item \(title)")
        }
        return try await browser.fillOnePassword(item, into: .page, tab: tab, expectedURL: expectedURL)
    }
}
