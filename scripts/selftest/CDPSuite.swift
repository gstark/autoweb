import Darwin
import Foundation

// End-to-end verification of CDP-backed commands through the real autoweb CLI:
// console, net (list/show/clear/mock/mocks/unmock), cookie, state (save/load across workspaces),
// screenshot (viewport, element, full-page, 2x), pdf (A4, single-page), viewport (resize, emulate),
// and ask (non-activating AskBar resolved by page condition).
func runCDPSuite(appPath: String, appID: String) {
    print("== cdp")
    let tempBase = "/tmp/aw-selftest-cdp-\(getpid())"
    let root = "\(tempBase)/root"
    let stderrLog = "\(tempBase)/stderr.log"
    let exePattern = "\(appPath)/Contents/MacOS/Autoweb"
    defer {
        for pid in matchingPIDs(pattern: appPath) { kill(pid, SIGKILL) }
        removeTempDir(tempBase)
    }
    try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)

    let server: TestHTTPServer
    do {
        server = try makeCDPServer()
    } catch {
        fail("cdp-server", "\(error)")
        return
    }
    defer { _ = server.stop() }
    func at(_ path: String) -> String { "http://127.0.0.1:\(server.port)\(path)" }

    let sampler = FrontmostSampler()
    sampler.record(frontmostASN())
    let tracker = WindowTracker()
    sampler.start()
    var asns: [String?] = []
    var secureLeaks: [String] = []
    func sample(_ stage: String) {
        let pids = Set(matchingPIDs(pattern: appPath))
        tracker.sample(stage: stage, appPIDs: pids)
        let holders = secureInputPIDs().intersection(pids)
        if !holders.isEmpty { secureLeaks.append("\(stage): \(holders.sorted())") }
    }

    let opened = runProcess("/usr/bin/open", ["-g", "-n", "--env", "AUTOWEB_ROOT=\(root)", "--stderr", stderrLog, appPath])
    let socketReady: Bool = {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: "\(root)/autoweb.sock") { return true }
            usleep(100_000)
        }
        return false
    }()
    let pid: pid_t? = {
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
    }()
    guard opened.status == 0, socketReady, pid != nil else {
        fail("cdp-launch", "open exited \(opened.status), socket ready \(socketReady): \(opened.stderr) \(readFileText(stderrLog))")
        reportWindowNeverRaised(tracker)
        reportNeverFrontmost(sampler: sampler, appID: appID, asns: asns)
        return
    }

    let cli = CDPCLI(path: "\(appPath)/Contents/Helpers/autoweb", root: root)
    func evalRaw(_ expr: String, workspace: String = "default") -> String {
        cli.run("-w", workspace, "--raw", "eval", expr).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // 1. Open test page and verify console capture, level filter, unread error count, and clear.
    check("cdp-open", {
        let res = cli.run("open", at("/page"))
        guard res.status == 0, res.stdout.contains("- Title: cdp-test") else {
            return "open: \(res.status) \(res.stdout) \(res.stderr)"
        }
        return nil
    }())
    sample("after-open")

    check("cdp-console", {
        let emitted = cli.run("eval", "() => { console.log('alpha-log'); console.warn('beta-warn'); console.error('gamma-err'); setTimeout(() => { throw new Error('uncaught-boom'); }, 10); return 'ok'; }")
        guard emitted.status == 0 else { return "emit console: \(emitted.stderr)" }
        usleep(200_000)
        // Next command must report unread errors in ### Page.
        let ping = cli.run("eval", "1+1")
        guard ping.status == 0, ping.stdout.contains("- Console: "), ping.stdout.contains("unread error") else {
            return "expected unread console error count in Page section: \(ping.stdout)"
        }
        let errorsOnly = cli.run("--raw", "console", "list", "error")
        guard errorsOnly.status == 0,
              errorsOnly.stdout.contains("gamma-err"),
              errorsOnly.stdout.contains("uncaught-boom"),
              !errorsOnly.stdout.contains("alpha-log") else {
            return "console list error: \(errorsOnly.stdout) \(errorsOnly.stderr)"
        }
        // Unread count should now be cleared.
        let afterRead = cli.run("eval", "1+1")
        guard !afterRead.stdout.contains("- Console: ") else {
            return "unread error count was not cleared after console list: \(afterRead.stdout)"
        }
        let allAndClear = cli.run("--raw", "console", "list", "--clear")
        guard allAndClear.status == 0,
              allAndClear.stdout.contains("alpha-log"),
              allAndClear.stdout.contains("beta-warn"),
              allAndClear.stdout.contains("gamma-err") else {
            return "console list --clear: \(allAndClear.stdout) \(allAndClear.stderr)"
        }
        let afterClear = cli.run("--raw", "console", "list")
        guard afterClear.status == 0, afterClear.stdout.contains("(no console messages)") else {
            return "expected empty console after --clear: \(afterClear.stdout)"
        }
        // Also verify `console clear`.
        _ = cli.run("eval", "console.log('temp-msg')")
        let cleared = cli.run("console", "clear")
        let emptyAgain = cli.run("--raw", "console", "list")
        guard cleared.status == 0, emptyAgain.stdout.contains("(no console messages)") else {
            return "console clear: \(cleared.stdout) / \(emptyAgain.stdout)"
        }
        return nil
    }())
    sample("after-console")

    // 2. Network recording: document, stylesheet, script, fetch XHR; filter, type, show headers/body, clear.
    check("cdp-net-list-show-clear", {
        let fetched = evalRaw("fetch('/api/data').then(r => r.text())")
        guard fetched.contains("\"real\":true") else { return "fetch /api/data returned '\(fetched)'" }

        let all = cli.run("--raw", "net", "list")
        guard all.status == 0,
              all.stdout.contains("/page"),
              all.stdout.contains("/style.css"),
              all.stdout.contains("/app.js"),
              all.stdout.contains("/api/data") else {
            return "net list missing expected resources: \(all.stdout) \(all.stderr)"
        }

        let filtered = cli.run("--raw", "net", "list", "--filter", "/api/data", "--type", "fetch")
        guard filtered.status == 0, filtered.stdout.contains("/api/data"), !filtered.stdout.contains("/style.css") else {
            return "net list --filter --type: \(filtered.stdout) \(filtered.stderr)"
        }
        guard let firstLine = filtered.stdout.split(separator: "\n").first,
              let dot = firstLine.firstIndex(of: "."),
              let reqID = Int(firstLine[..<dot]) else {
            return "could not parse request ID from '\(filtered.stdout)'"
        }

        let resHeaders = cli.run("--raw", "net", "show", "\(reqID)", "--res-headers")
        guard resHeaders.status == 0, resHeaders.stdout.localizedCaseInsensitiveContains("x-secret: top-secret-val") else {
            return "net show --res-headers: \(resHeaders.stdout) \(resHeaders.stderr)"
        }
        let resBody = cli.run("--raw", "net", "get", "\(reqID)", "--res-body")
        guard resBody.status == 0, resBody.stdout.contains("\"real\":true") else {
            return "net get --res-body: \(resBody.stdout) \(resBody.stderr)"
        }

        let cleared = cli.run("net", "clear")
        let empty = cli.run("--raw", "net", "list")
        guard cleared.status == 0, empty.stdout.contains("(no requests)") else {
            return "net clear: \(cleared.stdout) / \(empty.stdout)"
        }
        return nil
    }())
    sample("after-net-list")

    // 3. Network mocking: custom status/body/content-type, header removal, mocks list, unmock restores server.
    check("cdp-net-mock", {
        let mockDirect = cli.run("net", "mock", "*/api/data", "--status", "201",
                                 "--body", "{\"mocked\":true}", "--content-type", "application/json")
        guard mockDirect.status == 0 else { return "net mock direct: \(mockDirect.stderr)" }

        let mocksList = cli.run("--raw", "net", "mocks")
        guard mocksList.status == 0, mocksList.stdout.contains("*/api/data") else {
            return "net mocks: \(mocksList.stdout) \(mocksList.stderr)"
        }

        let mockedResult = evalRaw("fetch('/api/data').then(async r => JSON.stringify({ status: r.status, ct: r.headers.get('content-type'), body: await r.text() }))")
        guard mockedResult.contains("\"status\":201"),
              mockedResult.contains("application/json"),
              mockedResult.contains("mocked") else {
            return "mocked fetch result: \(mockedResult)"
        }

        // Replace with header-removal mock against real response.
        let mockHeader = cli.run("net", "mock", "*/api/data", "--remove-header", "X-Secret")
        guard mockHeader.status == 0 else { return "net mock --remove-header: \(mockHeader.stderr)" }

        let strippedResult = evalRaw("fetch('/api/data').then(async r => JSON.stringify({ status: r.status, secret: r.headers.get('x-secret'), keep: r.headers.get('x-keep'), body: await r.text() }))")
        guard strippedResult.contains("\"status\":200"),
              strippedResult.contains("\"secret\":null"),
              strippedResult.contains("\"keep\":\"yes\""),
              strippedResult.contains("real") else {
            return "header-stripped fetch result: \(strippedResult)"
        }

        let unmock = cli.run("net", "unmock", "*/api/data")
        guard unmock.status == 0 else { return "net unmock: \(unmock.stderr)" }

        let restoredResult = evalRaw("fetch('/api/data').then(async r => JSON.stringify({ status: r.status, secret: r.headers.get('x-secret'), body: await r.text() }))")
        guard restoredResult.contains("\"status\":200"),
              restoredResult.contains("\"secret\":\"top-secret-val\""),
              restoredResult.contains("real") else {
            return "restored fetch result after unmock: \(restoredResult)"
        }
        return nil
    }())
    sample("after-net-mock")

    // 4. Cookies: set, get, list, delete, clear.
    check("cdp-cookies", {
        let set1 = cli.run("cookie", "set", "session_id", "abc123", "--path", "/", "--http-only")
        let set2 = cli.run("cookie", "set", "theme", "solarized")
        guard set1.status == 0, set2.status == 0 else { return "cookie set: \(set1.stderr) \(set2.stderr)" }

        let got = cli.run("--raw", "cookie", "get", "session_id")
        guard got.status == 0, got.stdout.contains("session_id=abc123"), got.stdout.contains("httpOnly") else {
            return "cookie get: \(got.stdout) \(got.stderr)"
        }

        let listed = cli.run("--raw", "cookie", "list", "--domain", "127.0.0.1")
        guard listed.status == 0, listed.stdout.contains("session_id=abc123"), listed.stdout.contains("theme=solarized") else {
            return "cookie list: \(listed.stdout) \(listed.stderr)"
        }

        let del = cli.run("cookie", "delete", "session_id")
        let afterDel = cli.run("--raw", "cookie", "list")
        guard del.status == 0, !afterDel.stdout.contains("session_id=abc123"), afterDel.stdout.contains("theme=solarized") else {
            return "cookie delete: \(del.stdout) / \(afterDel.stdout)"
        }

        let clr = cli.run("cookie", "clear")
        let afterClr = cli.run("--raw", "cookie", "list")
        guard clr.status == 0, afterClr.stdout.contains("(no cookies)") else {
            return "cookie clear: \(clr.stdout) / \(afterClr.stdout)"
        }
        return nil
    }())
    sample("after-cookies")

    // 5. State save & load across fresh ephemeral workspaces (cookies + deferred localStorage).
    check("cdp-state-save-load", {
        let setC = cli.run("cookie", "set", "auth_tok", "tok-999")
        guard setC.status == 0 else { return "cookie set for state: \(setC.stderr)" }
        let setLS = evalRaw("() => { localStorage.setItem('user_pref', 'compact-mode'); return 'ok'; }")
        guard setLS == "ok" else { return "set localStorage: '\(setLS)'" }

        let statePath = "\(tempBase)/state.json"
        let saved = cli.run("state", "save", statePath)
        guard saved.status == 0 else { return "state save: \(saved.stderr)" }
        guard fileMode(statePath) == 0o600 else {
            return "state.json permissions \(String(fileMode(statePath) ?? 0, radix: 8)), expected 600"
        }
        let stateText = readFileText(statePath)
        guard stateText.contains("auth_tok"), stateText.contains("user_pref"), stateText.contains("compact-mode") else {
            return "state.json missing expected entries: \(stateText)"
        }

        // Open fresh ephemeral workspace ws2 on about:blank first so localStorage restoration exercises deferred seeding.
        let open2 = cli.run("-w", "ws2", "open")
        guard open2.status == 0 else { return "ws2 open: \(open2.stderr)" }
        let loaded = cli.run("-w", "ws2", "state", "load", statePath)
        guard loaded.status == 0 else { return "ws2 state load: \(loaded.stderr)" }

        let goto2 = cli.run("-w", "ws2", "goto", at("/page"))
        guard goto2.status == 0 else { return "ws2 goto: \(goto2.stderr)" }

        let restoredCookie = cli.run("-w", "ws2", "--raw", "cookie", "get", "auth_tok")
        guard restoredCookie.status == 0, restoredCookie.stdout.contains("auth_tok=tok-999") else {
            return "ws2 cookie not restored: \(restoredCookie.stdout) \(restoredCookie.stderr)"
        }
        let restoredLS = evalRaw("localStorage.getItem('user_pref')", workspace: "ws2")
        guard restoredLS == "compact-mode" else {
            return "ws2 localStorage not restored: '\(restoredLS)'"
        }
        _ = cli.run("ws", "close", "ws2")
        return nil
    }())
    sample("after-state")

    // 6. Screenshot: viewport PNG, element target PNG, --full-page PNG, --2x PNG (width == 2 * 1x width).
    check("cdp-screenshot", {
        let shot1x = "\(tempBase)/view-1x.png"
        let shot2x = "\(tempBase)/view-2x.png"
        let shotEl = "\(tempBase)/card.png"
        let shotFull = "\(tempBase)/full.png"

        let r1 = cli.run("screenshot", "-o", shot1x)
        let r2 = cli.run("screenshot", "--2x", "-o", shot2x)
        let rEl = cli.run("screenshot", "#card", "-o", shotEl)
        let rFull = cli.run("screenshot", "--full-page", "-o", shotFull)
        guard r1.status == 0, r2.status == 0, rEl.status == 0, rFull.status == 0 else {
            return "screenshot failed: \(r1.stderr) \(r2.stderr) \(rEl.stderr) \(rFull.stderr)"
        }
        for path in [shot1x, shot2x, shotEl, shotFull] {
            guard fileMode(path) == 0o600 else {
                return "\(path) mode \(String(fileMode(path) ?? 0, radix: 8)), expected 600"
            }
        }
        guard let d1 = pngDimensions(shot1x),
              let d2 = pngDimensions(shot2x),
              let dEl = pngDimensions(shotEl),
              let dFull = pngDimensions(shotFull) else {
            return "one or more screenshots lacked a valid PNG header"
        }
        guard d2.width == d1.width * 2 else {
            return "2x width \(d2.width) != 2 * 1x width \(d1.width)"
        }
        guard dEl.width > 0 && dEl.width < d1.width && dEl.height > 0 && dEl.height < d1.height else {
            return "element screenshot dims \(dEl) not smaller than viewport \(d1)"
        }
        guard dFull.height > d1.height else {
            return "full-page height \(dFull.height) not taller than viewport \(d1.height)"
        }
        return nil
    }())
    sample("after-screenshot")

    // 7. PDF: A4 and --single-page produce valid %PDF- files at 0600.
    check("cdp-pdf", {
        let pdfA4 = "\(tempBase)/doc-a4.pdf"
        let pdfSingle = "\(tempBase)/doc-single.pdf"
        let rA4 = cli.run("pdf", pdfA4, "--format", "A4")
        let rSingle = cli.run("pdf", "--single-page", "-o", pdfSingle)
        guard rA4.status == 0, rSingle.status == 0 else {
            return "pdf failed: \(rA4.stderr) \(rSingle.stderr)"
        }
        for path in [pdfA4, pdfSingle] {
            guard fileMode(path) == 0o600 else {
                return "\(path) mode \(String(fileMode(path) ?? 0, radix: 8)), expected 600"
            }
            guard let data = FileManager.default.contents(atPath: path),
                  data.starts(with: Data("%PDF-".utf8)) else {
                return "\(path) does not start with %PDF-"
            }
        }
        return nil
    }())
    sample("after-pdf")

    // 8. Viewport: resize 800x600, emulate iphone + dark, then reset off + auto.
    check("cdp-viewport", {
        let resized = cli.run("viewport", "resize", "800", "600")
        guard resized.status == 0 else { return "viewport resize: \(resized.stderr)" }
        let got = cli.run("--raw", "viewport", "get")
        let dims = evalRaw("innerWidth + 'x' + innerHeight")
        guard got.status == 0, got.stdout.contains("- Width: 800"), got.stdout.contains("- Height: 600"), dims == "800x600" else {
            return "viewport after resize: get=\(got.stdout) eval=\(dims)"
        }

        let emu = cli.run("viewport", "emulate", "--device", "iphone", "--color-scheme", "dark")
        guard emu.status == 0 else { return "viewport emulate iphone/dark: \(emu.stderr)" }
        let dark = evalRaw("String(matchMedia('(prefers-color-scheme: dark)').matches)")
        let touch = Int(evalRaw("String(navigator.maxTouchPoints)")) ?? 0
        let width = Int(evalRaw("String(innerWidth)")) ?? 0
        guard dark == "true", touch > 0, width == 390 else {
            return "iphone/dark check failed: dark=\(dark) touch=\(touch) width=\(width)"
        }

        let reset = cli.run("viewport", "emulate", "--device", "off", "--color-scheme", "auto")
        guard reset.status == 0 else { return "viewport emulate off/auto: \(reset.stderr)" }
        let widthAfter = Int(evalRaw("String(innerWidth)")) ?? 0
        guard widthAfter != 390 else {
            return "viewport width stayed 390 after --device off"
        }
        return nil
    }())
    sample("after-viewport")

    // 9. Ask: non-activating AskBar resolves automatically when page appends DONE_MARKER.
    check("cdp-ask", {
        let armed = evalRaw("() => { setTimeout(() => { const p = document.createElement('p'); p.id = 'done-marker'; p.textContent = 'DONE_MARKER'; document.body.appendChild(p); }, 1000); return 'armed'; }")
        guard armed == "armed" else { return "could not arm timer: \(armed)" }

        let group = DispatchGroup()
        var askResult: ProcessResult?
        group.enter()
        DispatchQueue.global().async {
            askResult = cli.run("ask", "Waiting for marker", "--text", "DONE_MARKER", "--timeout", "15")
            group.leave()
        }
        // Sample window order while the AskBar is actually on screen.
        usleep(350_000)
        sample("during-ask")
        group.wait()

        guard let res = askResult, res.status == 0 else {
            return "ask failed: \(askResult?.status ?? -1) \(askResult?.stdout ?? "") \(askResult?.stderr ?? "")"
        }
        guard res.stdout.contains("DONE_MARKER") || res.stdout.contains("condition met") else {
            return "unexpected ask output: \(res.stdout)"
        }
        return nil
    }())
    sample("after-ask")

    // 10. Focus, window order, clean quit, and zero lingering processes.
    sample("before-quit")
    check("cdp-no-secure-input", secureLeaks.isEmpty ? nil : secureLeaks.joined(separator: "; "))
    let quit = cli.run("quit")
    let left: [pid_t] = {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if matchingPIDs(pattern: appPath).isEmpty { return [] }
            usleep(100_000)
        }
        return matchingPIDs(pattern: appPath)
    }()
    check("cdp-quit-clean", {
        guard quit.status == 0 else { return "quit: \(quit.status) \(quit.stderr)" }
        if !left.isEmpty { return "Autoweb processes still running after quit: \(left)" }
        let last = readFileText(stderrLog).split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        return last == "autoweb: shutdown" ? nil : "stderr did not end with 'autoweb: shutdown' (last line: '\(last)')"
    }())
    check("cdp-no-lingering-processes", matchingPIDs(pattern: appPath).isEmpty ? nil : "still running: \(matchingPIDs(pattern: appPath))")

    reportWindowNeverRaised(tracker)
    reportNeverFrontmost(sampler: sampler, appID: appID, asns: asns)
}

private struct CDPCLI {
    let path: String
    let env: [String: String]

    init(path: String, root: String) {
        self.path = path
        var env = ProcessInfo.processInfo.environment
        env["AUTOWEB_WORKSPACE"] = nil
        env["AUTOWEB_APP"] = nil
        env["AUTOWEB_INSTANT"] = nil
        env["AUTOWEB_ROOT"] = root
        self.env = env
    }

    func run(_ args: String...) -> ProcessResult {
        runProcess(path, args, env: env)
    }
}

private func fileMode(_ path: String) -> mode_t? {
    var st = stat()
    guard lstat(path, &st) == 0 else { return nil }
    return st.st_mode & 0o777
}

private func pngDimensions(_ path: String) -> (width: Int, height: Int)? {
    guard let data = FileManager.default.contents(atPath: path), data.count >= 24 else { return nil }
    let sig: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    guard Array(data.prefix(8)) == sig else { return nil }
    let w = (Int(data[16]) << 24) | (Int(data[17]) << 16) | (Int(data[18]) << 8) | Int(data[19])
    let h = (Int(data[20]) << 24) | (Int(data[21]) << 16) | (Int(data[22]) << 8) | Int(data[23])
    return (w, h)
}

private func makeCDPServer() throws -> TestHTTPServer {
    let pageHTML = """
        <!doctype html>
        <html>
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <title>cdp-test</title>
          <link rel="stylesheet" href="/style.css">
          <script src="/app.js"></script>
        </head>
        <body>
          <div id="card">CDP Card</div>
          <div id="tall">Tall page body</div>
        </body>
        </html>
        """
    let css = """
        body { margin: 0; font: 16px sans-serif; background: #fff; color: #111; }
        #card { width: 240px; height: 120px; background: #2244aa; color: #fff; padding: 12px; box-sizing: border-box; }
        #tall { height: 2200px; padding: 12px; }
        """
    let js = "window.appLoaded = true;"

    let server = try TestHTTPServer(name: "cdp-pages") { requestLine in
        let parts = requestLine.split(separator: " ")
        let target = parts.count == 3 ? URLComponents(string: String(parts[1])) : nil
        switch target?.path {
        case "/page":
            return ("200 OK", pageHTML, htmlType)
        case "/style.css":
            return ("200 OK", css, "text/css; charset=utf-8")
        case "/app.js":
            return ("200 OK", js, "application/javascript; charset=utf-8")
        case "/api/data":
            return ("200 OK", "{\"real\":true}", "application/json")
        default:
            return ("404 Not Found", "not found", "text/plain; charset=utf-8")
        }
    }
    server.extraHeaders = { line in
        if line.contains("/api/data") {
            return ["X-Secret: top-secret-val", "X-Keep: yes"]
        }
        return []
    }
    try server.start()
    return server
}
