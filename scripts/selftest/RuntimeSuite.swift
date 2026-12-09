import Darwin
import Foundation

// The product path end to end: the autoweb CLI inside Autoweb.app talks to the app over autoweb.sock. No CDP port and
// no control channel: everything goes through CLI commands, and the local origin and proxy servers see the result.
// Part A lets the CLI launch the app itself. Part B launches it with a stderr log, so the clean shutdown can be read.
func runRuntimeSuite(_ args: SuiteArgs) {
    let ctx = SelftestContext(name: "runtime", appPath: args.appPath, appID: args.appID)
    defer { ctx.cleanup() }
    let rootA = "\(ctx.tempBase)/a"
    let rootB = ctx.root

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
    // A name only Chrome's resolver knows: the host rule maps it to the local origin, so the proxy checks need no
    // internet, and the name is not loopback, which Chrome would send direct past any proxy.
    func proxied(_ id: String) -> String { "http://proxy-target.test:\(origin.port)/?b=\(id)" }

    // MARK: A. The CLI launches the app in the background.
    let cliA = ctx.cli(root: rootA)
    let launched = cliA.run("open", at("/?b=launch"))
    let pidA = ctx.learnASN()
    check("cli-auto-launch", {
        guard launched.status == 0 else { return "open exited \(launched.status): \(launched.stderr)" }
        guard pidA != nil else { return "no Autoweb process (or no ASN) after the CLI launched it" }
        guard launched.stdout.contains("- Title: origin launch") else { return "unexpected reply: \(launched.stdout)" }
        return origin.requests.contains { $0.hasSuffix(" get launch") } ? nil : "the origin never saw the page load"
    }())
    ctx.sample("after-auto-launch")
    let version = cliA.run("version")
    check("version", version.status == 0 && version.stdout.contains("### CLI\nautoweb ") && version.stdout.contains("### App\nAutoweb ")
        ? nil : "version printed '\(version.stdout)' (stderr '\(version.stderr)')")
    // The CLI launched this one without a stderr log, so there is no shutdown line to read.
    check("auto-launched-quit", {
        let quit = cliA.run("quit")
        guard quit.status == 0 else { return "quit exited \(quit.status): \(quit.stderr)" }
        return waitUntil(timeout: 15) { matchingPIDs(pattern: args.appPath).isEmpty }
            ? nil : "Autoweb processes still running after quit: \(matchingPIDs(pattern: args.appPath))"
    }())

    // MARK: B. One instance with a stderr log carries the rest.
    guard ctx.launchProductApp(root: rootB, extraArgs: ["--host-resolver-rules=MAP proxy-target.test 127.0.0.1"],
                               checkName: "launch") != nil else {
        ctx.finish()
        return
    }
    let cli = ctx.cli(root: rootB)
    ctx.sample("after-launch")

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
    ctx.sample("after-profiles")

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
        for file in [config, log] where fileMode(file) != 0o600 {
            return "\(file) has mode \(octal(fileMode(file))), expected 600"
        }
        let leaks = [set.stdout, set.stderr, list.stdout, readFileText(log)].filter { $0.contains("hunter2") }
        return leaks.isEmpty ? nil : "the password appears in \(leaks.count) reply or log text(s)"
    }())
    check("proxy-live", {
        let ws1 = cli.run("-w", "ws1", "tab", "new", proxied("rt1"))
        let ws2 = cli.run("-w", "ws2", "tab", "new", proxied("rt2"))
        guard ws1.stdout.contains("- Title: via-proxy"), ws2.stdout.contains("- Title: via-proxy") else {
            return "shared tabs did not go through the proxy: ws1 '\(ws1.stdout) \(ws1.stderr)' ws2 '\(ws2.stdout) \(ws2.stderr)'"
        }
        // The ephemeral workspace has no proxy: it reaches the origin direct and never touches the proxy.
        let eph = cli.run("-w", "eph1", "tab", "new", proxied("rteph"))
        guard eph.stdout.contains("- Title: origin rteph") else { return "eph1 did not load direct: \(eph.stdout) \(eph.stderr)" }
        let seen = proxy.requests
        for expected in ["proxy GET \(proxied("rt1"))", "proxy GET \(proxied("rt2"))"] where !seen.contains(expected) {
            return "the proxy did not record \(expected): \(seen)"
        }
        return seen.contains { $0.contains("rteph") } ? "eph1 went through shared's proxy" : nil
    }())
    check("proxy-fail-closed", {
        guard proxy.stop() else { return "the stopped proxy port still accepts connections" }
        let res = cli.run("-w", "ws1", "tab", "new", proxied("rt3"))
        if res.status == 0 { return "the load succeeded with the proxy down: \(res.stdout)" }
        if res.stdout.contains("origin rt3") || origin.requests.contains(where: { $0.hasSuffix(" get rt3") }) {
            return "Chrome went direct"
        }
        return res.stderr.contains("ERR_PROXY_CONNECTION_FAILED") ? nil : "unexpected failure: \(res.stderr)"
    }())
    check("proxy-unset-direct", {
        let unset = cli.run("profile", "proxy", "unset", "shared")
        guard unset.status == 0 else { return "unset: \(unset.stderr)" }
        let res = cli.run("-w", "ws1", "tab", "new", proxied("rt4"))
        return res.stdout.contains("- Title: origin rt4") ? nil : "\(res.stdout) \(res.stderr)"
    }())
    print("NOTE the proxy saw \(proxy.requests)")
    ctx.sample("after-proxy")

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
        // A negative check: a popup the app wrongly allowed needs a moment to become a tab. Its request reaching the
        // origin would show it sooner, so the wait ends early in that case.
        waitUntil(timeout: 1.0) { origin.requests.contains { $0.hasSuffix(" get popup-child") } }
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
    check("ws-status", {
        let empty = cli.run("ws", "status")
        guard empty.status == 0, empty.stdout.contains("(no open workspaces)") else {
            return "empty ws status: \(empty.status) \(empty.stdout) \(empty.stderr)"
        }
        let missing = cli.run("ws", "status", "nope")
        guard missing.status != 0, missing.stderr.contains("no workspace named nope") else {
            return "missing ws status: \(missing.status) \(missing.stdout) \(missing.stderr)"
        }

        let okOpen = cli.run("-w", "st-ok", "-p", "stprof", "open", at("/?b=stok"))
        guard okOpen.status == 0 else { return "st-ok open: \(okOpen.stderr)" }
        let errOpen = cli.run("-w", "st-err", "open", at("/status-err"))
        guard errOpen.status == 0 else { return "st-err open: \(errOpen.stderr)" }
        let waited = cli.run("-w", "st-err", "wait", "--text", "fetched")
        guard waited.status == 0 else { return "st-err wait: \(waited.stderr)" }

        let all = cli.run("ws", "status")
        guard all.status == 0,
              all.stdout.contains("- st-ok:"),
              all.stdout.contains("profile stprof"),
              all.stdout.contains("- st-err:"),
              all.stdout.contains("console error"),
              all.stdout.contains("failed request")
        else {
            return "ws status: \(all.status) \(all.stdout) \(all.stderr)"
        }

        let allJSON = cli.run("--json", "ws", "status")
        guard allJSON.status == 0,
              let allObj = try? JSONSerialization.jsonObject(with: Data(allJSON.stdout.utf8)) as? [String: Any],
              allObj["ok"] as? Bool == true,
              let lines = allObj["workspaces"] as? [String],
              lines.count == 2,
              lines.contains(where: { $0.contains("- st-ok:") && $0.contains("profile stprof") }),
              lines.contains(where: { $0.contains("- st-err:") && $0.contains("console error") && $0.contains("failed request") })
        else {
            return "--json ws status: \(allJSON.status) \(allJSON.stdout) \(allJSON.stderr)"
        }

        let oneJSON = cli.run("--json", "ws", "status", "st-err")
        guard oneJSON.status == 0,
              let oneObj = try? JSONSerialization.jsonObject(with: Data(oneJSON.stdout.utf8)) as? [String: Any],
              oneObj["ok"] as? Bool == true,
              let ws = oneObj["workspace"] as? [String: String],
              ws["name"] == "st-err",
              ws["profile"] == "ephemeral",
              ws["tabs"] == "1",
              ws["unloaded tabs"] == "0",
              ws["frozen tabs"] == "0",
              (Int(ws["console errors"] ?? "") ?? 0) >= 1,
              (Int(ws["failed requests"] ?? "") ?? 0) >= 1,
              ws["last command"] == "wait",
              !(ws["last command at"] ?? "").isEmpty
        else {
            return "--json ws status st-err: \(oneJSON.status) \(oneJSON.stdout) \(oneJSON.stderr)"
        }

        _ = cli.run("ws", "close", "st-ok")
        _ = cli.run("ws", "close", "st-err")
        return nil
    }())
    ctx.sample("after-lifecycle")

    // MARK: `autoweb log` lists the workspace's commands, hides secrets, and neither records itself nor opens a workspace.
    check("activity-log", {
        let secretFile = "\(ctx.tempBase)/activity-secret"
        let secret = "act-s3cr3t-value"
        guard FileManager.default.createFile(atPath: secretFile, contents: Data(secret.utf8)) else { return "cannot write \(secretFile)" }
        let missing = cli.run("-w", "act", "log")
        guard missing.status != 0, missing.stderr.contains("workspace act is not open") else {
            return "log on a closed workspace: \(missing.status) \(missing.stdout) \(missing.stderr)"
        }
        guard cli.run("-w", "act", "open", at("/?b=act1&token=tok-in-query")).status == 0 else { return "open failed" }
        _ = cli.run("-w", "act", "eval", "document.body.innerHTML = '<input id=f>'")
        let fill = cli.run("-w", "act", "fill", "#f", "--secret-file", secretFile)
        guard fill.status == 0 else { return "fill: \(fill.stderr)" }
        let thrown = cli.run("-w", "act", "eval", "() => { throw new Error('leak ' + document.getElementById('f').value) }")
        guard thrown.status != 0 else { return "the throwing eval succeeded: \(thrown.stdout)" }
        let log = cli.run("-w", "act", "log")
        guard log.status == 0 else { return "log: \(log.stderr)" }
        let lines = log.stdout.split(separator: "\n").filter { $0.hasPrefix("- ") }
        guard lines.count == 4 else { return "expected 4 entries, got \(lines.count): \(log.stdout)" }
        guard lines[0].contains(" ok "), lines[0].contains("open http://127.0.0.1:\(origin.port)/?…") else {
            return "open entry: \(lines[0])"
        }
        guard lines[2].contains("fill #f <hidden>") else { return "fill entry: \(lines[2])" }
        guard lines[3].contains(" error "), lines[3].contains("leak <hidden>") else { return "eval error entry: \(lines[3])" }
        for leak in [secret, "tok-in-query"] where log.stdout.contains(leak) { return "log shows \(leak): \(log.stdout)" }
        let last = cli.run("-w", "act", "log", "--max-results", "1", "--clear")
        let lastLines = last.stdout.split(separator: "\n").filter { $0.hasPrefix("- ") }
        guard lastLines.count == 2, lastLines[0].contains("3 earlier command(s) omitted"), lastLines[1].contains("eval") else {
            return "log --max-results 1: \(last.stdout) \(last.stderr)"
        }
        let cleared = cli.run("-w", "act", "log")
        guard cleared.stdout.contains("(no recorded commands)") else { return "log after --clear: \(cleared.stdout)" }
        _ = cli.run("ws", "close", "act")
        return nil
    }())

    // MARK: One workspace runs its commands in order; others run alongside.
    check("fifo-and-parallel", {
        let slow = cli.background("-w", "fa", "open", at("/slow?ms=3000&b=fa1"))
        // The queued command must go in while the slow page is loading, so wait for the origin to see it.
        guard waitUntil(timeout: 10, { origin.arrival("slow fa1") != nil }) else { return "the slow page never reached the origin" }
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
        guard waitUntil(timeout: 10, { origin.arrival("slow fa3") != nil }) else { return "the slow page never reached the origin" }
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
    ctx.sample("after-queue")

    // MARK: Native stdio MCP server exposes tools and returns inline screenshot image blocks.
    check("mcp-stdio-e2e", runMCPStdioCheck(cli: cli, url: at("/?b=mcp1")))
    ctx.sample("after-mcp")

    // MARK: quit answers, closes every browser and shuts CEF down.
    ctx.quitClean(cli: cli, prefix: "")
    ctx.finish()
}

/// The tab id from a reply's Page section.
private func tabID(_ text: String) -> Int? {
    text.split(separator: "\n").first { $0.hasPrefix("- Tab: ") }.flatMap { Int($0.dropFirst("- Tab: ".count)) }
}

private func runMCPStdioCheck(cli: SelftestCLI, url: String) -> String? {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: cli.path)
    proc.arguments = ["mcp"]
    proc.environment = cli.env
    let inPipe = Pipe()
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardInput = inPipe
    proc.standardOutput = outPipe
    proc.standardError = errPipe

    do {
        try proc.run()
    } catch {
        return "failed to spawn autoweb mcp: \(error)"
    }

    let errLock = NSLock()
    var errData = Data()
    let errGroup = DispatchGroup()
    errGroup.enter()
    DispatchQueue.global().async {
        let data = errPipe.fileHandleForReading.readDataToEndOfFile()
        errLock.withLock { errData = data }
        errGroup.leave()
    }

    defer {
        try? inPipe.fileHandleForWriting.close()
        if proc.isRunning {
            proc.terminate()
            _ = waitUntil(timeout: 3, pollInterval: 0.05) { !proc.isRunning }
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
        }
        errGroup.wait()
    }

    var readBuf = Data()
    let outFD = outPipe.fileHandleForReading.fileDescriptor

    func send(_ message: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes]) else {
            return "failed to encode MCP request"
        }
        var line = data
        line.append(10)
        do {
            try inPipe.fileHandleForWriting.write(contentsOf: line)
            return nil
        } catch {
            return "failed to write MCP request: \(error)"
        }
    }

    func readResponse(timeout: TimeInterval = 20) -> (dict: [String: Any]?, error: String?) {
        let deadline = Date().addingTimeInterval(timeout)
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            if let nl = readBuf.firstIndex(of: 10) {
                let lineData = readBuf[..<nl]
                readBuf.removeSubrange(...nl)
                guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                    return (nil, "invalid JSON-RPC line: \(String(decoding: lineData, as: UTF8.self))")
                }
                return (obj, nil)
            }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return (nil, "timed out waiting for MCP response") }
            var pfd = pollfd(fd: outFD, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, Int32(max(1, min(Int(remaining * 1000), 1000))))
            if ready < 0 {
                if errno == EINTR { continue }
                return (nil, "poll error: \(String(cString: strerror(errno)))")
            }
            if ready == 0 { continue }
            let n = Darwin.read(outFD, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                return (nil, "read error: \(String(cString: strerror(errno)))")
            }
            if n == 0 { return (nil, "unexpected EOF from autoweb mcp") }
            readBuf.append(contentsOf: chunk[..<n])
        }
    }

    func call(_ id: Int, method: String, params: [String: Any]? = nil) -> ([String: Any]?, String?) {
        var msg: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method]
        if let params { msg["params"] = params }
        if let err = send(msg) { return (nil, err) }
        let (resp, err) = readResponse()
        if let err { return (nil, "\(method): \(err)") }
        guard let resp, resp["id"] as? Int == id else {
            return (nil, "\(method): unexpected id in \(resp ?? [:])")
        }
        return (resp, nil)
    }

    // 1. initialize
    let (initResp, initErr) = call(1, method: "initialize", params: ["protocolVersion": "2024-11-05"])
    if let initErr { return initErr }
    guard let initResult = initResp?["result"] as? [String: Any],
          initResult["protocolVersion"] as? String == "2024-11-05",
          (initResult["serverInfo"] as? [String: Any])?["name"] as? String == "autoweb" else {
        return "unexpected initialize response: \(initResp ?? [:])"
    }

    // 2. notifications/initialized (no reply)
    if let err = send(["jsonrpc": "2.0", "method": "notifications/initialized"]) { return err }

    // 3. tools/list
    let (listResp, listErr) = call(2, method: "tools/list")
    if let listErr { return listErr }
    guard let tools = (listResp?["result"] as? [String: Any])?["tools"] as? [[String: Any]] else {
        return "unexpected tools/list response: \(listResp ?? [:])"
    }
    let names = Set(tools.compactMap { $0["name"] as? String })
    for expected in ["autoweb_open", "autoweb_snapshot", "autoweb_screenshot"] where !names.contains(expected) {
        return "tools/list missing \(expected)"
    }
    if names.contains("autoweb_mcp") || names.contains("autoweb_quit") {
        return "tools/list exposed excluded meta tool"
    }

    // 4. autoweb_open
    let (openResp, openErr) = call(3, method: "tools/call", params: [
        "name": "autoweb_open",
        "arguments": ["workspace": "mcp-e2e", "url": url],
    ])
    if let openErr { return openErr }
    guard let openResult = openResp?["result"] as? [String: Any],
          openResult["isError"] as? Bool == false,
          let openContent = openResult["content"] as? [[String: Any]],
          (openContent.first?["text"] as? String)?.contains("origin mcp1") == true else {
        return "unexpected autoweb_open response: \(openResp ?? [:])"
    }

    // 5. autoweb_snapshot
    let (snapResp, snapErr) = call(4, method: "tools/call", params: [
        "name": "autoweb_snapshot",
        "arguments": ["workspace": "mcp-e2e"],
    ])
    if let snapErr { return snapErr }
    guard let snapResult = snapResp?["result"] as? [String: Any],
          snapResult["isError"] as? Bool == false,
          let snapContent = snapResult["content"] as? [[String: Any]],
          (snapContent.first?["text"] as? String)?.contains("origin mcp1") == true else {
        return "unexpected autoweb_snapshot response: \(snapResp ?? [:])"
    }

    // 6. autoweb_screenshot (must include inline PNG image content block)
    let (shotResp, shotErr) = call(5, method: "tools/call", params: [
        "name": "autoweb_screenshot",
        "arguments": ["workspace": "mcp-e2e"],
    ])
    if let shotErr { return shotErr }
    guard let shotResult = shotResp?["result"] as? [String: Any],
          shotResult["isError"] as? Bool == false,
          let shotContent = shotResult["content"] as? [[String: Any]] else {
        return "unexpected autoweb_screenshot response: \(shotResp ?? [:])"
    }
    guard let imageBlock = shotContent.first(where: { ($0["type"] as? String) == "image" }),
          imageBlock["mimeType"] as? String == "image/png",
          let b64 = imageBlock["data"] as? String,
          let decoded = Data(base64Encoded: b64),
          decoded.prefix(8).elementsEqual([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) else {
        return "autoweb_screenshot missing valid inline PNG image block: \(shotContent.map { $0["type"] ?? "unknown" })"
    }

    // 7. Close workspace and shut down MCP server cleanly on stdin EOF.
    let (_, closeErr) = call(6, method: "tools/call", params: [
        "name": "autoweb_close",
        "arguments": ["workspace": "mcp-e2e"],
    ])
    if let closeErr { return closeErr }

    try? inPipe.fileHandleForWriting.close()
    guard waitUntil(timeout: 5, pollInterval: 0.05, { !proc.isRunning }) else {
        return "autoweb mcp did not exit after stdin EOF"
    }
    errGroup.wait()
    let stderrText = errLock.withLock { String(decoding: errData, as: UTF8.self) }
    guard proc.terminationStatus == 0 else {
        return "autoweb mcp exited \(proc.terminationStatus): \(stderrText)"
    }
    return stderrText.isEmpty ? nil : "autoweb mcp wrote unexpected stderr: \(stderrText)"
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
    // Weak, because the server holds this handler.
    weak var server: TestHTTPServer?
    let made = try TestHTTPServer(name: "runtime-origin", delay: { line in
        let (path, items) = requestTarget(line)
        return path == "/slow" ? (Double(items["ms"] ?? "") ?? 0) / 1000 : 0
    }, respondWithHeaders: { line, headers in
        let (path, items) = requestTarget(line)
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
        case "/fail":
            return ("500 Internal Server Error", "boom", "text/plain")
        case "/status-err":
            return ("200 OK", """
                <!doctype html><title>status-err</title><body><script>
                console.error('status boom');
                fetch('/fail').then(function() { document.body.textContent = 'fetched'; });
                </script></body>
                """, htmlType)
        default:
            server?.record("\(now) get \(id)")
            return ("200 OK", "<!doctype html><title>origin \(id)</title>", htmlType)
        }
    })
    server = made
    try made.start()
    return made
}
