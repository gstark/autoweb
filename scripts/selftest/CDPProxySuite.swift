import Darwin
import Foundation

// The local CDP proxy and installed extensions, through the product path: the autoweb CLI launches the app itself,
// with no AUTOWEB_TEST_CDP_PORT, so CEF's debugging port is one only the proxy knows.
//   1. cdp.json, cdp url, cdp targets, cdp call, the proxy's /json/list, its Host check and its refusals.
//   2. Playwright's connectOverCDP through the proxy reads, clicks, calls page.bringToFront() and disconnects, and
//      Autoweb never comes to the front.
//   3. ext load stages a copy, the extension runs after a restart in a persistent profile and not in an ephemeral one,
//      and ext remove deletes the copy.
func runCDPProxySuite(appPath: String, appID: String, testPagePath: String, extensionPath: String) {
    print("== cdp-proxy")
    let tempBase = "/tmp/aw-selftest-cdpproxy-\(getpid())"
    let root = "\(tempBase)/root"
    let exePattern = "\(appPath)/Contents/MacOS/Autoweb"
    defer {
        for pid in matchingPIDs(pattern: appPath) { kill(pid, SIGKILL) }
        removeTempDir(tempBase)
    }
    try? FileManager.default.createDirectory(atPath: tempBase, withIntermediateDirectories: true)

    let origin: TestHTTPServer
    do {
        origin = try makeOriginServer(testPagePath: testPagePath)
    } catch {
        fail("test-servers", "\(error)")
        return
    }
    defer { _ = origin.stop() }
    func at(_ path: String) -> String { "http://127.0.0.1:\(origin.port)\(path)" }

    let cli = ProxyCLI(path: "\(appPath)/Contents/Helpers/autoweb", root: root)
    let sampler = FrontmostSampler()
    sampler.record(frontmostASN())
    let tracker = WindowTracker()
    sampler.start()
    var asns: [String?] = []
    func sample(_ stage: String) {
        tracker.sample(stage: stage, appPIDs: Set(matchingPIDs(pattern: appPath)))
    }
    // LaunchServices forgets an app's ASN once it exits, so it is learned while the app runs.
    func learnASN() -> pid_t? {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let pid = matchingPIDs(pattern: exePattern).first, let asn = runningASN(pid: pid) {
                asns.append(asn)
                return pid
            }
            usleep(50_000)
        }
        asns.append(nil)
        return nil
    }
    func quitAndWait() -> String? {
        let quit = cli.run("quit")
        guard quit.status == 0 else { return "quit exited \(quit.status): \(quit.stderr)" }
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if matchingPIDs(pattern: appPath).isEmpty { return nil }
            usleep(100_000)
        }
        return "Autoweb still runs 15 s after quit"
    }

    // MARK: 1. The proxy and the CLI commands

    let pageURL = at("/testpage?b=pw")
    let opened = cli.run("-w", "pw", "open", pageURL)
    let pid = learnASN()
    sample("after-launch")
    guard opened.status == 0, let pid else {
        _ = sampler.stop()
        fail("launch", "open exited \(opened.status): \(opened.stderr)")
        return
    }

    let stateFile = "\(root)/cdp.json"
    var state: [String: Any] = [:]
    let stateDeadline = Date().addingTimeInterval(15)
    while Date() < stateDeadline {
        if let data = FileManager.default.contents(atPath: stateFile),
           let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], object["wsUrl"] != nil {
            state = object
            break
        }
        usleep(100_000)
    }
    let proxyPort = state["port"] as? Int ?? 0
    let proxyURL = "http://127.0.0.1:\(proxyPort)"
    check("cdp-json-private", {
        guard proxyPort > 0 else { return "no cdp.json with port and wsUrl within 15 s: \(readFileText(stateFile))" }
        let mode = ((try? FileManager.default.attributesOfItem(atPath: stateFile))?[.posixPermissions] as? Int) ?? -1
        guard mode == 0o600 else { return "cdp.json has mode \(String(mode, radix: 8)), not 600" }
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
    check("proxy-browser-close-kept-app", matchingPIDs(pattern: exePattern).contains(pid) ? nil : "Autoweb exited")
    sample("after-proxy-checks")

    // MARK: 2. Playwright through the proxy

    if let (node, script) = playwrightTools(testPagePath: testPagePath) {
        let btfSampler = FrontmostSampler()
        btfSampler.record(frontmostASN())
        btfSampler.start()
        let violationsBefore = tracker.violations.count
        let run = runNode(node, script, config: [
            "endpoint": proxyURL,
            "pageUrl": pageURL,
            "steps": ["connect", "find-page", "title", "evaluate", "click", "bring-to-front", "disconnect"],
        ])
        sample("after-playwright")
        usleep(150_000)
        sample("after-playwright-settle")
        let btfASNs = btfSampler.stop()
        let steps = run.json?["steps"] as? [String: Any] ?? [:]
        func step(_ name: String) -> [String: Any]? {
            guard let entry = steps[name] as? [String: Any], entry["ok"] as? Bool == true else { return nil }
            return entry
        }
        func why(_ name: String) -> String {
            (steps[name] as? [String: Any])?["error"] as? String
                ?? "no result (exit \(run.status), stdout \(run.stdout.prefix(200)), stderr \(run.stderr.prefix(300)))"
        }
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
            if let asn = asns.last ?? nil, btfASNs.contains(where: { normalizedASN($0) == asn }) {
                return "Autoweb became the frontmost app around page.bringToFront()"
            }
            let raised = Array(tracker.violations.dropFirst(violationsBefore))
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
        try FileManager.default.copyItem(atPath: extensionPath, toPath: source)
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
        for dir in ["\(root)/extensions", staged] {
            let mode = ((try? FileManager.default.attributesOfItem(atPath: dir))?[.posixPermissions] as? Int) ?? -1
            if mode != 0o700 { return "\(dir) has mode \(String(mode, radix: 8)), not 700" }
        }
        return nil
    }())
    let listBefore = cli.run("ext", "list")
    check("ext-list", listBefore.stdout.contains("- \(extensionID): Autoweb Selftest Extension 1.0")
        && listBefore.stdout.contains("profile work") && listBefore.stdout.contains("inactive until Autoweb restarts")
        ? nil : "ext list printed \(listBefore.stdout) \(listBefore.stderr)")

    check("ext-restart-quit", quitAndWait())

    // The first page of a fresh launch can load before Chrome has the extension ready, so each try loads a new id.
    var persistent = (contentScript: false, blocked: false, detail: "no attempt")
    let workOpen = cli.run("-w", "work", "-p", "work", "open", at("/ext?b=work-0"))
    _ = learnASN()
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

    check("graceful-quit", quitAndWait())
    check("cdp-json-removed", FileManager.default.fileExists(atPath: stateFile) ? "cdp.json is still there after quit" : nil)
    reportWindowNeverRaised(tracker)
    reportNeverFrontmost(sampler: sampler, appID: appID, asns: asns)
}

/// Runs the CLI with its own AUTOWEB_ROOT and none of the caller's autoweb or test environment.
private struct ProxyCLI {
    let path: String
    let env: [String: String]

    init(path: String, root: String) {
        self.path = path
        var env = ProcessInfo.processInfo.environment
        for key in ["AUTOWEB_WORKSPACE", "AUTOWEB_APP", "AUTOWEB_TEST_CDP_PORT", "AUTOWEB_TEST_LOAD_EXTENSION"] {
            env[key] = nil
        }
        env["AUTOWEB_ROOT"] = root
        self.env = env
    }

    func run(_ args: String...) -> ProcessResult {
        runProcess(path, args, env: env)
    }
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

/// Node and cdp-check.mjs, installing Playwright's package first when it is missing. Reports a failure and returns
/// nil when either is not there.
private func playwrightTools(testPagePath: String) -> (node: String, script: String)? {
    let environment = ProcessInfo.processInfo.environment
    let folder = URL(fileURLWithPath: testPagePath).deletingLastPathComponent().appendingPathComponent("playwright").path
    let script = environment["AUTOWEB_SELFTEST_PW_SCRIPT"].flatMap { $0.isEmpty ? nil : $0 } ?? "\(folder)/cdp-check.mjs"
    let node = environment["AUTOWEB_SELFTEST_NODE"].flatMap { $0.isEmpty ? nil : $0 }
        ?? (environment["PATH"] ?? "").split(separator: ":").map { "\($0)/node" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    guard let node else {
        fail("playwright-env", "node is not on PATH")
        return nil
    }
    let packageFolder = URL(fileURLWithPath: script).deletingLastPathComponent().path
    if !FileManager.default.fileExists(atPath: "\(packageFolder)/node_modules/playwright-core") {
        let npm = URL(fileURLWithPath: node).deletingLastPathComponent().appendingPathComponent("npm").path
        let install = runProcess(npm, ["ci", "--prefix", packageFolder])
        if install.status != 0 {
            fail("playwright-env", "npm ci in \(packageFolder) exited \(install.status): \(install.stderr.prefix(300))")
            return nil
        }
    }
    return (node, script)
}

private struct NodeRun {
    let status: Int32
    let json: [String: Any]?
    let stdout: String
    let stderr: String
}

private func runNode(_ node: String, _ script: String, config: [String: Any]) -> NodeRun {
    let argument = (try? JSONSerialization.data(withJSONObject: config)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    let result = runProcess(node, [script, argument])
    let json = (try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8))) as? [String: Any]
    return NodeRun(status: result.status, json: json, stdout: result.stdout, stderr: result.stderr)
}
