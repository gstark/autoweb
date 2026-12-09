import Darwin
import Foundation

// End-to-end verification of CDP-backed commands through the real autoweb CLI:
// console, net (list/show/export/clear/mock/mocks/unmock), cookie, state (save/load across workspaces), storage, tab clone,
// screenshot (viewport, element, full-page, 2x, --baseline diff), pdf (A4, single-page), viewport (resize, emulate),
// permissions (grant, reset), and ask (non-activating AskBar resolved by page condition).
func runCDPSuite(_ args: SuiteArgs) {
    let ctx = SelftestContext(name: "cdp", appPath: args.appPath, appID: args.appID)
    defer { ctx.cleanup() }
    let tempBase = ctx.tempBase

    let server: TestHTTPServer
    do {
        server = try makeCDPServer()
    } catch {
        fail("cdp-server", "\(error)")
        return
    }
    defer { _ = server.stop() }
    func at(_ path: String) -> String { "http://127.0.0.1:\(server.port)\(path)" }

    guard ctx.launchProductApp(checkName: "cdp-launch") != nil else {
        ctx.finish(secureInputCheck: "cdp-no-secure-input")
        return
    }
    let cli = ctx.cli()
    func sample(_ stage: String) { ctx.sample(stage) }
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
        // The next command must report unread errors in ### Page, once the page's timer has thrown.
        var ping = ProcessResult(status: -1, stdout: "", stderr: "")
        waitUntil(timeout: 3, pollInterval: 0.2) {
            ping = cli.run("eval", "1+1")
            return ping.stdout.contains("unread error")
        }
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

    // 2b. Network HAR export: -o and positional [file] with --filter/--type, valid HAR 1.2 JSON at 0600.
    check("cdp-net-export", {
        let fetchedAPI = evalRaw("fetch('/api/data?q=har').then(r => r.text())")
        let fetchedJS = evalRaw("fetch('/app.js').then(r => r.text())")
        guard fetchedAPI.contains("\"real\":true"), fetchedJS.contains("appLoaded") else {
            return "fetches for HAR export failed: api='\(fetchedAPI)' js='\(fetchedJS)'"
        }

        let harPath = "\(tempBase)/trace.har"
        let exported = cli.run("net", "export", "-o", harPath)
        guard exported.status == 0, exported.stdout.contains("saved \(harPath)") else {
            return "net export -o: \(exported.status) \(exported.stdout) \(exported.stderr)"
        }
        guard fileMode(harPath) == 0o600 else {
            return "trace.har mode \(octal(fileMode(harPath))), expected 600"
        }
        guard let harData = FileManager.default.contents(atPath: harPath),
              let root = try? JSONSerialization.jsonObject(with: harData) as? [String: Any],
              let log = root["log"] as? [String: Any],
              log["version"] as? String == "1.2",
              let creator = log["creator"] as? [String: Any],
              creator["name"] as? String == "autoweb",
              let entries = log["entries"] as? [[String: Any]] else {
            return "trace.har is not valid HAR 1.2 JSON"
        }
        guard let apiEntry = entries.first(where: { ($0["request"] as? [String: Any])?["url"] as? String == at("/api/data?q=har") }),
              let req = apiEntry["request"] as? [String: Any],
              let res = apiEntry["response"] as? [String: Any],
              let query = req["queryString"] as? [[String: Any]],
              let content = res["content"] as? [String: Any],
              let timings = apiEntry["timings"] as? [String: Any],
              let time = apiEntry["time"] as? Double else {
            return "trace.har missing expected /api/data?q=har entry: \(entries.count) entries"
        }
        guard req["method"] as? String == "GET",
              query.contains(where: { $0["name"] as? String == "q" && $0["value"] as? String == "har" }),
              res["status"] as? Int == 200,
              (content["text"] as? String)?.contains("\"real\":true") == true,
              time >= 0,
              timings["wait"] != nil,
              apiEntry["cache"] is [String: Any] else {
            return "trace.har entry fields did not match HAR 1.2 expectations"
        }

        let filteredPath = "\(tempBase)/filtered.har"
        let filteredExport = cli.run("net", "export", filteredPath, "--filter", "/api/data", "--type", "fetch")
        guard filteredExport.status == 0 else {
            return "net export filtered: \(filteredExport.stderr)"
        }
        guard fileMode(filteredPath) == 0o600 else {
            return "filtered.har mode \(octal(fileMode(filteredPath))), expected 600"
        }
        guard let fData = FileManager.default.contents(atPath: filteredPath),
              let fRoot = try? JSONSerialization.jsonObject(with: fData) as? [String: Any],
              let fLog = fRoot["log"] as? [String: Any],
              let fEntries = fLog["entries"] as? [[String: Any]],
              fEntries.count == 1,
              ((fEntries[0]["request"] as? [String: Any])?["url"] as? String)?.contains("/api/data") == true else {
            return "filtered.har did not contain exactly the filtered /api/data fetch entry"
        }
        return nil
    }())
    sample("after-net-export")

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
            return "state.json permissions \(octal(fileMode(statePath))), expected 600"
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

    // 5b. Web Storage: localStorage and sessionStorage CRUD, a redacted secret value, and the http(s)-only rule.
    check("cdp-storage", {
        func storage(_ words: String...) -> ProcessResult { cli.run(["-w", "st", "--raw", "storage"] + words) }
        func out(_ r: ProcessResult) -> String { r.stdout.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard cli.run("-w", "st", "open", at("/page")).status == 0 else { return "st open failed" }

        for scope in ["local", "session"] {
            let area = scope == "local" ? "localStorage" : "sessionStorage"
            let empty = storage("list", "--scope", scope)
            guard empty.status == 0, out(empty) == "(empty)" else { return "\(scope) list before set: \(empty.stdout) \(empty.stderr)" }
            guard storage("set", "b", "two words", "--scope", scope).status == 0,
                  storage("set", "a", "1", "--scope", scope).status == 0 else { return "\(scope) set failed" }
            let listed = storage("list", "--scope", scope)
            guard out(listed) == "a=1\nb=two words" else { return "\(scope) list: '\(listed.stdout)' \(listed.stderr)" }
            let got = storage("get", "b", "--scope", scope)
            guard got.status == 0, out(got) == "two words" else { return "\(scope) get: \(got.stdout) \(got.stderr)" }
            guard evalRaw("\(area).getItem('a')", workspace: "st") == "1" else { return "\(scope) set did not reach \(area)" }
            guard storage("delete", "a", "--scope", scope).status == 0 else { return "\(scope) delete failed" }
            let gone = storage("get", "a", "--scope", scope)
            guard gone.status != 0, gone.stderr.contains("no item named a") else {
                return "\(scope) get after delete: \(gone.status) \(gone.stdout) \(gone.stderr)"
            }
            let cleared = storage("clear", "--scope", scope)
            guard cleared.status == 0, out(cleared).contains("cleared 1 item"),
                  out(storage("list", "--scope", scope)) == "(empty)" else { return "\(scope) clear: \(cleared.stdout)" }
        }

        // The scopes are apart: a session item is not in localStorage.
        _ = storage("set", "only-session", "x", "--scope", "session")
        guard storage("get", "only-session").status != 0 else { return "a session item showed up in localStorage" }
        guard storage("list", "--scope", "cookies").status != 0 else { return "--scope cookies was accepted" }

        // A secret value reaches the page but never a reply.
        let secret = "hunter2-storage-secret"
        let secretPath = "\(tempBase)/storage-secret.txt"
        guard FileManager.default.createFile(atPath: secretPath, contents: Data((secret + "\n").utf8)) else {
            return "could not write \(secretPath)"
        }
        let setSecret = storage("set", "token", "--secret-file", secretPath)
        guard setSecret.status == 0 else { return "storage set --secret-file: \(setSecret.stderr)" }
        guard evalRaw("String(localStorage.getItem('token').length)", workspace: "st") == String(secret.count) else {
            return "the secret did not reach localStorage"
        }
        let listedSecret = storage("list")
        let gotSecret = storage("get", "token")
        guard listedSecret.status == 0, listedSecret.stdout.contains("token="), gotSecret.status == 0,
              !(listedSecret.stdout + listedSecret.stderr + gotSecret.stdout + gotSecret.stderr).contains(secret) else {
            return "the secret was not hidden: \(listedSecret.stdout) / \(gotSecret.stdout)"
        }

        // A page without an http(s) origin has no storage to name.
        guard cli.run("-w", "st-blank", "open").status == 0 else { return "st-blank open failed" }
        let blank = cli.run("-w", "st-blank", "storage", "list")
        guard blank.status != 0, blank.stderr.contains("http or https") else {
            return "storage on about:blank: \(blank.status) \(blank.stdout) \(blank.stderr)"
        }
        _ = cli.run("ws", "close", "st-blank")
        return nil
    }())
    sample("after-storage")

    // 5c. tab clone: a new tab after the current one, same URL, with a one-time copy of its sessionStorage.
    check("cdp-tab-clone", {
        guard cli.run("-w", "st", "storage", "set", "cart", "3 items", "--scope", "session").status == 0 else {
            return "seed sessionStorage failed"
        }
        let sourceTab = evalRaw("location.href", workspace: "st")
        let cloned = cli.run("-w", "st", "tab", "clone")
        guard cloned.status == 0, cloned.stdout.contains("cloned tab"), cloned.stdout.contains("item") else {
            return "tab clone: \(cloned.status) \(cloned.stdout) \(cloned.stderr)"
        }
        guard evalRaw("location.href", workspace: "st") == sourceTab else { return "the clone is not at \(sourceTab)" }
        guard evalRaw("sessionStorage.getItem('cart')", workspace: "st") == "3 items" else {
            return "the clone lacks the sessionStorage item: '\(evalRaw("JSON.stringify(sessionStorage)", workspace: "st"))'"
        }
        // The copy is for the first load only: a removed item stays removed after a reload.
        _ = evalRaw("sessionStorage.removeItem('cart')", workspace: "st")
        guard cli.run("-w", "st", "reload").status == 0 else { return "reload of the clone failed" }
        let afterReload = evalRaw("String(sessionStorage.getItem('cart'))", workspace: "st")
        guard afterReload == "null" else { return "the clone script ran again after reload: '\(afterReload)'" }
        let tabs = cli.run("-w", "st", "--raw", "tab", "list").stdout
        guard tabs.split(separator: "\n").count == 2 else { return "expected 2 tabs after clone: \(tabs)" }
        _ = cli.run("ws", "close", "st")
        return nil
    }())
    sample("after-tab-clone")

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
                return "\(path) mode \(octal(fileMode(path))), expected 600"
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

    // 6b. Screenshot --baseline: the same element diffs at 0%, a changed background diffs above 0% and writes a 0600
    // diff PNG, and --diff-out alone is refused.
    check("cdp-screenshot-diff", {
        let base = "\(tempBase)/card-base.png"
        let again = "\(tempBase)/card-again.png"
        let changed = "\(tempBase)/card-changed.png"
        let diffPNG = "\(tempBase)/card-diff.png"
        defer { _ = evalRaw("() => { document.getElementById('card').style.background = ''; return 'ok'; }") }

        let rBase = cli.run("screenshot", "#card", "-o", base)
        guard rBase.status == 0 else { return "baseline screenshot: \(rBase.stderr)" }
        let same = cli.run("screenshot", "#card", "-o", again, "--baseline", base)
        guard same.status == 0, same.stdout.contains("### Diff"), same.stdout.contains("- Changed: 0/"),
              same.stdout.contains("(0.00%)") else {
            return "self diff not 0%: \(same.stdout) \(same.stderr)"
        }

        let repaint = evalRaw("() => { document.getElementById('card').style.background = '#ff8800'; return 'ok'; }")
        guard repaint == "ok" else { return "repaint card: '\(repaint)'" }
        let diff = cli.run("--json", "screenshot", "#card", "-o", changed, "--baseline", base, "--diff-out", diffPNG)
        guard diff.status == 0,
              let object = try? JSONSerialization.jsonObject(with: Data(diff.stdout.utf8)) as? [String: Any],
              let fields = object["diff"] as? [String: Any],
              let changedText = fields["changed"] as? String else {
            return "diff --json: \(diff.stdout) \(diff.stderr)"
        }
        guard !changedText.hasPrefix("0/"), !changedText.contains("(0.00%)") else {
            return "repainted card reported no change: \(changedText)"
        }
        guard fileMode(diffPNG) == 0o600, let dDiff = pngDimensions(diffPNG), let dBase = pngDimensions(base),
              dDiff.width == dBase.width, dDiff.height == dBase.height else {
            return "diff PNG missing, not 0600, or wrong size at \(diffPNG)"
        }

        let orphan = cli.run("screenshot", "#card", "-o", again, "--diff-out", diffPNG)
        guard orphan.status != 0, orphan.stderr.contains("--diff-out needs --baseline") else {
            return "--diff-out without --baseline: \(orphan.status) \(orphan.stderr)"
        }
        let missing = cli.run("screenshot", "#card", "-o", again, "--baseline", "\(tempBase)/no-such.png")
        guard missing.status != 0, missing.stderr.contains("no-such.png") else {
            return "missing baseline: \(missing.status) \(missing.stderr)"
        }
        return nil
    }())
    sample("after-screenshot-diff")

    // 6c. Screenshot --annotate: overlays [eN] badges, leaves 0 overlay nodes in DOM, and keeps refs clickable.
    check("cdp-screenshot-annotate", {
        let opened = cli.run("tab", "new", at("/annotate"))
        guard opened.status == 0 else { return "tab new /annotate: \(opened.stderr)" }
        defer { _ = cli.run("tab", "close") }

        let plainPath = "\(tempBase)/annotate-plain.png"
        let annotatedPath = "\(tempBase)/annotate-view.png"
        let fullAnnotatedPath = "\(tempBase)/annotate-full.png"

        let plain = cli.run("screenshot", "-o", plainPath)
        let annotated = cli.run("screenshot", "--annotate", "-o", annotatedPath)
        guard plain.status == 0, annotated.status == 0 else {
            return "annotated screenshot failed: plain=\(plain.stderr) annotated=\(annotated.stderr)"
        }
        guard fileMode(annotatedPath) == 0o600 else {
            return "\(annotatedPath) mode \(octal(fileMode(annotatedPath))), expected 600"
        }
        guard pngDimensions(annotatedPath) != nil else {
            return "annotated screenshot lacked a valid PNG header"
        }
        guard annotated.stdout.contains("3 refs annotated") else {
            return "expected '3 refs annotated' in output: \(annotated.stdout)"
        }
        if let plainBytes = FileManager.default.contents(atPath: plainPath),
           let annotatedBytes = FileManager.default.contents(atPath: annotatedPath) {
            guard plainBytes != annotatedBytes else {
                return "annotated screenshot bytes identical to unannotated screenshot"
            }
        } else {
            return "could not read screenshot bytes for comparison"
        }
        let lingering = evalRaw("String(document.querySelectorAll('#__autoweb_annotate_overlay__').length)")
        guard lingering == "0" else {
            return "overlay nodes remained in DOM after screenshot --annotate: \(lingering)"
        }

        // Verify refs populated by screenshot --annotate remain live and clickable without a separate snapshot.
        let btnRef = evalRaw("window.__autoweb?.ids?.get(document.getElementById('annotate-btn')) || ''")
        guard btnRef.hasPrefix("e") else {
            return "expected live eN ref on #annotate-btn after screenshot --annotate, got '\(btnRef)'"
        }
        let clicked = cli.run("--instant", "click", btnRef)
        guard clicked.status == 0 else {
            return "click \(btnRef) failed: \(clicked.stdout) \(clicked.stderr)"
        }
        let clickCount = evalRaw("String(window.annotateClicks || 0)")
        guard clickCount == "1" else {
            return "expected click count 1 after clicking \(btnRef), got '\(clickCount)'"
        }

        // Verify --full-page --annotate includes below-the-fold interactive refs and cleans up.
        let fullAnnotated = cli.run("screenshot", "--full-page", "--annotate", "-o", fullAnnotatedPath)
        guard fullAnnotated.status == 0,
              pngDimensions(fullAnnotatedPath) != nil,
              fullAnnotated.stdout.contains("4 refs annotated") else {
            return "full-page annotated screenshot failed: \(fullAnnotated.stdout) \(fullAnnotated.stderr)"
        }
        let lingeringFull = evalRaw("String(document.querySelectorAll('#__autoweb_annotate_overlay__').length)")
        guard lingeringFull == "0" else {
            return "overlay nodes remained in DOM after --full-page --annotate: \(lingeringFull)"
        }
        return nil
    }())
    sample("after-screenshot-annotate")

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
                return "\(path) mode \(octal(fileMode(path))), expected 600"
            }
            guard let data = FileManager.default.contents(atPath: path),
                  data.starts(with: Data("%PDF-".utf8)) else {
                return "\(path) does not start with %PDF-"
            }
        }
        return nil
    }())
    sample("after-pdf")

    // 8. Viewport: resize 800x600, emulate device presets (iphone, ipad, pixel, desktop), media & environment overrides, then reset.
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

        // Switch to ipad and add reduced-motion without clobbering dark color-scheme.
        let emuIpad = cli.run("viewport", "emulate", "--device", "ipad", "--reduced-motion", "reduce")
        guard emuIpad.status == 0 else { return "viewport emulate ipad: \(emuIpad.stderr)" }
        let ipadWidth = Int(evalRaw("String(innerWidth)")) ?? 0
        let ipadUA = evalRaw("navigator.userAgent")
        let darkStill = evalRaw("String(matchMedia('(prefers-color-scheme: dark)').matches)")
        let reduced = evalRaw("String(matchMedia('(prefers-reduced-motion: reduce)').matches)")
        guard ipadWidth == 820, ipadUA.contains("iPad"), darkStill == "true", reduced == "true" else {
            return "ipad/reduced-motion check failed: width=\(ipadWidth) ua=\(ipadUA) dark=\(darkStill) reduced=\(reduced)"
        }

        // Switch to pixel and set timezone, locale, and custom user-agent.
        let emuPixel = cli.run("viewport", "emulate", "--device", "pixel",
                               "--timezone", "Asia/Tokyo", "--locale", "fr-FR",
                               "--user-agent", "AutowebSelftest/1.0")
        guard emuPixel.status == 0 else { return "viewport emulate pixel/env: \(emuPixel.stderr)" }
        let pixelWidth = Int(evalRaw("String(innerWidth)")) ?? 0
        let tz = evalRaw("Intl.DateTimeFormat().resolvedOptions().timeZone")
        let loc = evalRaw("Intl.DateTimeFormat().resolvedOptions().locale")
        let customUA = evalRaw("navigator.userAgent")
        guard pixelWidth == 412, tz == "Asia/Tokyo", loc.hasPrefix("fr"), customUA == "AutowebSelftest/1.0" else {
            return "pixel/env check failed: width=\(pixelWidth) tz=\(tz) loc=\(loc) ua=\(customUA)"
        }

        // Verify viewport get reports all active overrides.
        let gotEmu = cli.run("--raw", "viewport", "get")
        guard gotEmu.status == 0,
              gotEmu.stdout.contains("- Device: pixel"),
              gotEmu.stdout.contains("- Color scheme: dark"),
              gotEmu.stdout.contains("- Reduced motion: reduce"),
              gotEmu.stdout.contains("- Timezone: Asia/Tokyo"),
              gotEmu.stdout.contains("- Locale: fr-FR"),
              gotEmu.stdout.contains("- User agent: AutowebSelftest/1.0") else {
            return "viewport get missing active overrides: \(gotEmu.stdout) \(gotEmu.stderr)"
        }

        // Desktop preset restores desktop viewport and non-touch state.
        let emuDesktop = cli.run("viewport", "emulate", "--device", "desktop")
        guard emuDesktop.status == 0 else { return "viewport emulate desktop: \(emuDesktop.stderr)" }
        let desktopDims = evalRaw("innerWidth + 'x' + innerHeight")
        let desktopTouch = Int(evalRaw("String(navigator.maxTouchPoints)")) ?? -1
        guard desktopDims == "1440x900", desktopTouch == 0 else {
            return "desktop check failed: dims=\(desktopDims) touch=\(desktopTouch)"
        }

        // Reset all overrides.
        let reset = cli.run("viewport", "emulate", "--device", "off", "--color-scheme", "auto",
                            "--reduced-motion", "auto", "--timezone", "auto", "--locale", "auto", "--user-agent", "auto")
        guard reset.status == 0 else { return "viewport emulate reset: \(reset.stderr)" }
        let widthAfter = Int(evalRaw("String(innerWidth)")) ?? 0
        let uaAfter = evalRaw("navigator.userAgent")
        let gotReset = cli.run("--raw", "viewport", "get")
        guard widthAfter != 1440,
              uaAfter != "AutowebSelftest/1.0",
              !gotReset.stdout.contains("- Device:"),
              !gotReset.stdout.contains("- Timezone:"),
              !gotReset.stdout.contains("- Locale:"),
              !gotReset.stdout.contains("- Reduced motion:"),
              !gotReset.stdout.contains("- User agent:") else {
            return "viewport reset incomplete: width=\(widthAfter) ua=\(uaAfter) get=\(gotReset.stdout)"
        }
        return nil
    }())
    sample("after-viewport")

    // 8b. Permissions: grant on current tab origin and explicit --origin, reject unknown names, and reset via CDP.
    // Note: CEF's CDP Browser.grantPermissions targets CEF's global BrowserContext rather than AWProfile's custom
    // CefRequestContext, so this verifies the CDP round-trip and CLI behavior without asserting navigator.permissions.query.
    check("cdp-permissions", {
        let origin = "http://127.0.0.1:\(server.port)"
        let granted = cli.run("permissions", "grant", "geolocation", "notifications")
        guard granted.status == 0,
              granted.stdout.contains("granted geolocation, notifications for \(origin)") else {
            return "permissions grant (default origin): status=\(granted.status) out=\(granted.stdout) err=\(granted.stderr)"
        }

        let explicit = cli.run("permissions", "grant", "clipboard-read", "camera", "--origin", "https://example.com/app")
        guard explicit.status == 0,
              explicit.stdout.contains("granted clipboard-read, camera for https://example.com") else {
            return "permissions grant (--origin): status=\(explicit.status) out=\(explicit.stdout) err=\(explicit.stderr)"
        }

        let bad = cli.run("permissions", "grant", "not-a-real-permission")
        guard bad.status != 0, bad.stderr.contains("geolocation") else {
            return "expected unknown permission to fail listing valid names: status=\(bad.status) stderr=\(bad.stderr)"
        }

        let reset = cli.run("permissions", "reset")
        guard reset.status == 0, reset.stdout.contains("reset permissions") else {
            return "permissions reset: status=\(reset.status) out=\(reset.stdout) err=\(reset.stderr)"
        }
        return nil
    }())
    sample("after-permissions")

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
        // Sample window order while the AskBar is on screen. It lives in the window's content and gives no outside
        // signal, so this waits a beat that is well inside the marker's 1 s delay.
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
    ctx.quitClean(cli: cli, prefix: "cdp-")
    ctx.finish(secureInputCheck: "cdp-no-secure-input")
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

    let annotateHTML = """
        <!doctype html>
        <html>
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <title>annotate-test</title>
          <style>
            body { margin: 16px; font: 16px sans-serif; background: #fff; color: #111; }
            .row { display: flex; gap: 16px; align-items: center; margin-bottom: 16px; }
            .spacer { height: 1800px; }
          </style>
        </head>
        <body>
          <h1>Annotate Test</h1>
          <div class="row">
            <button id="annotate-btn" onclick="window.annotateClicks=(window.annotateClicks||0)+1; this.textContent='Clicked '+window.annotateClicks">Click Me</button>
            <a id="annotate-link" href="#below-btn">Jump</a>
            <input id="annotate-input" type="text" aria-label="Name" />
          </div>
          <div class="spacer"></div>
          <button id="below-btn">Below Fold</button>
        </body>
        </html>
        """

    let server = try TestHTTPServer(name: "cdp-pages") { requestLine in
        switch requestTarget(requestLine).path {
        case "/page":
            return ("200 OK", pageHTML, htmlType)
        case "/annotate":
            return ("200 OK", annotateHTML, htmlType)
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
