import AutowebCore
import Foundation

/// After a command that shows the agent a page, autoweb looks for a sign-in wall (a password form, a two-step email
/// form, a code prompt, a redirect to a login path or an identity provider, an HTTP 401 or 403) and says so in the
/// `### Page` section, with a note that hands the sign-in to the person through `autoweb ask`.
extension Browser {
    /// Commands whose reply is a page the agent goes on to read or act on.
    static let loginProbeCommands: Set<String> = ["open", "goto", "reload", "back", "forward", "snapshot", "tab new"]
    /// Commands that probe only when they moved the tab to another page.
    static let loginProbeOnMove: Set<String> = ["click", "press", "wait", "eval"]

    /// The `- Login:` and `- Note:` lines for the Page section; none when the page needs no sign-in.
    static func loginLines(_ verdict: LoginVerdict) -> [String] {
        [verdict.pageLine, verdict.noteLine].compactMap { $0 }
    }

    /// Probes the workspace's current tab after `request` when its command shows a page, and puts the verdict in the
    /// reply's Page section. `before` is the tab and its URL when the command started.
    func withLoginVerdict(_ response: Response, _ request: Request, before: (tab: Tab, url: String)?) async -> Response {
        guard let tab = model.workspace(named: request.workspace)?.currentTab, !tab.isClosed, tab.isAttached,
              !tab.isFrozen, tab.dialog == nil,
              let index = response.sections.firstIndex(where: { $0.context && $0.key == "page" }) else { return response }
        let moved = before.map { $0.tab !== tab || !Self.sameURL($0.url, tab.url) } ?? true
        guard Self.loginProbeCommands.contains(request.command)
            || (Self.loginProbeOnMove.contains(request.command) && moved) else { return response }

        let requested: String?
        if ["open", "goto", "tab new"].contains(request.command) {
            requested = request.args.first.flatMap { try? Address.url($0).absoluteString }
        } else {
            requested = before?.tab === tab ? before?.url : nil
        }
        // This probe knows the requested URL, so it replaces a pending probe after a load.
        tab.loginProbe?.cancel()
        let dom = await loginSignals(tab)
        tab.loginVerdict = LoginDetector.evaluate(requestedURL: requested, finalURL: tab.url, httpStatus: tab.httpStatus, dom: dom)

        // Match by prefix: a probe after a load can change the verdict between the Page section and now.
        var response = response
        var lines = response.sections[index].text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        lines.removeAll { $0.hasPrefix(LoginVerdict.pagePrefix) || $0.hasPrefix(LoginVerdict.notePrefix) }
        lines += Self.loginLines(tab.loginVerdict)
        response.sections[index].text = lines.joined(separator: "\n")
        return response
    }

    /// Probes `tab` a moment after a load finishes or the URL changes without a load, so the 1Password button and the
    /// next reply know of a sign-in page that no agent command looked at. A newer load or move drops this probe.
    func probeLoginSoon(_ tab: Tab) {
        tab.loginProbe?.cancel()
        tab.loginProbe = Task { [weak self, weak tab] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, let tab, !Task.isCancelled, !tab.isClosed, tab.isAttached, !tab.isFrozen, tab.dialog == nil,
                  !tab.isLoading else { return }
            let url = tab.url
            let dom = await self.loginSignals(tab)
            guard !Task.isCancelled, !tab.isLoading, tab.url == url else { return }
            tab.loginVerdict = LoginDetector.evaluate(requestedURL: nil, finalURL: url, httpStatus: tab.httpStatus, dom: dom)
        }
    }

    /// The probe's signals from the main frame, joined with those of each frame big enough to hold a login form
    /// (an embedded sign-in iframe). The main frame alone says whether the page has much content of its own.
    private func loginSignals(_ tab: Tab) async -> DOMLoginSignals {
        func probe(_ frame: FrameHandle?) async -> DOMLoginSignals? {
            let script = frame == nil ? LoginDetector.probeScript
                : "((innerWidth < 120 || innerHeight < 80) ? null : \(LoginDetector.probeScript))"
            guard let json = try? await tab.cdp.evaluate(script, in: frame, timeout: .seconds(3)),
                  let signals = try? JSONDecoder().decode(DOMLoginSignals.self, from: Data(json.utf8)) else { return nil }
            return signals
        }
        var signals = await probe(nil) ?? DOMLoginSignals()
        let frames = (try? await tab.cdp.frames()) ?? []
        for frame in frames.prefix(10) {
            guard let inner = await probe(frame) else { continue }
            signals.hasVisiblePasswordInput = signals.hasVisiblePasswordInput || inner.hasVisiblePasswordInput
            signals.hasCurrentPasswordAutocomplete = signals.hasCurrentPasswordAutocomplete || inner.hasCurrentPasswordAutocomplete
            signals.hasNewPasswordAutocomplete = signals.hasNewPasswordAutocomplete || inner.hasNewPasswordAutocomplete
            signals.hasOTPInput = signals.hasOTPInput || inner.hasOTPInput
            signals.hasWebAuthnInput = signals.hasWebAuthnInput || inner.hasWebAuthnInput
            signals.hasTwoStepEmailForm = signals.hasTwoStepEmailForm || inner.hasTwoStepEmailForm
            signals.hasSSOWall = signals.hasSSOWall || inner.hasSSOWall
            signals.hasLoginModal = signals.hasLoginModal || inner.hasLoginModal
            signals.isSignupOrPasswordChange = signals.isSignupOrPasswordChange || inner.isSignupOrPasswordChange
        }
        return signals
    }
}
