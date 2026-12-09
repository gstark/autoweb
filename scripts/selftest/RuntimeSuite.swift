import Darwin
import Foundation

// The product path end to end: the autoweb CLI inside Autoweb.app talks to the app over autoweb.sock. No CDP port and
// no control channel: everything goes through CLI commands, and the local origin and proxy servers see the result.
// Part A lets the CLI launch the app itself. Part B launches it with a stderr log, so the clean shutdown can be read.
func runRuntimeSuite(appPath: String, appID: String) {
    print("== runtime")
    let tempBase = "/tmp/aw-selftest-runtime-\(getpid())"
    let rootA = "\(tempBase)/a"
    let rootB = "\(tempBase)/b"
    let stderrB = "\(tempBase)/stderr-b.log"
    let exePattern = "\(appPath)/Contents/MacOS/Autoweb"
    defer {
        for pid in matchingPIDs(pattern: appPath) { kill(pid, SIGKILL) }
        removeTempDir(tempBase)
    }
    try? FileManager.default.createDirectory(atPath: tempBase, withIntermediateDirectories: true)

    let origin: TestHTTPServer
    let proxy: TestHTTPServer
    do {
        origin = try makeRuntimeOrigin()
        proxy = try makeProxyServer()
    } catch {
        fail("test-servers", "\(error)")
        return
    }
    defer {
        _ = origin.stop()
        _ = proxy.stop()
    }
    func at(_ path: String) -> String { "http://127.0.0.1:\(origin.port)\(path)" }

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
    func waitUntilGone(_ seconds: TimeInterval) -> [pid_t] {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if matchingPIDs(pattern: appPath).isEmpty { return [] }
            usleep(100_000)
        }
        return matchingPIDs(pattern: appPath)
    }

    // MARK: A. The CLI launches the app in the background.
    let cliA = RuntimeCLI(path: "\(appPath)/Contents/Helpers/autoweb", root: rootA)
    let launched = cliA.run("open", at("/?b=launch"))
    let pidA = learnASN()
    check("cli-auto-launch", {
        guard launched.status == 0 else { return "open exited \(launched.status): \(launched.stderr)" }
        guard pidA != nil else { return "no Autoweb process (or no ASN) after the CLI launched it" }
        guard launched.stdout.contains("- Title: origin launch") else { return "unexpected reply: \(launched.stdout)" }
        return origin.requests.contains { $0.hasSuffix(" get launch") } ? nil : "the origin never saw the page load"
    }())
    sample("after-auto-launch")
    let version = cliA.run("version")
    check("version", version.status == 0 && version.stdout.contains("### CLI\nautoweb ") && version.stdout.contains("### App\nAutoweb ")
        ? nil : "version printed '\(version.stdout)' (stderr '\(version.stderr)')")
    let quitA = cliA.run("quit")
    check("auto-launched-quit", {
        guard quitA.status == 0 else { return "quit exited \(quitA.status): \(quitA.stderr)" }
        let left = waitUntilGone(15)
        return left.isEmpty ? nil : "Autoweb processes still running after quit: \(left)"
    }())

    // MARK: B. One instance with a stderr log carries the rest.
    try? FileManager.default.createDirectory(atPath: rootB, withIntermediateDirectories: true)
    let opened = runProcess("/usr/bin/open", ["-g", "-n", "--env", "AUTOWEB_ROOT=\(rootB)", "--stderr", stderrB, appPath])
    let socketReady: Bool = {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: "\(rootB)/autoweb.sock") { return true }
            usleep(100_000)
        }
        return false
    }()
    guard opened.status == 0, socketReady, learnASN() != nil else {
        fail("launch", "open exited \(opened.status), socket ready \(socketReady): \(opened.stderr) \(readFileText(stderrB))")
        reportWindowNeverRaised(tracker)
        reportNeverFrontmost(sampler: sampler, appID: appID, asns: asns)
        return
    }
    let cli = RuntimeCLI(path: "\(appPath)/Contents/Helpers/autoweb", root: rootB)
    sample("after-launch")

    // MARK: Named profiles are shared; a workspace without one keeps nothing.
    check("shared-profile-cookies", {
        let set = cli.run("-w", "ws1", "-p", "shared", "open", at("/set-cookie?name=k&val=v1"))
        guard set.status == 0 else { return "ws1 open: \(set.stderr)" }
        let echo = cli.run("-w", "ws2", "-p", "shared", "open", at("/echo-cookie?b=ws2"))
        guard echo.status == 0 else { return "ws2 open: \(echo.stderr)" }
        let seen = origin.cookies(for: "ws2")
        return seen?.contains("k=v1") == true ? nil : "ws2 sent cookies '\(seen ?? "<no request>")', expected k=v1"
    }())
    check("ephemeral-isolation", {
        let first = cli.run("-w", "eph1", "open", at("/echo-cookie?b=eph1"))
        guard first.status == 0 else { return "eph1 open: \(first.stderr)" }
        guard let seen = origin.cookies(for: "eph1"), !seen.contains("k=") else {
            return "eph1 sent '\(origin.cookies(for: "eph1") ?? "<no request>")', expected no k cookie"
        }
        _ = cli.run("-w", "eph1", "tab", "new", at("/set-cookie?name=k&val=e1"))
        _ = cli.run("-w", "eph1", "tab", "new", at("/echo-cookie?b=eph1-set"))
        guard origin.cookies(for: "eph1-set")?.contains("k=e1") == true else {
            return "eph1 did not keep its own cookie while open: '\(origin.cookies(for: "eph1-set") ?? "<no request>")'"
        }
        let closed = cli.run("ws", "close", "eph1")
        guard closed.status == 0, closed.stdout.contains("closed workspace eph1") else { return "ws close eph1: \(closed.stdout) \(closed.stderr)" }
        _ = cli.run("-w", "eph1", "open", at("/echo-cookie?b=eph1-again"))
        let again = origin.cookies(for: "eph1-again")
        return again.map { $0.contains("k=") ? "eph1 kept '\($0)' after ws close" : nil } ?? "eph1 did not reopen"
    }())
    check("workspace-profile-mismatch", {
        let res = cli.run("-w", "ws1", "-p", "other", "tab", "list")
        return res.status != 0 && res.stderr.contains("uses profile shared") ? nil : "expected a refusal, got \(res.status): \(res.stdout) \(res.stderr)"
    }())
    sample("after-profiles")

    // MARK: A named profile's proxy applies live, fails closed, and keeps its password out of every reply and log.
    check("proxy-password-redacted", {
        let set = cli.run("profile", "proxy", "set", "shared", "http://agent:hunter2@127.0.0.1:\(proxy.port)")
        guard set.status == 0, set.stdout.contains("uses proxy http://agent@127.0.0.1:\(proxy.port)") else {
            return "proxy set: \(set.status) \(set.stdout) \(set.stderr)"
        }
        let list = cli.run("profile", "list")
        guard list.stdout.contains("- shared: open in ws1, ws2, proxy http://agent@127.0.0.1:\(proxy.port)") else {
            return "profile list: \(list.stdout)"
        }
        let config = "\(rootB)/config.json"
        let log = "\(rootB)/logs/commands.log"
        guard readFileText(config).contains("hunter2") else { return "config.json does not keep the password the proxy needs" }
        for file in [config, log] {
            let mode = ((try? FileManager.default.attributesOfItem(atPath: file))?[.posixPermissions] as? Int) ?? -1
            if mode != 0o600 { return "\(file) has mode \(String(mode, radix: 8)), expected 600" }
        }
        let leaks = [set.stdout, set.stderr, list.stdout, readFileText(log)].filter { $0.contains("hunter2") }
        return leaks.isEmpty ? nil : "the password appears in \(leaks.count) reply or log text(s)"
    }())
    check("proxy-live", {
        let ws1 = cli.run("-w", "ws1", "tab", "new", "http://example.com/?rt=1")
        let ws2 = cli.run("-w", "ws2", "tab", "new", "http://example.com/?rt=2")
        guard ws1.stdout.contains("- Title: via-proxy"), ws2.stdout.contains("- Title: via-proxy") else {
            return "shared tabs did not go through the proxy: ws1 '\(ws1.stdout) \(ws1.stderr)' ws2 '\(ws2.stdout) \(ws2.stderr)'"
        }
        // The ephemeral workspace has no proxy; without the internet its load fails, but it must not reach the proxy.
        _ = cli.run("-w", "eph1", "tab", "new", "http://example.com/?rt=eph")
        let seen = proxy.requests
        for expected in ["proxy GET http://example.com/?rt=1", "proxy GET http://example.com/?rt=2"] where !seen.contains(expected) {
            return "the proxy did not record \(expected): \(seen)"
        }
        return seen.contains { $0.contains("rt=eph") } ? "eph1 went through shared's proxy" : nil
    }())
    check("proxy-fail-closed", {
        guard proxy.stop() else { return "the stopped proxy port still accepts connections" }
        let res = cli.run("-w", "ws1", "tab", "new", "http://example.com/?rt=3")
        if res.status == 0 { return "the load succeeded with the proxy down: \(res.stdout)" }
        if res.stdout.contains("Example Domain") || res.stderr.contains("Example Domain") { return "Chrome went direct" }
        return res.stderr.contains("ERR_PROXY_CONNECTION_FAILED") ? nil : "unexpected failure: \(res.stderr)"
    }())
    check("proxy-unset-direct", {
        let unset = cli.run("profile", "proxy", "unset", "shared")
        guard unset.status == 0 else { return "unset: \(unset.stderr)" }
        let res = cli.run("-w", "ws1", "tab", "new", "http://example.com/?rt=4")
        return res.stdout.contains("- Title: Example Domain") ? nil
            : "\(res.stdout) \(res.stderr) (this check needs the internet: http://example.com/ direct)"
    }())
    print("NOTE the proxy saw \(proxy.requests)")
    sample("after-proxy")

    check("profile-delete", {
        let refused = cli.run("profile", "delete", "shared")
        guard refused.status != 0, refused.stderr.contains("is open in workspace") else {
            return "delete while open: \(refused.status) \(refused.stdout) \(refused.stderr)"
        }
        for name in ["ws1", "ws2"] { _ = cli.run("ws", "close", name) }
        let deleted = cli.run("profile", "delete", "shared")
        guard deleted.status == 0 else { return "delete after close: \(deleted.stderr)" }
        if FileManager.default.fileExists(atPath: "\(rootB)/cef/profile-shared") { return "\(rootB)/cef/profile-shared is still on disk" }
        if cli.run("profile", "list").stdout.contains("shared") { return "profile list still shows shared" }
        _ = cli.run("-w", "ws3", "-p", "shared", "open", at("/echo-cookie?b=after-delete"))
        let seen = origin.cookies(for: "after-delete")
        return seen.map { $0.contains("k=v1") ? "the deleted profile's cookie came back: \($0)" : nil } ?? "ws3 did not open"
    }())

    // MARK: Tabs and workspaces open, switch and close.
    check("tab-lifecycle", {
        let first = cli.run("-w", "life", "open", at("/?b=l1"))
        let second = cli.run("-w", "life", "tab", "new", at("/?b=l2"))
        guard let a = tabID(first.stdout), let b = tabID(second.stdout) else { return "no tab ids: \(first.stdout) \(second.stdout)" }
        let list = cli.run("-w", "life", "tab", "list").stdout
        guard list.contains("  \(a): origin l1"), list.contains("* \(b): origin l2") else { return "tab list: \(list)" }
        let selected = cli.run("-w", "life", "tab", "select", String(a))
        guard selected.stdout.contains("* \(a): origin l1") else { return "tab select: \(selected.stdout) \(selected.stderr)" }
        let closeA = cli.run("-w", "life", "tab", "close")
        guard closeA.stdout.contains("closed tab \(a)"), closeA.stdout.contains("* \(b): origin l2") else { return "tab close: \(closeA.stdout) \(closeA.stderr)" }
        let closeB = cli.run("-w", "life", "tab", "close", String(b))
        guard closeB.stdout.contains("workspace life had no tabs left and closed") else { return "last tab close: \(closeB.stdout) \(closeB.stderr)" }
        let ws = cli.run("ws", "list").stdout
        return ws.contains("- life:") ? "ws list still shows life: \(ws)" : nil
    }())
    check("popup-without-gesture-refused", {
        let res = cli.run("-w", "pop", "open", at("/popup"))
        guard res.status == 0 else { return "open: \(res.stderr)" }
        usleep(1_000_000)
        let list = cli.run("-w", "pop", "tab", "list").stdout
        let lines = list.split(separator: "\n").filter { $0.contains("<") }
        if lines.count != 1 { return "the page's own popup became a tab: \(list)" }
        return list.contains("* ") && list.contains("popup-opener") ? nil : "the opener is no longer current: \(list)"
    }())
    check("ws-close-all", {
        let all = cli.run("ws", "close-all")
        guard all.status == 0, all.stdout.contains("closed ") else { return "close-all: \(all.stdout) \(all.stderr)" }
        let list = cli.run("ws", "list").stdout
        return list.contains("no workspaces are open") ? nil : "ws list after close-all: \(list)"
    }())
    sample("after-lifecycle")

    // MARK: One workspace runs its commands in order; others run alongside.
    check("fifo-and-parallel", {
        let slow = cli.background("-w", "fa", "open", at("/slow?ms=3000&b=fa1"))
        usleep(700_000)
        let queued = cli.background("-w", "fa", "tab", "new", at("/?b=fa2"))
        let other = cli.background("-w", "fb", "open", at("/?b=fb1"))
        let list = cli.background("ws", "list")
        let results = [slow, queued, other, list].map { $0.wait() }
        for (index, result) in results.enumerated() where result.result.status != 0 {
            return "command \(index) exited \(result.result.status): \(result.result.stderr)"
        }
        guard let slowAt = origin.arrival("slow fa1"), let queuedAt = origin.arrival("get fa2"), let otherAt = origin.arrival("get fb1") else {
            return "missing origin requests: \(origin.requests)"
        }
        if queuedAt - slowAt < 2.5 { return "fa's tab new reached the origin \(queuedAt - slowAt) s after the slow page, before it finished" }
        if otherAt - slowAt > 2.5 { return "fb waited for fa (\(otherAt - slowAt) s)" }
        if results[3].seconds > 2.0 { return "ws list waited \(results[3].seconds) s behind a busy workspace" }
        return nil
    }())
    check("queue-timeout", {
        let slow = cli.background("-w", "fa", "open", at("/slow?ms=6000&b=fa3"))
        usleep(700_000)
        let start = Date()
        let gaveUp = cli.run("-w", "fa", "--timeout", "2", "tab", "list")
        let waited = Date().timeIntervalSince(start)
        let slowResult = slow.wait()
        guard gaveUp.status != 0, gaveUp.stderr.contains("workspace fa is busy"), gaveUp.stderr.contains("its open has run") else {
            return "expected a busy refusal, got \(gaveUp.status): \(gaveUp.stdout) \(gaveUp.stderr)"
        }
        if waited > 4 { return "the queued command took \(waited) s to give up" }
        guard slowResult.result.status == 0 else { return "the slow open failed: \(slowResult.result.stderr)" }
        let after = cli.run("-w", "fa", "tab", "list")
        return after.status == 0 ? nil : "workspace fa is wedged: \(after.stderr)"
    }())
    check("concurrent-stress", {
        let jobs = (0..<10).map { index in
            cli.background("-w", index % 2 == 0 ? "sa" : "sb", "tab", "new", at("/?b=s\(index)"))
        }
        let failed = jobs.map { $0.wait() }.filter { $0.result.status != 0 }
        if !failed.isEmpty { return "\(failed.count) of 10 failed: \(failed.map(\.result.stderr))" }
        for name in ["sa", "sb"] {
            let count = cli.run("-w", name, "tab", "list").stdout.split(separator: "\n").filter { $0.contains("<") }.count
            if count != 5 { return "workspace \(name) has \(count) tabs, expected 5" }
        }
        return nil
    }())
    sample("after-queue")

    // MARK: quit answers, closes every browser and shuts CEF down.
    let quit = cli.run("quit")
    let left = waitUntilGone(15)
    check("quit-clean", {
        guard quit.status == 0, quit.stdout.contains("Autoweb is quitting") else { return "quit: \(quit.status) \(quit.stdout) \(quit.stderr)" }
        if !left.isEmpty { return "Autoweb processes still running after quit: \(left)" }
        let last = readFileText(stderrB).split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        return last == "autoweb: shutdown" ? nil : "stderr did not end with 'autoweb: shutdown' (last line: '\(last)')"
    }())
    check("no-lingering-processes", matchingPIDs(pattern: appPath).isEmpty ? nil : "still running: \(matchingPIDs(pattern: appPath))")

    reportWindowNeverRaised(tracker)
    reportNeverFrontmost(sampler: sampler, appID: appID, asns: asns)
}

/// The tab id from a reply's Page section.
private func tabID(_ text: String) -> Int? {
    text.split(separator: "\n").first { $0.hasPrefix("- Tab: ") }.flatMap { Int($0.dropFirst("- Tab: ".count)) }
}

/// Runs the CLI with its own AUTOWEB_ROOT and nothing from the caller's autoweb environment.
private struct RuntimeCLI {
    let path: String
    let env: [String: String]

    init(path: String, root: String) {
        self.path = path
        var env = ProcessInfo.processInfo.environment
        env["AUTOWEB_WORKSPACE"] = nil
        env["AUTOWEB_APP"] = nil
        env["AUTOWEB_ROOT"] = root
        self.env = env
    }

    func run(_ args: String...) -> ProcessResult {
        runProcess(path, args, env: env)
    }

    final class Job: @unchecked Sendable {
        private let group = DispatchGroup()
        private var outcome: (result: ProcessResult, seconds: TimeInterval)?

        init(_ body: @escaping () -> ProcessResult) {
            group.enter()
            DispatchQueue.global().async {
                let start = Date()
                let result = body()
                self.outcome = (result, Date().timeIntervalSince(start))
                self.group.leave()
            }
        }

        func wait() -> (result: ProcessResult, seconds: TimeInterval) {
            group.wait()
            return outcome!
        }
    }

    func background(_ args: String...) -> Job {
        let path = path, env = env
        return Job { runProcess(path, args, env: env) }
    }
}

extension TestHTTPServer {
    /// The Cookie header the page `/echo-cookie?b=<id>` was requested with; "" for none, nil when it never was.
    func cookies(for id: String) -> String? {
        requests.last { $0.contains(" cookie \(id) ") || $0.hasSuffix(" cookie \(id)") }
            .map { entry in entry.components(separatedBy: " cookie \(id)").last?.trimmingCharacters(in: .whitespaces) ?? "" }
    }

    /// When the request recorded as `what` arrived, in seconds since 1970.
    func arrival(_ what: String) -> TimeInterval? {
        requests.first { $0.hasSuffix(" \(what)") }.flatMap { $0.split(separator: " ").first }.flatMap { TimeInterval(String($0)) }
    }
}

// Records each request as "<unix time> <what>".
//   /set-cookie?name=&val=   sets a cookie from the page's script
//   /echo-cookie?b=<id>      recorded as "cookie <id> <Cookie header>"
//   /slow?ms=<n>&b=<id>      answers after n ms; recorded as "slow <id>"
//   /popup                   opens a window from its own script, without a click
//   /?b=<id>                 titled "origin <id>"; recorded as "get <id>"
private func makeRuntimeOrigin() throws -> TestHTTPServer {
    func query(_ requestLine: String) -> (path: String, items: [String: String]) {
        let parts = requestLine.split(separator: " ")
        let target = parts.count == 3 ? URLComponents(string: String(parts[1])) : nil
        let items = (target?.queryItems ?? []).reduce(into: [String: String]()) { $0[$1.name] = $1.value ?? "" }
        return (target?.path ?? "", items)
    }
    var server: TestHTTPServer?
    server = try TestHTTPServer(name: "runtime-origin", delay: { line in
        let (path, items) = query(line)
        return path == "/slow" ? (Double(items["ms"] ?? "") ?? 0) / 1000 : 0
    }, respondWithHeaders: { line, headers in
        let (path, items) = query(line)
        let id = items["b"] ?? ""
        let now = String(format: "%.3f", Date().timeIntervalSince1970)
        switch path {
        case "/set-cookie":
            let name = items["name"] ?? "k", value = items["val"] ?? "v"
            return ("200 OK", """
                <!doctype html><title>set \(name)=\(value)</title>
                <script>document.cookie = '\(name)=\(value); max-age=3600; path=/'</script>
                """, htmlType)
        case "/echo-cookie":
            let cookie = headers["cookie"] ?? ""
            server?.record("\(now) cookie \(id) \(cookie)")
            return ("200 OK", "<!doctype html><title>cookie \(cookie)</title>", htmlType)
        case "/slow":
            server?.record("\(now) slow \(id)")
            return ("200 OK", "<!doctype html><title>slow \(id)</title>", htmlType)
        case "/popup":
            return ("200 OK", "<!doctype html><title>popup-opener</title><script>window.open('/?b=popup-child')</script>", htmlType)
        default:
            server?.record("\(now) get \(id)")
            return ("200 OK", "<!doctype html><title>origin \(id)</title>", htmlType)
        }
    })
    try server!.start()
    return server!
}
