import AutowebCore
import Foundation

/// open, goto, back, forward, reload and history.
extension Browser {
    /// The workspace's current tab for a command that acts on it. A move since the last reply becomes an event.
    func currentTab(_ request: Request) throws -> (workspace: Workspace, tab: Tab) {
        let workspace = try existingWorkspace(request)
        guard let tab = workspace.currentTab else {
            throw Failure("workspace \(workspace.name) has no current tab; open one with: autoweb -w \(workspace.name) tab new [url]")
        }
        noteMove(tab)
        return (workspace, tab)
    }

    /// A tab that went somewhere between commands (a late script redirect, a person's click) would otherwise leave
    /// the agent acting on a page it never saw.
    func noteMove(_ tab: Tab) {
        if let last = tab.lastCommandURL, !Self.sameURL(last, tab.url) {
            tab.events.append("tab moved from \(last) to \(tab.url) since the last command")
        }
    }

    func open(_ request: Request) async throws -> Response {
        let target = try request.args.first.map(Address.url)
        let workspace = request.command == "goto" ? try existingWorkspace(request) : try existingOrNewWorkspace(request)
        let headers = try Self.headers(request)
        guard let target else {
            if !headers.isEmpty || request.options["basic-auth-user"] != nil {
                throw Failure("--header and --basic-auth need a url")
            }
            return try await openBlank(request, in: workspace)
        }
        let login = try Self.login(request, for: target)
        let url = target.absoluteString

        let tab: Tab
        let session: TabSession
        if let current = workspace.currentTab {
            tab = current
            noteMove(tab)
            display(tab)
            session = try await bootstrapSession(for: tab)
        } else {
            // Start blank so DevTools (Runtime, Network, Fetch, and deferred storage seeding) attaches before the first request.
            tab = openBlankTab(in: workspace)
            display(tab)
            session = try await bootstrapTab(tab)
        }
        // An earlier open's headers must not ride along on this load.
        await clearExtraHeaders(session)
        if let login {
            try await session.cdp.fetch.authorize(origin: login.origin, value: login.authorization)
        }
        if !headers.isEmpty {
            session.cdp.hasPendingExtraHeaders = true
            _ = try await session.cdp.send("Network.setExtraHTTPHeaders", ["headers": headers])
        }
        tab.load(url)
        let outcome = await tab.waitForLoad(timeout: .seconds(loadSeconds(request)))
        // The headers were for this load alone. A dialog that interrupted the load blocks the clear; the flag stays
        // set, and the next command clears them once the dialog is answered.
        await clearExtraHeaders(session)
        noteRedirect(tab, asked: url, outcome)
        // Chrome ends a load the site answered with 401 as ERR_INVALID_AUTH_CREDENTIALS.
        if case .failed(-338, _)? = outcome {
            session.httpStatus = 401
            let why = login.map { "\($0.origin) refused the --basic-auth login for \($0.user) (HTTP 401)" }
                ?? "\(url) asks for an HTTP login; give one with: autoweb goto '\(url)' --basic-auth USER --secret-cmd CMD"
            return .failure(why, sections: (await context(tab, in: workspace)))
        }
        return await loadResponse(outcome, tab, in: workspace, request)
    }

    /// Clears the extra headers an earlier `open --header` left on the tab. The flag drops only when Chrome took the
    /// clear: a dialog fails the call, and the headers would otherwise stay on every request, to any site.
    /// Network stays enabled, so `net` recording continues.
    func clearExtraHeaders(_ session: TabSession) async {
        guard session.cdp.hasPendingExtraHeaders, !session.cdp.blockedByDialog else { return }
        if (try? await session.cdp.send("Network.setExtraHTTPHeaders", ["headers": [String: String]()], timeout: .seconds(5))) != nil {
            session.cdp.hasPendingExtraHeaders = false
        }
    }

    /// `open` without a URL: the workspace's current tab as it is, or a blank one.
    private func openBlank(_ request: Request, in workspace: Workspace) async throws -> Response {
        let tab: Tab
        if let current = workspace.currentTab {
            tab = current
            noteMove(tab)
        } else {
            tab = openBlankTab(in: workspace)
        }
        display(tab)
        return await pageResponse(tab, in: workspace, request, waitForLoad: false)
    }

    private func noteRedirect(_ tab: Tab, asked: String, _ outcome: LoadOutcome?) {
        guard outcome == .finished, !Self.sameURL(asked, tab.url) else { return }
        tab.events.append("redirected from \(asked) to \(tab.url)")
    }

    /// `--basic-auth` as the header it becomes, for the URL's origin alone. CEF never asks this app for a site's
    /// login, so the tab sends it before the site asks.
    private static func login(_ request: Request, for url: URL) throws -> (user: String, origin: String, authorization: String)? {
        guard let user = request.options["basic-auth-user"] else { return nil }
        guard let password = request.options["basic-auth-password"] else {
            throw Failure("--basic-auth needs a password: user:pass, or --secret-cmd/--secret-file")
        }
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), let host = url.host,
              let origin = Address.webOrigin(scheme: scheme, host: host, port: url.port) else {
            throw Failure("--basic-auth needs an http or https URL")
        }
        return (user, origin, "Basic " + Data("\(user):\(password)".utf8).base64EncodedString())
    }

    /// `--header 'Name: Value'` lines as CDP's header object; repeated names join with a comma, as HTTP allows.
    private static func headers(_ request: Request) throws -> [String: String] {
        var headers: [String: String] = [:]
        for line in CLIParser.decodeHeaders(request.options["headers"]) {
            guard let colon = line.firstIndex(of: ":") else { throw Failure("--header must be 'Name: Value'") }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = headers[name].map { "\($0), \(value)" } ?? value
        }
        return headers
    }

    /// Whether two URLs name the same page: Chrome writes `http://host/` where the agent may have typed `http://host`.
    static func sameURL(_ a: String, _ b: String) -> Bool {
        func normalized(_ text: String) -> String {
            guard var parts = URLComponents(string: text) else { return text }
            parts.scheme = parts.scheme?.lowercased()
            parts.host = parts.host?.lowercased()
            if parts.host != nil, parts.path.isEmpty { parts.path = "/" }
            return parts.string ?? text
        }
        return a == b || normalized(a) == normalized(b)
    }

    // MARK: History

    /// back, forward and reload: one step, then the load it starts.
    func step(_ request: Request) async throws -> Response {
        let (workspace, tab) = try currentTab(request)
        switch request.command {
        case "back":
            guard tab.canGoBack else { throw Failure("tab \(tab.id) has no earlier page to go back to; autoweb history lists the way") }
            tab.beginLoadWait()
            tab.view?.goBack()
        case "forward":
            guard tab.canGoForward else { throw Failure("tab \(tab.id) has no later page to go forward to; autoweb history lists the way") }
            tab.beginLoadWait()
            tab.view?.goForward()
        default:
            tab.beginLoadWait()
            tab.view?.reloadIgnoringCache(false)
        }
        let outcome = await tab.waitForNavigation(timeout: .seconds(loadSeconds(request)))
        return await loadResponse(outcome, tab, in: workspace, request)
    }

    /// The tab's back-forward list around the current entry: `*` marks it, and each entry has its distance from it
    /// (-1 is where back leads).
    func history(_ request: Request) async throws -> Response {
        let (workspace, tab) = try currentTab(request)
        let session = try tab.loadedSession()
        let limit = try Self.maxResults(request, default: 10)
        let reply = try await session.cdp.send("Page.getNavigationHistory")
        let entries = reply["entries"] as? [JSONObject] ?? []
        let current = reply["currentIndex"] as? Int ?? 0
        guard !entries.isEmpty else {
            return await tabReply([Section("History", "(empty: the tab has loaded nothing)", format: .lines)], tab: tab, in: workspace)
        }
        var lower = max(0, current - (limit - 1) / 2)
        let upper = min(entries.count, lower + limit)
        lower = max(0, upper - limit)
        var lines = (lower..<upper).map { index -> String in
            let entry = entries[index]
            let offset = index - current
            let title = (entry["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "(untitled)"
            return "\(index == current ? "*" : " ") \(offset > 0 ? "+" : "")\(offset): \(title) <\(entry["url"] as? String ?? "")>"
        }
        let left = [lower > 0 ? "\(lower) earlier" : nil, upper < entries.count ? "\(entries.count - upper) later" : nil].compactMap { $0 }
        if !left.isEmpty {
            lines.append("- (\(left.joined(separator: " and ")) not shown; --max-results \(entries.count) shows all)")
        }
        return await tabReply([Section("History", lines.joined(separator: "\n"), format: .lines)], tab: tab, in: workspace)
    }

    static func maxResults(_ request: Request, default value: Int) throws -> Int {
        guard let text = request.options["max-results"] else { return value }
        guard let number = Int(text), number > 0 else { throw Failure("--max-results must be a whole number above 0") }
        return number
    }

    // MARK: Load replies

    func pageResponse(_ tab: Tab, in workspace: Workspace, _ request: Request, waitForLoad: Bool,
                      answer: [Section] = []) async -> Response {
        if waitForLoad {
            return await loadResponse(await tab.waitForLoad(timeout: .seconds(loadSeconds(request))), tab, in: workspace, request, answer: answer)
        }
        if await tab.waitForAttach(timeout: Self.closeTimeout) == false {
            return .failure("tab \(tab.id) closed before it opened")
        }
        return await tabReply(answer, tab: tab, in: workspace)
    }

    /// How a load the command waited for ended, as the reply says it.
    func loadResponse(_ outcome: LoadOutcome?, _ tab: Tab, in workspace: Workspace, _ request: Request,
                      answer: [Section] = []) async -> Response {
        switch outcome {
        case .finished?:
            return await tabReply(answer, tab: tab, in: workspace)
        case .failed(let code, let text)?:
            return .failure("could not load \(tab.url): \(text) (\(code))", sections: await context(tab, in: workspace))
        case .closed?:
            return .failure("tab \(tab.id) closed while it loaded")
        case .dialog?:
            return await dialogResponse(tab, in: workspace, answer: answer)
        case nil:
            let note = "the page was still loading after \(loadSeconds(request)) s"
            return await tabReply(answer, tab: tab, in: workspace, note: note)
        }
    }

    /// How long a load may take: just under the CLI's --timeout, so the reply comes before the CLI gives up.
    func loadSeconds(_ request: Request) -> Int {
        request.timeout.map { max(1, $0 - 1) } ?? Self.defaultLoadSeconds
    }
}
