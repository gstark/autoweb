import Darwin
import Foundation

// Several browsers in one window on separate request contexts: switching without activation, cookie and storage
// isolation, a live proxy that fails closed, and persistence across a restart.
// A = persistent:alpha (browsers a1 and a2), B = ephemeral:beta (browser b1).
func runProfileSuite(appPath: String, appID: String) {
    print("== profiles")
    let tempBase = "/tmp/aw-profiles-\(getpid())"
    let root = "\(tempBase)/root"
    let first = AppInstance(appPath: appPath, bundleID: appID, root: root)
    let second = AppInstance(appPath: appPath, bundleID: appID, root: root, logName: "stderr-restart.log")
    var clients: [CDPClient] = []
    defer {
        clients.forEach { $0.close() }
        first.forceKill()
        second.forceKill()
        removeTempDir(tempBase)
    }

    let origin: TestHTTPServer
    let proxy: TestHTTPServer
    do {
        origin = try makeOriginServer()
        proxy = try makeProxyServer()
    } catch {
        fail("test-servers", "\(error)")
        return
    }
    defer {
        _ = origin.stop()
        _ = proxy.stop()
    }
    let exampleURL = "http://example.com/"
    func originURL(_ id: String) -> String { "http://127.0.0.1:\(origin.port)/?b=\(id)" }

    let sampler = FrontmostSampler()
    sampler.record(frontmostASN())
    let tracker = WindowTracker()
    sampler.start()

    var current = first
    func sample(_ stage: String) {
        tracker.sample(stage: stage, appPIDs: current.pids())
    }

    func connectMain(_ app: AppInstance) -> CDPClient? {
        guard let ws = waitForPageWebSocket(port: app.cdpPort, timeout: 15.0, matching: { $0.hasPrefix("https://example.com") }) else {
            return nil
        }
        let client = CDPClient(wsURL: ws)
        clients.append(client)
        return client.waitFor("document.readyState === 'complete'", timeout: 15.0) ? client : nil
    }

    // Opens one browser through the control channel and connects to its page target.
    func open(_ app: AppInstance, _ id: String, _ profile: String) -> (CDPClient?, String?) {
        let url = originURL(id)
        let reply = app.control("open \(id) \(profile) \(url)")
        guard reply == "ok" else {
            return (nil, "open \(id) \(profile): \(reply)")
        }
        guard let ws = waitForPageWebSocket(port: app.cdpPort, timeout: 10.0, matching: { $0 == url }) else {
            return (nil, "no CDP page target for \(url) within 10 s")
        }
        let client = CDPClient(wsURL: ws)
        clients.append(client)
        guard client.waitFor("document.readyState === 'complete' && document.title === 'origin'", timeout: 10.0) else {
            return (nil, "\(id) did not load \(url) (title '\(client.string("document.title"))')")
        }
        return (client, nil)
    }

    // Returns Page.navigate's errorText, if any.
    func navigate(_ client: CDPClient, _ url: String) -> String? {
        do {
            let res = try client.call("Page.navigate", params: ["url": url], timeout: 15.0)
            return res["errorText"] as? String
        } catch {
            return "\(error)"
        }
    }

    func showsTitle(_ client: CDPClient, _ title: String) -> Bool {
        client.waitFor("document.readyState === 'complete' && document.title === \(String(reflecting: title))", timeout: 15.0)
    }

    if let error = first.launch() {
        _ = sampler.stop()
        fail("launch", error)
        return
    }
    guard let mainClient = connectMain(first) else {
        _ = sampler.stop()
        fail("launch", "the main browser did not load https://example.com within 15 s")
        return
    }
    sample("after-launch")

    // 1. Three browsers open on two profiles, each a new CDP page target.
    var browsers: [String: CDPClient] = ["main": mainClient]
    var openFailures: [String] = []
    for (id, profile) in [("a1", "persistent:alpha"), ("a2", "persistent:alpha"), ("b1", "ephemeral:beta")] {
        let (client, error) = open(first, id, profile)
        if let client {
            browsers[id] = client
        } else if let error {
            openFailures.append(error)
        }
    }
    let pageCount = pageTargets(port: first.cdpPort).count
    if openFailures.isEmpty, pageCount != 4 {
        openFailures.append("expected 4 page targets, found \(pageCount)")
    }
    check("profiles-open", openFailures.isEmpty ? nil : openFailures.joined(separator: "; "))
    sample("after-open")

    guard let a1 = browsers["a1"], let a2 = browsers["a2"], let b1 = browsers["b1"] else {
        for name in ["profile-switch-no-activation", "cookie-isolation", "profile-shared-storage", "proxy-live",
                     "proxy-fail-closed", "proxy-removed-live"] {
            fail(name, "skipped because profiles-open failed")
        }
        check("graceful-quit-multi", first.quit())
        fail("persistent-cookie-restart", "skipped because profiles-open failed")
        reportWindowNeverRaised(tracker)
        reportNeverFrontmost(sampler: sampler, appID: appID, asns: [first.asn])
        return
    }

    // 2. show switches the visible browser; the others report hidden. Neither activates the app nor raises the window.
    var switchFailures: [String] = []
    for shown in ["a1", "b1", "main"] {
        let reply = first.control("show \(shown)")
        if reply != "ok" {
            switchFailures.append("show \(shown): \(reply)")
            continue
        }
        let deadline = Date().addingTimeInterval(5.0)
        var states: [String: String] = [:]
        repeat {
            states = browsers.mapValues { $0.string("document.visibilityState") }
            let settled = states.allSatisfy { id, state in state == (id == shown ? "visible" : "hidden") }
            if settled { break }
            usleep(100_000)
        } while Date() < deadline
        let wrong = states.filter { id, state in state != (id == shown ? "visible" : "hidden") }
        if !wrong.isEmpty {
            switchFailures.append("after show \(shown): \(states.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
        }
        sample("after-show-\(shown)")
    }
    check("profile-switch-no-activation", switchFailures.isEmpty ? nil : switchFailures.joined(separator: "; "))

    // 3. Cookies are shared inside profile A and isolated from profile B.
    do {
        _ = try a1.evaluate("document.cookie = 'pa=1; max-age=3600'")
        _ = try b1.evaluate("document.cookie = 'pb=1; max-age=3600'")
        let sees = { (client: CDPClient, yes: String, no: String) in
            client.waitFor("document.cookie.includes('\(yes)=1') && !document.cookie.includes('\(no)=1')", timeout: 3.0)
        }
        var failures: [String] = []
        for (id, client, yes, no) in [("a1", a1, "pa", "pb"), ("a2", a2, "pa", "pb"), ("b1", b1, "pb", "pa")]
            where !sees(client, yes, no) {
            failures.append("\(id) cookies '\(client.string("document.cookie"))', expected \(yes) without \(no)")
        }
        check("cookie-isolation", failures.isEmpty ? nil : failures.joined(separator: "; "))
    } catch {
        fail("cookie-isolation", "\(error)")
    }

    // 4. localStorage is shared at once between two browsers of profile A and absent from profile B.
    do {
        _ = try a1.evaluate("localStorage.setItem('k', 'v')")
        var failures: [String] = []
        if !a2.waitFor("localStorage.getItem('k') === 'v'", timeout: 2.0) {
            failures.append("a2 reads k=\(a2.string("String(localStorage.getItem('k'))"))")
        }
        if !b1.waitFor("localStorage.getItem('k') === null", timeout: 1.0) {
            failures.append("b1 reads k=\(b1.string("String(localStorage.getItem('k'))"))")
        }
        check("profile-shared-storage", failures.isEmpty ? nil : failures.joined(separator: "; "))
    } catch {
        fail("profile-shared-storage", "\(error)")
    }

    // The HTTP cache would answer a repeat of example.com without asking the proxy, so the checks below turn it off.
    for client in [a1, b1] {
        _ = try? client.call("Network.enable")
        _ = try? client.call("Network.setCacheDisabled", params: ["cacheDisabled": true])
    }

    // 5. A proxy set live on profile B routes b1 at once, and leaves profile A direct.
    let proxyLive: String? = {
        let a1Error = navigate(a1, exampleURL)
        let b1Error = navigate(b1, exampleURL)
        if !showsTitle(a1, "Example Domain") || !showsTitle(b1, "Example Domain") {
            return "\(exampleURL) is not reachable direct over plain HTTP; this check needs the internet "
                + "(a1: \(a1Error ?? "'\(a1.string("document.title"))'"), b1: \(b1Error ?? "'\(b1.string("document.title"))'"))"
        }
        let reply = first.control("proxy ephemeral:beta http://127.0.0.1:\(proxy.port)")
        if reply != "ok" {
            return "proxy ephemeral:beta: \(reply)"
        }
        _ = navigate(b1, exampleURL)
        if !showsTitle(b1, "via-proxy") {
            return "b1 shows '\(b1.string("document.title"))' at \(b1.string("location.href")), expected via-proxy; proxy saw \(proxy.requests)"
        }
        if !proxy.requests.contains("proxy GET \(exampleURL)") {
            return "the proxy did not record GET \(exampleURL): \(proxy.requests)"
        }
        _ = navigate(a1, exampleURL)
        if !showsTitle(a1, "Example Domain") {
            return "a1 (profile A) shows '\(a1.string("document.title"))', expected Example Domain"
        }
        return nil
    }()
    check("proxy-live", proxyLive)
    print("NOTE the proxy saw \(proxy.requests)")

    // 6. With the proxy down, b1's load fails with ERR_PROXY_CONNECTION_FAILED and never goes direct.
    let b1ID: String? = {
        let pattern = #"autoweb: load-end browser=(\d+) status=\d+ url=http://127\.0\.0\.1:\d+/\?b=b1\b"#
        let text = first.log()
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[range])
    }()
    let failClosed: String? = {
        guard let b1ID else {
            return "no 'autoweb: load-end browser=<n> ... ?b=b1' line in the log to learn b1's browser id"
        }
        guard proxy.stop() else {
            return "the stopped proxy port \(proxy.port) still accepts connections"
        }
        let offset = first.log().count
        let navError = navigate(b1, exampleURL)
        let errorLine = "autoweb: load-error browser=\(b1ID) code=-130 "
        guard first.waitForLog(timeout: 15.0, { String($0.dropFirst(offset)).contains(errorLine) }) != nil else {
            let lines = String(first.log().dropFirst(offset)).split(separator: "\n").filter { $0.contains("browser=\(b1ID) ") }
            return "no '\(errorLine.trimmingCharacters(in: .whitespaces))' line (Page.navigate errorText: \(navError ?? "none"); b1 lines: \(lines))"
        }
        // Give a direct fallback, if Chrome made one, time to load.
        usleep(1_500_000)
        let shown = b1.string("document.title + ' | ' + (document.body ? document.body.innerText : '')")
        if shown.contains("Example Domain") {
            return "b1 shows Example Domain after the proxy failed: Chrome went direct"
        }
        if String(first.log().dropFirst(offset)).contains("autoweb: load-end browser=\(b1ID) status=200 url=\(exampleURL)") {
            return "b1 logged a 200 load of \(exampleURL) after the proxy failed"
        }
        return nil
    }()
    check("proxy-fail-closed", failClosed)

    // 7. Removing the proxy live sends b1 direct again.
    let removed: String? = {
        let reply = first.control("proxy ephemeral:beta direct")
        if reply != "ok" {
            return "proxy ephemeral:beta direct: \(reply)"
        }
        let navError = navigate(b1, exampleURL)
        if !showsTitle(b1, "Example Domain") {
            return "b1 shows '\(b1.string("document.title"))' (Page.navigate errorText: \(navError ?? "none"))"
        }
        return nil
    }()
    check("proxy-removed-live", removed)
    sample("after-proxy")

    // 8. SIGTERM closes every browser and shuts CEF down.
    clients.forEach { $0.close() }
    clients.removeAll()
    check("graceful-quit-multi", first.quit())
    // A hung first instance would hold the root's process singleton lock and swallow the relaunch.
    first.forceKill()

    // 9. Profile A's persistent cookie survives a restart; profile B's does not.
    current = second
    let restart: String? = {
        if let error = second.launch() {
            return "relaunch: \(error)"
        }
        guard connectMain(second) != nil else {
            return "the relaunched main browser did not load https://example.com within 15 s"
        }
        sample("after-restart")
        let (a1Again, a1Error) = open(second, "a1", "persistent:alpha")
        let (b1Again, b1Error) = open(second, "b1", "ephemeral:beta")
        guard let a1Again, let b1Again else {
            return [a1Error, b1Error].compactMap { $0 }.joined(separator: "; ")
        }
        var failures: [String] = []
        if !a1Again.waitFor("document.cookie.includes('pa=1')", timeout: 3.0) {
            failures.append("a1 cookies after restart '\(a1Again.string("document.cookie"))', expected pa=1")
        }
        if b1Again.string("document.cookie").contains("pb=1") {
            failures.append("b1 kept pb=1 across a restart in an ephemeral profile")
        }
        sample("after-restart-open")
        clients.forEach { $0.close() }
        clients.removeAll()
        if let error = second.quit() {
            failures.append("second quit: \(error)")
        }
        return failures.isEmpty ? nil : failures.joined(separator: "; ")
    }()
    check("persistent-cookie-restart", restart)

    // Profile A lives under root_cache_path; profile B never touches the disk.
    let dirs: String? = {
        var isDir: ObjCBool = false
        let alpha = "\(root)/cef/profile-alpha"
        guard FileManager.default.fileExists(atPath: alpha, isDirectory: &isDir), isDir.boolValue else {
            return "\(alpha) does not exist"
        }
        // The app creates the directory itself; CEF filling it shows the profile really lives there.
        if (try? FileManager.default.contentsOfDirectory(atPath: alpha))?.isEmpty != false {
            return "\(alpha) is empty: CEF kept profile A in memory"
        }
        let betas = (FileManager.default.subpaths(atPath: root) ?? []).filter { ($0 as NSString).lastPathComponent == "beta" }
        return betas.isEmpty ? nil : "found beta paths under \(root): \(betas)"
    }()
    check("profile-dirs", dirs)

    reportWindowNeverRaised(tracker)
    reportNeverFrontmost(sampler: sampler, appID: appID, asns: [first.asn, second.asn])
}
