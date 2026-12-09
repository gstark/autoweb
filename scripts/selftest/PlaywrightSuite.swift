import Darwin
import Foundation

// Runs cdp-check.mjs with a JSON config. When onPause is provided, the config includes pauseAfter so the script
// signals "PAUSED" on stderr and waits for stdin to close; onPause runs while Playwright is still connected.
private struct PlaywrightRun {
    let status: Int32
    let json: [String: Any]?
    let stdout: String
    let stderr: String
}

private func runPlaywright(
    nodePath: String,
    scriptPath: String,
    config: [String: Any],
    onPause: (() -> Void)? = nil
) -> PlaywrightRun {
    let data: Data
    do {
        data = try JSONSerialization.data(withJSONObject: config)
    } catch {
        return PlaywrightRun(status: -1, json: nil, stdout: "", stderr: "encode config: \(error)")
    }
    let arg = String(decoding: data, as: UTF8.self)

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: nodePath)
    proc.arguments = [scriptPath, arg]

    let inPipe = Pipe()
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardInput = inPipe
    proc.standardOutput = outPipe
    proc.standardError = errPipe

    do {
        try proc.run()
    } catch {
        return PlaywrightRun(status: -1, json: nil, stdout: "", stderr: "failed to run \(nodePath): \(error)")
    }

    if onPause == nil {
        try? inPipe.fileHandleForWriting.close()
    }

    let errLock = NSLock()
    var errText = ""
    let pausedSem = DispatchSemaphore(value: 0)
    var signaledPause = false
    let errGroup = DispatchGroup()
    errGroup.enter()
    DispatchQueue.global().async {
        let fh = errPipe.fileHandleForReading
        while true {
            let chunk = fh.availableData
            if chunk.isEmpty { break }
            let str = String(decoding: chunk, as: UTF8.self)
            errLock.lock()
            errText += str
            let shouldSignal = onPause != nil && !signaledPause && errText.contains("PAUSED\n")
            if shouldSignal {
                signaledPause = true
            }
            errLock.unlock()
            if shouldSignal {
                pausedSem.signal()
            }
        }
        errLock.lock()
        let needFallbackSignal = onPause != nil && !signaledPause
        if needFallbackSignal {
            signaledPause = true
        }
        errLock.unlock()
        if needFallbackSignal {
            pausedSem.signal()
        }
        errGroup.leave()
    }

    if let onPause {
        _ = pausedSem.wait(timeout: .now() + 15.0)
        onPause()
        try? inPipe.fileHandleForWriting.close()
    }

    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    errGroup.wait()
    proc.waitUntilExit()

    errLock.lock()
    let finalErr = errText
    errLock.unlock()

    let stdout = String(decoding: outData, as: UTF8.self)
    let json = (try? JSONSerialization.jsonObject(with: outData)) as? [String: Any]
    return PlaywrightRun(status: proc.terminationStatus, json: json, stdout: stdout, stderr: finalErr)
}

private func logPlaywrightStderr(_ label: String, _ stderr: String) {
    let lines = stderr
        .split(whereSeparator: \.isNewline)
        .map { String($0).trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty && $0 != "PAUSED" }
    for line in lines {
        print("NOTE playwright(\(label)) stderr: \(line)")
    }
}

private func stepDict(_ run: PlaywrightRun, _ name: String) -> [String: Any]? {
    (run.json?["steps"] as? [String: Any])?[name] as? [String: Any]
}

private func stepOK(_ run: PlaywrightRun, _ name: String) -> Bool {
    (stepDict(run, name)?["ok"] as? Bool) == true
}

private func stepError(_ run: PlaywrightRun, _ name: String) -> String {
    if let err = stepDict(run, name)?["error"] as? String {
        return err
    }
    if let top = run.json?["error"] as? String {
        return top
    }
    return "missing result (exit=\(run.status), stdout=\(run.stdout.prefix(200)), stderr=\(run.stderr.prefix(200)))"
}

func runPlaywrightSuite(appPath: String, appID: String, testPagePath: String) {
    print("== playwright")
    guard let nodePath = ProcessInfo.processInfo.environment["AUTOWEB_SELFTEST_NODE"], !nodePath.isEmpty,
          let scriptPath = ProcessInfo.processInfo.environment["AUTOWEB_SELFTEST_PW_SCRIPT"], !scriptPath.isEmpty else {
        fail("playwright-env", "AUTOWEB_SELFTEST_NODE and AUTOWEB_SELFTEST_PW_SCRIPT must be set")
        return
    }

    let tempBase = "/tmp/aw-selftest-pw-\(getpid())"
    let app = AppInstance(appPath: appPath, bundleID: appID, root: "\(tempBase)/root")
    defer {
        app.forceKill()
        removeTempDir(tempBase)
    }

    let origin: TestHTTPServer
    do {
        try FileManager.default.createDirectory(atPath: tempBase, withIntermediateDirectories: true)
        origin = try makeOriginServer(testPagePath: testPagePath)
    } catch {
        fail("test-servers", "\(error)")
        return
    }
    defer { _ = origin.stop() }
    func pageURL(_ id: String) -> String { "http://127.0.0.1:\(origin.port)/testpage?b=\(id)" }

    let sampler = FrontmostSampler()
    sampler.record(frontmostASN())
    let tracker = WindowTracker()
    sampler.start()
    func sample(_ stage: String) {
        tracker.sample(stage: stage, appPIDs: app.pids())
    }

    if let error = app.launch() {
        _ = sampler.stop()
        fail("launch", error)
        return
    }
    guard let mainWS = waitForPageWebSocket(port: app.cdpPort, timeout: 15.0, matching: { $0.hasPrefix("https://example.com") }) else {
        _ = sampler.stop()
        fail("launch", "no https://example.com page target within 15 s")
        return
    }
    sample("after-launch")

    // Navigate main to /testpage?b=main via our Swift CDP client, then close it before Playwright attaches.
    let mainURL = pageURL("main")
    let alphaURL = pageURL("alpha")
    let betaURL = pageURL("beta")

    do {
        let mainSetup = CDPClient(wsURL: mainWS)
        defer { mainSetup.close() }
        let res = try mainSetup.call("Page.navigate", params: ["url": mainURL], timeout: 15.0)
        if let errText = res["errorText"] as? String {
            _ = sampler.stop()
            fail("setup-pages", "Page.navigate main failed: \(errText)")
            return
        }
        guard mainSetup.waitFor("document.readyState === 'complete' && document.title === 'Autoweb Selftest'", timeout: 15.0) else {
            _ = sampler.stop()
            fail("setup-pages", "main did not load \(mainURL)")
            return
        }
    } catch {
        _ = sampler.stop()
        fail("setup-pages", "main setup failed: \(error)")
        return
    }

    for (id, spec, url) in [("alpha", "persistent:alpha", alphaURL), ("beta", "ephemeral:beta", betaURL)] {
        let reply = app.control("open \(id) \(spec) \(url)")
        if reply != "ok" {
            _ = sampler.stop()
            fail("setup-pages", "open \(id) failed: \(reply)")
            return
        }
        guard let ws = waitForPageWebSocket(port: app.cdpPort, timeout: 15.0, matching: { $0 == url }) else {
            _ = sampler.stop()
            fail("setup-pages", "no CDP page target for \(url) within 15 s")
            return
        }
        let setupClient = CDPClient(wsURL: ws)
        let loaded = setupClient.waitFor("document.readyState === 'complete' && document.title === 'Autoweb Selftest'", timeout: 15.0)
        setupClient.close()
        if !loaded {
            _ = sampler.stop()
            fail("setup-pages", "\(id) did not finish loading \(url)")
            return
        }
    }
    sample("after-setup-pages")

    let endpoint = "http://127.0.0.1:\(app.cdpPort)"

    // Run 1: connect, find main, pause while connected to exercise internal ExecuteDevToolsMethod, then read/drive/disconnect.
    var internalControlReply = ""
    var internalCDPResultLine: String?
    let mainRun = runPlaywright(
        nodePath: nodePath,
        scriptPath: scriptPath,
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
    logPlaywrightStderr("main", mainRun.stderr)
    sample("after-pw-main")

    // 1. pw-connect
    let connectFailure: String? = {
        guard stepOK(mainRun, "connect"), let info = stepDict(mainRun, "connect") else {
            return stepError(mainRun, "connect")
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
        if stepOK(mainRun, "title"), let title = stepDict(mainRun, "title")?["title"] as? String {
            if title != "Autoweb Selftest" {
                issues.append("title was '\(title)', expected 'Autoweb Selftest'")
            }
        } else {
            issues.append("title: \(stepError(mainRun, "title"))")
        }
        if stepOK(mainRun, "evaluate"), let href = stepDict(mainRun, "evaluate")?["href"] as? String {
            if href != mainURL {
                issues.append("location.href was '\(href)', expected '\(mainURL)'")
            }
        } else {
            issues.append("evaluate: \(stepError(mainRun, "evaluate"))")
        }
        return issues.isEmpty ? nil : issues.joined(separator: "; ")
    }()
    check("pw-read", readFailure)

    // 3. pw-drive (main and alpha)
    let alphaRun = runPlaywright(
        nodePath: nodePath,
        scriptPath: scriptPath,
        config: [
            "endpoint": endpoint,
            "pageUrl": alphaURL,
            "steps": ["connect", "find-page", "click", "fill", "disconnect"],
        ]
    )
    logPlaywrightStderr("alpha", alphaRun.stderr)
    sample("after-pw-alpha")

    func checkDrive(_ label: String, _ run: PlaywrightRun) -> [String] {
        var issues: [String] = []
        if !stepOK(run, "find-page") {
            issues.append("\(label) find-page: \(stepError(run, "find-page"))")
            return issues
        }
        if stepOK(run, "click"), let click = stepDict(run, "click") {
            let text = click["text"] as? String ?? "<nil>"
            let trusted = (click["isTrusted"] as? Bool) == true
            if text != "clicked" || !trusted {
                issues.append("\(label) click: text='\(text)' isTrusted=\(trusted)")
            }
        } else {
            issues.append("\(label) click: \(stepError(run, "click"))")
        }
        if stepOK(run, "fill"), let fill = stepDict(run, "fill") {
            let val = fill["value"] as? String ?? "<nil>"
            if val != "from playwright" {
                issues.append("\(label) fill: value='\(val)', expected 'from playwright'")
            }
        } else {
            issues.append("\(label) fill: \(stepError(run, "fill"))")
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
            if !stepOK(mainRun, step) {
                issues.append("Playwright step '\(step)' failed after internal CDP: \(stepError(mainRun, step))")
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
    sample("after-swift-cdp-post")

    // 5. pw-bring-to-front (measured in isolation around page.bringToFront())
    let btfSampler = FrontmostSampler()
    btfSampler.record(frontmostASN())
    btfSampler.start()
    let violationsBeforeBTF = tracker.violations.count

    let btfRun = runPlaywright(
        nodePath: nodePath,
        scriptPath: scriptPath,
        config: [
            "endpoint": endpoint,
            "pageUrl": mainURL,
            "steps": ["connect", "find-page", "bring-to-front", "disconnect"],
        ]
    )
    logPlaywrightStderr("bring-to-front", btfRun.stderr)
    sample("after-bring-to-front")
    usleep(150_000)
    sample("after-bring-to-front-settle")
    let btfASNs = btfSampler.stop()

    let btfFailure: String? = {
        var issues: [String] = []
        if !stepOK(btfRun, "bring-to-front") {
            issues.append("bring-to-front threw: \(stepError(btfRun, "bring-to-front"))")
        }
        if let appASN = app.asn {
            let becameFront = btfASNs.contains { normalizedASN($0) == appASN }
            if becameFront {
                issues.append("page.bringToFront() activated \(appID) as the frontmost app")
            }
        } else {
            issues.append("could not learn app ASN")
        }
        let newViolations = Array(tracker.violations.dropFirst(violationsBeforeBTF))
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
            if !stepOK(run, "disconnect") {
                issues.append("\(label) disconnect failed: \(stepError(run, "disconnect"))")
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
    reportWindowNeverRaised(tracker)
    check("graceful-quit", app.quit())
    reportNeverFrontmost(sampler: sampler, appID: appID, asns: [app.asn])
}
