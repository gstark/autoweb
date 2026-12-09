import AutowebCore
import Foundation

/// A running command whose reply may show a sign-in wall, and the workspace's current tab and URL when it started.
struct LoginProbeRequest {
    let request: Request
    let probe: CommandDescriptor.LoginProbe
    let before: (tab: Tab, url: String)?
}

/// After a command that shows the agent a page, autoweb looks for a sign-in wall (a password form, a two-step email
/// form, a code prompt, a redirect to a login path or an identity provider, an HTTP 401 or 403) and says so in the
/// `### Page` section, with a note that hands the sign-in to the person through `autoweb ask`.
extension Browser {
    /// The `- Login:` and `- Note:` lines for the Page section; none when the page needs no sign-in.
    static func loginLines(_ verdict: LoginVerdict) -> [String] {
        [verdict.pageLine, verdict.noteLine].compactMap { $0 }
    }

    /// Probes the workspace's current tab for the running command's reply, once, before the Page section is written.
    /// Another tab's context (`tab close` showing the tab left current) keeps its last verdict.
    func refreshLoginVerdict(_ tab: Tab, in workspace: Workspace) async {
        guard let pending = pendingLoginProbes[workspace.name], tab === workspace.currentTab else { return }
        pendingLoginProbes[workspace.name] = nil
        guard let session = tab.liveSession, session.dialog == nil else { return }
        let before = pending.before
        let moved = before.map { $0.tab !== tab || !Self.sameURL($0.url, tab.url) } ?? true
        guard pending.probe == .always || (pending.probe == .onMove && moved) else { return }

        var requested: String?
        if ["open", "goto", "tab new"].contains(pending.request.command) {
            requested = pending.request.args.first.flatMap { try? Address.url($0).absoluteString }
        } else {
            requested = before?.tab === tab ? before?.url : nil
        }
        // A command that stays on the page an earlier command was redirected to keeps that redirect.
        if requested.map({ Self.sameURL($0, tab.url) }) ?? true, let saved = savedRequest(session, for: tab.url) {
            requested = saved
        }
        // This probe knows the requested URL, so it replaces a pending probe after a load.
        session.loginProbe?.cancel()
        let dom = await loginSignals(session)
        tab.loginVerdict = LoginDetector.evaluate(requestedURL: requested, finalURL: tab.url, httpStatus: session.httpStatus, dom: dom)
        if let requested { session.loginRequestedURL = (requested, tab.url) }
    }

    /// Probes `tab` a moment after a load finishes or the URL changes without a load, so the 1Password button and the
    /// next reply know of a sign-in page that no agent command looked at. A newer load or move drops this probe.
    func probeLoginSoon(_ tab: Tab) {
        guard let session = tab.session else { return }
        session.loginProbe?.cancel()
        session.loginProbe = Task { [weak self, weak tab, weak session] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, let tab, let session, !Task.isCancelled, tab.liveSession === session, session.dialog == nil,
                  !tab.isLoading else { return }
            let url = tab.url
            let dom = await self.loginSignals(session)
            guard !Task.isCancelled, !tab.isLoading, tab.url == url else { return }
            tab.loginVerdict = LoginDetector.evaluate(requestedURL: self.savedRequest(session, for: url), finalURL: url,
                                                      httpStatus: session.httpStatus, dom: dom)
        }
    }

    /// The address an agent command asked for when it ended on `url`, so a redirect to a login page stays one.
    private func savedRequest(_ session: TabSession, for url: String) -> String? {
        guard let saved = session.loginRequestedURL, Self.sameURL(saved.finalURL, url) else { return nil }
        return saved.requested
    }

    /// The probe's signals from the main frame, joined with those of each frame big enough to hold a login form
    /// (an embedded sign-in iframe), as `DOMLoginSignals.merging(iframe:)` says.
    private func loginSignals(_ session: TabSession) async -> DOMLoginSignals {
        func probe(_ frame: FrameHandle?) async -> DOMLoginSignals? {
            let script = frame == nil ? LoginDetector.probeScript
                : "((innerWidth < 120 || innerHeight < 80) ? null : \(LoginDetector.probeScript))"
            guard let json = try? await session.cdp.evaluate(script, in: frame, timeout: .seconds(3)),
                  let signals = try? JSONDecoder().decode(DOMLoginSignals.self, from: Data(json.utf8)) else { return nil }
            return signals
        }
        var signals = await probe(nil) ?? DOMLoginSignals()
        let frames = (try? await session.cdp.frames()) ?? []
        for frame in frames.prefix(10) {
            guard let inner = await probe(frame) else { continue }
            signals = signals.merging(iframe: inner)
        }
        return signals
    }
}
