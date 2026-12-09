import Darwin
import Foundation

// Playwright's connectOverCDP against the spike window's raw CEF port: it sees every request context's pages, reads
// and drives them, coexists with the app's own CDP calls, and page.bringToFront() never activates Autoweb.
func runPlaywrightSuite(_ args: SuiteArgs) {
    let ctx = SelftestContext(name: "playwright", appPath: args.appPath, appID: args.appID)
    defer { ctx.cleanup() }
    guard let (nodePath, scriptPath) = playwrightTools() else { return }

    let origin: TestHTTPServer
    do {
        origin = try makeOriginServer(testPagePath: args.testPagePath)
    } catch {
        fail("test-servers", "\(error)")
        return
    }
    defer { _ = origin.stop() }
    func pageURL(_ id: String) -> String { "http://127.0.0.1:\(origin.port)/testpage?b=\(id)" }
    let startURL = "http://127.0.0.1:\(origin.port)/"

    let app = ctx.launchSpikeApp(startURL: startURL)
    if let error = app.launchError {
        fail("launch", error)
        return
    }
    guard let mainWS = waitForPageWebSocket(port: app.cdpPort, timeout: 15.0, matching: { $0 == startURL }) else {
        fail("launch", "no \(startURL) page target within 15 s")
        return
    }
    ctx.sample("after-launch")

    // Navigate main to /testpage?b=main via our Swift CDP client, then close it before Playwright attaches.
    let mainURL = pageURL("main")
    let alphaURL = pageURL("alpha")
    let betaURL = pageURL("beta")

    do {
        let mainSetup = CDPClient(wsURL: mainWS)
        defer { mainSetup.close() }
        let res = try mainSetup.call("Page.navigate", params: ["url": mainURL], timeout: 15.0)
        if let errText = res["errorText"] as? String {
            fail("setup-pages", "Page.navigate main failed: \(errText)")
            return
        }
        guard mainSetup.waitFor("document.readyState === 'complete' && document.title === 'Autoweb Selftest'", timeout: 15.0) else {
            fail("setup-pages", "main did not load \(mainURL)")
            return
        }
    } catch {
        fail("setup-pages", "main setup failed: \(error)")
        return
    }

    for (id, spec, url) in [("alpha", "persistent:alpha", alphaURL), ("beta", "ephemeral:beta", betaURL)] {
        let reply = app.control("open \(id) \(spec) \(url)")
        if reply != "ok" {
            fail("setup-pages", "open \(id) failed: \(reply)")
            return
        }
        guard let ws = waitForPageWebSocket(port: app.cdpPort, timeout: 15.0, matching: { $0 == url }) else {
            fail("setup-pages", "no CDP page target for \(url) within 15 s")
            return
        }
        let setupClient = CDPClient(wsURL: ws)
        let loaded = setupClient.waitFor("document.readyState === 'complete' && document.title === 'Autoweb Selftest'", timeout: 15.0)
        setupClient.close()
        if !loaded {
            fail("setup-pages", "\(id) did not finish loading \(url)")
            return
        }
    }
    ctx.sample("after-setup-pages")

    let endpoint = "http://127.0.0.1:\(app.cdpPort)"

    // Run 1: connect, find main, pause while connected to exercise internal ExecuteDevToolsMethod, then read/drive/disconnect.
    var internalControlReply = ""
    var internalCDPResultLine: String?
    let mainRun = runPlaywright(
        node: nodePath,
        script: scriptPath,
        config: [
            "endpoint": endpoint,
            "pageUrl": mainURL,
            "steps": ["connect", "find-page", "title", "click", "fill", "evaluate", "disconnect"],
            "pauseAfter": "find-page",
        ],
        onPause: {
            let cmd = #"cdp main Runtime.evaluate {"expression":"document.title","returnByValue":true}"#
            let resultPrefix = "autoweb: cdp-result browser=main method=Runtime.evaluate "
            let beforeCount = app.log().components(separatedBy: "\n").filter { $0.hasPrefix(resultPrefix) }.count
            internalControlReply = app.control(cmd)
            if internalControlReply == "ok" {
                if let logText = app.waitForLog(timeout: 10.0, { text in
                    text.components(separatedBy: "\n").filter { $0.hasPrefix(resultPrefix) }.count > beforeCount
                }) {
                    internalCDPResultLine = logText.components(separatedBy: "\n").last(where: { $0.hasPrefix(resultPrefix) })
                }
            }
        }
    )
    mainRun.logStderr("main")
    ctx.sample("after-pw-main")

    // 1. pw-connect
    let connectFailure: String? = {
        guard let info = mainRun.step("connect") else {
            return mainRun.why("connect")
        }
        let version = info["version"] as? String ?? "?"
        let contextCount = info["contextCount"] as? Int ?? -1
        let contexts = info["contexts"] as? [[String]] ?? []
        print("NOTE pw-connect version=\(version) contextCount=\(contextCount) contexts=\(contexts)")
        let allURLs = Set(contexts.flatMap { $0 })
        let missing = [mainURL, alphaURL, betaURL].filter { !allURLs.contains($0) }
        if !missing.isEmpty {
            return "missing pages in Playwright contexts: \(missing); seen: \(contexts)"
        }
        return nil
    }()
    check("pw-connect", connectFailure)

    // 2. pw-read
    let readFailure: String? = {
        var issues: [String] = []
        if let title = mainRun.step("title")?["title"] as? String {
            if title != "Autoweb Selftest" {
                issues.append("title was '\(title)', expected 'Autoweb Selftest'")
            }
        } else {
            issues.append("title: \(mainRun.why("title"))")
        }
        if let href = mainRun.step("evaluate")?["href"] as? String {
            if href != mainURL {
                issues.append("location.href was '\(href)', expected '\(mainURL)'")
            }
        } else {
            issues.append("evaluate: \(mainRun.why("evaluate"))")
        }
        return issues.isEmpty ? nil : issues.joined(separator: "; ")
    }()
    check("pw-read", readFailure)

    // 3. pw-drive (main and alpha)
    let alphaRun = runPlaywright(
        node: nodePath,
        script: scriptPath,
        config: [
            "endpoint": endpoint,
            "pageUrl": alphaURL,
            "steps": ["connect", "find-page", "click", "fill", "disconnect"],
        ]
    )
    alphaRun.logStderr("alpha")
    ctx.sample("after-pw-alpha")

    func checkDrive(_ label: String, _ run: PlaywrightRun) -> [String] {
        var issues: [String] = []
        if run.step("find-page") == nil {
            issues.append("\(label) find-page: \(run.why("find-page"))")
            return issues
        }
        if let click = run.step("click") {
            let text = click["text"] as? String ?? "<nil>"
            let trusted = (click["isTrusted"] as? Bool) == true
            if text != "clicked" || !trusted {
                issues.append("\(label) click: text='\(text)' isTrusted=\(trusted)")
            }
        } else {
            issues.append("\(label) click: \(run.why("click"))")
        }
        if let fill = run.step("fill") {
            let val = fill["value"] as? String ?? "<nil>"
            if val != "from playwright" {
                issues.append("\(label) fill: value='\(val)', expected 'from playwright'")
            }
        } else {
            issues.append("\(label) fill: \(run.why("fill"))")
        }
        return issues
    }
    let driveIssues = checkDrive("main", mainRun) + checkDrive("alpha", alphaRun)
    check("pw-drive", driveIssues.isEmpty ? nil : driveIssues.joined(separator: "; "))

    // 4. pw-internal-cdp-coexist
    let coexistFailure: String? = {
        var issues: [String] = []
        if internalControlReply != "ok" {
            issues.append("internal cdp control failed: \(internalControlReply)")
        } else if let line = internalCDPResultLine {
            print("NOTE internal-cdp \(line)")
            if !line.contains(" ok=true ") {
                issues.append("internal cdp returned non-ok: \(line)")
            } else if !line.contains("Autoweb Selftest") {
                issues.append("internal cdp result did not contain expected title: \(line)")
            }
        } else {
            issues.append("no 'autoweb: cdp-result' line within 10 s")
        }

        for step in ["title", "click", "fill", "evaluate", "disconnect"] {
            if mainRun.step(step) == nil {
                issues.append("Playwright step '\(step)' failed after internal CDP: \(mainRun.why(step))")
            }
        }

        // Confirm our own Swift CDPClient still works on main after Playwright disconnects.
        if let ws = waitForPageWebSocket(port: app.cdpPort, timeout: 5.0, matching: { $0 == mainURL }) {
            let postClient = CDPClient(wsURL: ws)
            defer { postClient.close() }
            let title = postClient.string("document.title")
            if title != "Autoweb Selftest" {
                issues.append("Swift CDPClient post-disconnect document.title was '\(title)'")
            }
        } else {
            issues.append("no main page WebSocket after Playwright disconnect")
        }
        return issues.isEmpty ? nil : issues.joined(separator: "; ")
    }()
    check("pw-internal-cdp-coexist", coexistFailure)
    ctx.sample("after-swift-cdp-post")

    // 5. pw-bring-to-front (measured in isolation around page.bringToFront())
    let btfSampler = FrontmostSampler()
    btfSampler.record(frontmostASN())
    btfSampler.start()
    let violationsBeforeBTF = ctx.tracker.violations.count

    let btfRun = runPlaywright(
        node: nodePath,
        script: scriptPath,
        config: [
            "endpoint": endpoint,
            "pageUrl": mainURL,
            "steps": ["connect", "find-page", "bring-to-front", "disconnect"],
        ]
    )
    btfRun.logStderr("bring-to-front")
    ctx.sample("after-bring-to-front")
    // A negative check: a window that bringToFront wrongly raised needs a moment to reorder.
    usleep(150_000)
    ctx.sample("after-bring-to-front-settle")
    let btfASNs = btfSampler.stop()

    let btfFailure: String? = {
        var issues: [String] = []
        if btfRun.step("bring-to-front") == nil {
            issues.append("bring-to-front threw: \(btfRun.why("bring-to-front"))")
        }
        if let appASN = app.asn {
            let becameFront = btfASNs.contains { normalizedASN($0) == appASN }
            if becameFront {
                issues.append("page.bringToFront() activated \(args.appID) as the frontmost app")
            }
        } else {
            issues.append("could not learn app ASN")
        }
        let newViolations = Array(ctx.tracker.violations.dropFirst(violationsBeforeBTF))
        if !newViolations.isEmpty {
            issues.append("window raised/changed during bringToFront: \(newViolations.joined(separator: "; "))")
        }
        return issues.isEmpty ? nil : issues.joined(separator: "; ")
    }()
    check("pw-bring-to-front", btfFailure)

    // 6. pw-disconnect-keeps-pages
    let disconnectKeepsFailure: String? = {
        var issues: [String] = []
        for (label, run) in [("main", mainRun), ("alpha", alphaRun), ("bring-to-front", btfRun)] {
            if run.step("disconnect") == nil {
                issues.append("\(label) disconnect failed: \(run.why("disconnect"))")
            }
        }
        if app.pids().isEmpty {
            issues.append("app is no longer running after Playwright disconnect")
        }
        let targetURLs = Set(pageTargets(port: app.cdpPort).compactMap { $0["url"] as? String })
        let missing = [mainURL, alphaURL, betaURL].filter { !targetURLs.contains($0) }
        if !missing.isEmpty {
            issues.append("pages disappeared from /json/list after disconnect: \(missing); remaining: \(targetURLs.sorted())")
        }
        return issues.isEmpty ? nil : issues.joined(separator: "; ")
    }()
    check("pw-disconnect-keeps-pages", disconnectKeepsFailure)

    // 7. Standard suite checks
    check("graceful-quit", app.quit())
    ctx.finish()
}
