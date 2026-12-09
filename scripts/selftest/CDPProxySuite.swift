import Darwin
import Foundation

// The local CDP proxy and installed extensions, through the product path: the autoweb CLI launches the app itself,
// with no AUTOWEB_TEST_CDP_PORT, so CEF's debugging port is one only the proxy knows.
//   1. cdp.json, cdp url, cdp targets, cdp call, the proxy's /json/list, its Host check and its refusals.
//   2. Playwright's connectOverCDP through the proxy reads, clicks, calls page.bringToFront() and disconnects, and
//      Autoweb never comes to the front.
//   3. ext load stages a copy, the extension runs after a restart in a persistent profile and not in an ephemeral one,
//      and ext remove deletes the copy.
func runCDPProxySuite(_ args: SuiteArgs) {
    let ctx = SelftestContext(name: "cdp-proxy", appPath: args.appPath, appID: args.appID)
    defer { ctx.cleanup() }
    let root = ctx.root
    let tempBase = ctx.tempBase

    let origin: TestHTTPServer
    do {
        origin = try makeOriginServer(testPagePath: args.testPagePath)
    } catch {
        fail("test-servers", "\(error)")
        return
    }
    defer { _ = origin.stop() }
    func at(_ path: String) -> String { "http://127.0.0.1:\(origin.port)\(path)" }

    // SelftestCLI drops AUTOWEB_TEST_CDP_PORT and AUTOWEB_TEST_LOAD_EXTENSION with the rest of AUTOWEB_*.
    let cli = ctx.cli()
    func sample(_ stage: String) { ctx.sample(stage) }

    // MARK: 1. The proxy and the CLI commands

    let pageURL = at("/testpage?b=pw")
    let opened = cli.run("-w", "pw", "open", pageURL)
    let pid = ctx.learnASN()
    sample("after-launch")
    guard opened.status == 0, let pid else {
        fail("launch", "open exited \(opened.status): \(opened.stderr)")
        ctx.finish()
        return
    }

    let stateFile = "\(root)/cdp.json"
    var state: [String: Any] = [:]
    waitUntil(timeout: 15) {
        guard let data = FileManager.default.contents(atPath: stateFile),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], object["wsUrl"] != nil else {
            return false
        }
        state = object
        return true
    }
    let proxyPort = state["port"] as? Int ?? 0
    let proxyURL = "http://127.0.0.1:\(proxyPort)"
    check("cdp-json-private", {
        guard proxyPort > 0 else { return "no cdp.json with port and wsUrl within 15 s: \(readFileText(stateFile))" }
        guard fileMode(stateFile) == 0o600 else { return "cdp.json has mode \(octal(fileMode(stateFile))), not 600" }
        guard state["url"] as? String == proxyURL else { return "url is \(state["url"] ?? "missing")" }
        guard (state["wsUrl"] as? String)?.hasPrefix("ws://127.0.0.1:\(proxyPort)/devtools/browser/") == true else {
            return "wsUrl is \(state["wsUrl"] ?? "missing")"
        }
        return nil
    }())

    // Both CEF's debugging server and the proxy listen on loopback only.
    check("cdp-loopback-only", {
        let lsof = runProcess("/usr/sbin/lsof", ["-nP", "-a", "-p", "\(pid)", "-iTCP", "-sTCP:LISTEN"])
        let names = lsof.stdout.split(separator: "\n").dropFirst().compactMap { line in
            line.split(separator: " ").first { $0.contains(":") && !$0.hasPrefix("0x") }.map(String.init)
        }
        guard names.count >= 2 else { return "expected the proxy and CEF's port to listen, lsof shows: \(lsof.stdout)" }
        let open = names.filter { !$0.hasPrefix("127.0.0.1:") && !$0.hasPrefix("[::1]:") }
        guard names.contains("127.0.0.1:\(proxyPort)") else { return "the proxy port is not among \(names)" }
        return open.isEmpty ? nil : "listening beyond loopback: \(open)"
    }())

    let urlReply = cli.run("-w", "pw", "--raw", "cdp", "url")
    check("cdp-url", urlReply.status == 0 && urlReply.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == proxyURL
        ? nil : "cdp url printed '\(urlReply.stdout)' (stderr '\(urlReply.stderr)'), expected \(proxyURL)")
    let urlJSON = cli.run("-w", "pw", "--json", "cdp", "url")
    let pageWS = ((try? JSONSerialization.jsonObject(with: Data(urlJSON.stdout.utf8))) as? [String: Any])
        .flatMap { $0["cdp"] as? [String: Any] }?["page"] as? String
    check("cdp-url-page", pageWS?.hasPrefix("ws://127.0.0.1:\(proxyPort)/devtools/page/") == true
        ? nil : "cdp url --json gave no page WebSocket: \(urlJSON.stdout)")

    let targets = cli.run("-w", "pw", "cdp", "targets")
    check("cdp-targets", targets.status == 0 && targets.stdout.contains("(current) in pw: target ")
        && targets.stdout.contains(pageURL) && !targets.stdout.contains("target unknown")
        ? nil : "cdp targets printed '\(targets.stdout)' (stderr '\(targets.stderr)')")

    let call = cli.run("-w", "pw", "--raw", "cdp", "call", "Runtime.evaluate", #"{"expression":"1+1"}"#)
    check("cdp-call", call.status == 0 && call.stdout.contains(#""value":2"#)
        ? nil : "cdp call printed '\(call.stdout)' (stderr '\(call.stderr)')")

    check("proxy-json-list-workspace", {
        let mine = httpJSON(port: proxyPort, path: "/json/list?workspace=pw") as? [[String: Any]] ?? []
        let other = httpJSON(port: proxyPort, path: "/json/list?workspace=nobody") as? [[String: Any]]
        guard mine.count == 1, let page = mine.first else { return "workspace pw lists \(mine.count) targets: \(mine)" }
        guard page["autowebWorkspace"] as? String == "pw", page["autowebTabId"] as? Int != nil,
              page["url"] as? String == pageURL else { return "unexpected target \(page)" }
        guard (page["webSocketDebuggerUrl"] as? String) == pageWS else {
            return "its webSocketDebuggerUrl \(page["webSocketDebuggerUrl"] ?? "nil") is not cdp url's \(pageWS ?? "nil")"
        }
        return other?.isEmpty == true ? nil : "workspace nobody lists \(other.map { "\($0)" } ?? "no JSON")"
    }())

    check("proxy-checks-host", {
        let foreign = rawHTTP(port: proxyPort, "GET /json/version HTTP/1.1\r\nHost: attacker.example\r\n\r\n")
        let local = rawHTTP(port: proxyPort, "GET /json/version HTTP/1.1\r\nHost: localhost:\(proxyPort)\r\n\r\n")
        let activate = rawHTTP(port: proxyPort, "GET /json/activate/x HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
        guard foreign.hasPrefix("HTTP/1.1 403") else { return "a foreign Host got: \(foreign.prefix(80))" }
        guard local.hasPrefix("HTTP/1.1 200") else { return "Host localhost got: \(local.prefix(80))" }
        return activate.hasPrefix("HTTP/1.1 404") ? nil : "/json/activate got: \(activate.prefix(80))"
    }())

    // Through the proxy's browser WebSocket: an ordinary call reaches Chrome; Browser.close is refused.
    check("proxy-ws-relay", {
        guard let ws = (state["wsUrl"] as? String).flatMap(URL.init(string:)) else { return "no wsUrl" }
        let client = CDPClient(wsURL: ws)
        defer { client.close() }
        do {
            let version = try client.call("Browser.getVersion")
            guard version["product"] != nil else { return "Browser.getVersion gave \(version)" }
        } catch {
            return "Browser.getVersion: \(error)"
        }
        do {
            try client.call("Browser.close")
            return "Browser.close was not refused"
        } catch {
            return "\(error)".contains("Autoweb owns its browser") ? nil : "Browser.close: \(error)"
        }
    }())
    check("proxy-browser-close-kept-app", matchingPIDs(pattern: ctx.exePattern).contains(pid) ? nil : "Autoweb exited")
    sample("after-proxy-checks")

    // MARK: 2. Playwright through the proxy

    if let (node, script) = playwrightTools() {
        let btfSampler = FrontmostSampler()
        btfSampler.record(frontmostASN())
        btfSampler.start()
        let violationsBefore = ctx.tracker.violations.count
        let run = runPlaywright(node: node, script: script, config: [
            "endpoint": proxyURL,
            "pageUrl": pageURL,
            "steps": ["connect", "find-page", "title", "evaluate", "click", "bring-to-front", "disconnect"],
        ])
        run.logStderr("proxy")
        sample("after-playwright")
        // A negative check: a window that bringToFront wrongly raised needs a moment to reorder.
        usleep(150_000)
        sample("after-playwright-settle")
        let btfASNs = btfSampler.stop()
        let step = run.step, why = run.why
        check("pw-proxy-connect", step("connect") != nil && step("find-page") != nil
            ? nil : "connect: \(why("connect")); find-page: \(why("find-page"))")
        check("pw-proxy-read", {
            guard let title = step("title")?["title"] as? String else { return why("title") }
            guard let href = step("evaluate")?["href"] as? String else { return why("evaluate") }
            return title == "Autoweb Selftest" && href == pageURL ? nil : "title '\(title)', href '\(href)'"
        }())
        check("pw-proxy-click", {
            guard let click = step("click") else { return why("click") }
            return click["text"] as? String == "clicked" && click["isTrusted"] as? Bool == true ? nil : "click gave \(click)"
        }())
        check("pw-proxy-bring-to-front", {
            guard step("bring-to-front") != nil else { return why("bring-to-front") }
            if let asn = ctx.asns.last ?? nil, btfASNs.contains(where: { normalizedASN($0) == asn }) {
                return "Autoweb became the frontmost app around page.bringToFront()"
            }
            let raised = Array(ctx.tracker.violations.dropFirst(violationsBefore))
            return raised.isEmpty ? nil : "the window changed: \(raised.joined(separator: "; "))"
        }())
        check("pw-proxy-disconnect-keeps-tab", {
            guard step("disconnect") != nil else { return why("disconnect") }
            let tabs = cli.run("-w", "pw", "tab", "list")
            guard tabs.status == 0, tabs.stdout.contains(pageURL) else { return "tab list after disconnect: \(tabs.stdout) \(tabs.stderr)" }
            let again = cli.run("-w", "pw", "--raw", "eval", "document.getElementById('button').textContent")
            return again.stdout.contains("clicked") ? nil : "the page after disconnect: \(again.stdout) \(again.stderr)"
        }())
    }

    // MARK: 3. Installed extensions

    let source = "\(tempBase)/extension-source"
    let extensionID = "autoweb-selftest-extension"
    let staged = "\(root)/extensions/\(extensionID)"
    do {
        try FileManager.default.copyItem(atPath: args.extensionPath, toPath: source)
    } catch {
        fail("ext-setup", "\(error)")
    }
    let sourceBefore = listing(source)

    let load = cli.run("-p", "work", "ext", "load", source)
    check("ext-load-staged", {
        guard load.status == 0 else { return "ext load exited \(load.status): \(load.stderr)" }
        guard load.stdout.contains(extensionID), load.stdout.contains("restart Autoweb to activate") else {
            return "ext load printed \(load.stdout)"
        }
        guard FileManager.default.fileExists(atPath: "\(staged)/manifest.json") else { return "no copy at \(staged)" }
        for dir in ["\(root)/extensions", staged] where fileMode(dir) != 0o700 {
            return "\(dir) has mode \(octal(fileMode(dir))), not 700"
        }
        return nil
    }())
    let listBefore = cli.run("ext", "list")
    check("ext-list", listBefore.stdout.contains("- \(extensionID): Autoweb Selftest Extension 1.0")
        && listBefore.stdout.contains("profile work") && listBefore.stdout.contains("inactive until Autoweb restarts")
        ? nil : "ext list printed \(listBefore.stdout) \(listBefore.stderr)")

    check("ext-restart-quit", ctx.quitAndWait(cli: cli))

    // The first page of a fresh launch can load before Chrome has the extension ready, so each try loads a new id.
    var persistent = (contentScript: false, blocked: false, detail: "no attempt")
    let workOpen = cli.run("-w", "work", "-p", "work", "open", at("/ext?b=work-0"))
    ctx.learnASN()
    sample("after-ext-relaunch")
    if workOpen.status != 0 {
        persistent.detail = "open in profile work: \(workOpen.stderr)"
    } else {
        for attempt in 1...10 {
            let id = "work-\(attempt)"
            _ = cli.run("-w", "work", "goto", at("/ext?b=\(id)"))
            let marker = cli.run("-w", "work", "--raw", "eval", "String(document.documentElement.dataset.autowebExtension)").stdout
            let ran = cli.run("-w", "work", "--raw", "eval", "String(window.blockedScriptRan)").stdout
            persistent = (marker.contains("content-script"),
                          !ran.contains("true") && !origin.requests.contains("blocked-js \(id)"),
                          "content script \(marker.trimmingCharacters(in: .whitespacesAndNewlines)), blocked script ran \(ran.trimmingCharacters(in: .whitespacesAndNewlines))")
            if persistent.contentScript { break }
            // Chrome readies an extension a moment after the first load of a fresh launch; each try loads a new id.
            usleep(300_000)
        }
    }
    check("ext-content-script-persistent", persistent.contentScript ? nil : persistent.detail)
    check("ext-dnr-block-persistent", persistent.contentScript && persistent.blocked ? nil : persistent.detail)

    check("ext-installed-not-ephemeral", {
        let open = cli.run("-w", "eph", "open", at("/ext?b=eph"))
        guard open.status == 0 else { return "open: \(open.stderr)" }
        let marker = cli.run("-w", "eph", "--raw", "eval", "String(document.documentElement.dataset.autowebExtension)").stdout
        let ran = cli.run("-w", "eph", "--raw", "eval", "String(window.blockedScriptRan)").stdout
        guard !marker.contains("content-script") else { return "the content script ran in an ephemeral profile" }
        guard ran.contains("true"), origin.requests.contains("blocked-js eph") else {
            return "an extension rule blocked the ephemeral page's script (ran: \(ran))"
        }
        return nil
    }())
    sample("after-ext-pages")

    let listActive = cli.run("ext", "list")
    check("ext-list-active", listActive.stdout.contains("- \(extensionID):") && listActive.stdout.contains(", active;")
        ? nil : "ext list printed \(listActive.stdout)")

    let remove = cli.run("ext", "remove", extensionID)
    check("ext-remove", {
        guard remove.status == 0, remove.stdout.contains("removed extension \(extensionID)") else {
            return "ext remove printed \(remove.stdout) \(remove.stderr)"
        }
        guard !FileManager.default.fileExists(atPath: staged) else { return "\(staged) is still there" }
        guard cli.run("ext", "list").stdout.contains("no extensions are installed") else { return "ext list still lists it" }
        return readFileText("\(root)/config.json").contains(extensionID) ? "config.json still names it" : nil
    }())
    check("ext-source-untouched", {
        let after = listing(source)
        if after.contains(where: { $0.hasPrefix("_metadata") }) { return "Chrome wrote _metadata into the source directory" }
        return after == sourceBefore ? nil : "the source directory changed: \(sourceBefore) -> \(after)"
    }())

    check("graceful-quit", ctx.quitAndWait(cli: cli))
    check("cdp-json-removed", FileManager.default.fileExists(atPath: stateFile) ? "cdp.json is still there after quit" : nil)
    ctx.finish()
}

/// Every file under `dir` with its size and modification time, sorted.
private func listing(_ dir: String) -> [String] {
    let manager = FileManager.default
    return (manager.subpaths(atPath: dir) ?? []).sorted().map { path in
        let attributes = try? manager.attributesOfItem(atPath: "\(dir)/\(path)")
        let size = attributes?[.size] as? Int ?? -1
        let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1
        return "\(path) \(size) \(modified)"
    }
}

/// One HTTP exchange on a fresh connection to 127.0.0.1, as raw text; the proxy closes after each reply.
private func rawHTTP(port: Int, _ request: String) -> String {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return "socket failed" }
    defer { close(fd) }
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = UInt16(port).bigEndian
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard connected == 0 else { return "connect failed" }
    let bytes = Array(request.utf8)
    _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    var reply = Data()
    var buffer = [UInt8](repeating: 0, count: 65536)
    while true {
        let n = read(fd, &buffer, buffer.count)
        if n <= 0 { break }
        reply.append(contentsOf: buffer[0..<n])
    }
    return String(decoding: reply, as: UTF8.self)
}

private func httpJSON(port: Int, path: String) -> Any? {
    let reply = rawHTTP(port: port, "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n")
    guard let body = reply.components(separatedBy: "\r\n\r\n").dropFirst().first else { return nil }
    return try? JSONSerialization.jsonObject(with: Data(body.utf8))
}
