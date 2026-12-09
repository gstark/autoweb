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
        let old = Self.loginLines(tab.loginVerdict)
        let dom = await loginSignals(tab)
        tab.loginVerdict = LoginDetector.evaluate(requestedURL: requested, finalURL: tab.url, httpStatus: tab.httpStatus, dom: dom)

        var response = response
        var lines = response.sections[index].text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        lines.removeAll { old.contains($0) }
        lines += Self.loginLines(tab.loginVerdict)
        response.sections[index].text = lines.joined(separator: "\n")
        return response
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
