import CoreGraphics
import Darwin
import Foundation

// Our own MV3 test extension (scripts/selftest/extension), loaded through the .test-only AUTOWEB_TEST_LOAD_EXTENSION
// hook: its service worker, its content script in each kind of request context, its declarativeNetRequest rule, and
// no Chrome toolbar or extension UI in the window. It must run in the global context and a persistent profile, and
// never in an ephemeral one.
func runExtensionSuite(_ args: SuiteArgs) {
    let ctx = SelftestContext(name: "extensions", appPath: args.appPath, appID: args.appID)
    var clients: [CDPClient] = []
    defer {
        clients.forEach { $0.close() }
        ctx.cleanup()
    }
    // Chrome writes indexed rulesets (_metadata/) into an unpacked extension's directory, so it loads a copy.
    let extensionCopy = "\(ctx.tempBase)/extension"

    let origin: TestHTTPServer
    do {
        try FileManager.default.copyItem(atPath: args.extensionPath, toPath: extensionCopy)
        origin = try makeOriginServer()
    } catch {
        fail("test-servers", "\(error)")
        return
    }
    defer { _ = origin.stop() }
    func extURL(_ id: String) -> String { "http://127.0.0.1:\(origin.port)/ext?b=\(id)" }
    let startURL = "http://127.0.0.1:\(origin.port)/"

    let app = ctx.launchSpikeApp(startURL: startURL, extraEnv: ["AUTOWEB_TEST_LOAD_EXTENSION": extensionCopy])
    if let error = app.launchError {
        fail("launch", error)
        return
    }
    guard let mainWS = waitForPageWebSocket(port: app.cdpPort, timeout: 15.0, matching: { $0 == startURL }) else {
        fail("launch", "no \(startURL) page target within 15 s")
        return
    }
    let main = CDPClient(wsURL: mainWS)
    clients.append(main)
    ctx.sample("after-launch")

    // 1. The extension's service worker runs: a chrome-extension:// worker target for our script, whose manifest is
    // ours and whose onInstalled handler wrote extension storage.
    let workerFailure: String? = {
        var found: [String: Any]?
        waitUntil(timeout: 15.0, pollInterval: 0.25) {
            found = cdpTargets(port: app.cdpPort).first { target in
                let type = target["type"] as? String ?? ""
                let url = target["url"] as? String ?? ""
                return ["service_worker", "background_page"].contains(type)
                    && url.hasPrefix("chrome-extension://") && url.hasSuffix("/autoweb-selftest-sw.js")
            }
            return found != nil
        }
        guard let found, let url = found["url"] as? String, let id = URL(string: url)?.host else {
            let others = cdpTargets(port: app.cdpPort)
                .filter { ($0["type"] as? String) != "page" }
                .map { "\($0["type"] as? String ?? "?") \($0["url"] as? String ?? "?")" }
            return "no service_worker or background_page target for chrome-extension://*/autoweb-selftest-sw.js "
                + "within 15 s; non-page targets: \(others)"
        }
        print("NOTE extension id \(id) (\(found["type"] as? String ?? "?") \(url))")
        guard let ws = (found["webSocketDebuggerUrl"] as? String).flatMap(URL.init(string:)) else {
            return "the worker target has no webSocketDebuggerUrl"
        }
        let client = CDPClient(wsURL: ws)
        clients.append(client)
        // The worker target is listed before Chrome installs the extension bindings in its scope; an evaluate that
        // early fails with "chrome is not defined". onInstalled may also not have written storage yet.
        let expected = #"{"name":"Autoweb Selftest Extension","installed":true}"#
        var value = ""
        waitUntil(timeout: 5.0, pollInterval: 0.2) {
            do {
                let res = try client.call("Runtime.evaluate", params: [
                    "expression": """
                        typeof chrome === 'object' && chrome.storage
                          ? chrome.storage.local.get('installed').then(r => JSON.stringify(
                              { name: chrome.runtime.getManifest().name, installed: r.installed === true }))
                          : 'typeof chrome: ' + typeof chrome
                        """,
                    "returnByValue": true,
                    "awaitPromise": true,
                ], timeout: 5.0)
                value = (res["result"] as? [String: Any])?["value"] as? String ?? "\(res)"
            } catch {
                value = "evaluate in the worker: \(error)"
            }
            return value == expected
        }
        if value != expected {
            return "the worker reports \(value)"
        }
        return nil
    }()
    check("ext-service-worker", workerFailure)

    // Each context loads /ext?b=<id>: the content script marks the document, and the extension's rule must block
    // /autoweb-blocked.js?b=<id> before it reaches the origin server.
    struct ContextResult {
        let name: String
        var loadError: String?
        var contentScript = false
        var blockedScriptRan = false
        var blockedRequests = 0
    }
    func measure(_ name: String, _ id: String, _ client: CDPClient?, _ loadError: String?) -> ContextResult {
        var result = ContextResult(name: name, loadError: loadError)
        guard let client, loadError == nil else { return result }
        if !client.waitFor("document.readyState === 'complete' && document.title === 'ext'", timeout: 10.0) {
            result.loadError = "\(extURL(id)) did not load (href \(client.string("location.href")))"
            return result
        }
        // A negative check: a script the rule failed to block needs a moment to run after the load event.
        usleep(300_000)
        result.contentScript = client.string("String(document.documentElement.dataset.autowebExtension)") == "content-script"
        result.blockedScriptRan = client.string("String(window.blockedScriptRan)") == "true"
        result.blockedRequests = origin.requests.filter { $0 == "blocked-js \(id)" }.count
        return result
    }

    var results: [ContextResult] = []
    let navError: String? = {
        do {
            let res = try main.call("Page.navigate", params: ["url": extURL("main")], timeout: 15.0)
            return res["errorText"] as? String
        } catch {
            return "\(error)"
        }
    }()
    results.append(measure("global (main)", "main", main, navError.map { "Page.navigate: \($0)" }))
    ctx.sample("after-main")

    for (id, spec) in [("alpha", "persistent:alpha"), ("beta", "ephemeral:beta")] {
        let url = extURL(id)
        let reply = app.control("open \(id) \(spec) \(url)")
        var client: CDPClient?
        var error: String?
        if reply != "ok" {
            error = "open: \(reply)"
        } else if let ws = waitForPageWebSocket(port: app.cdpPort, timeout: 10.0, matching: { $0 == url }) {
            client = CDPClient(wsURL: ws)
            clients.append(client!)
        } else {
            error = "no CDP page target for \(url) within 10 s"
        }
        results.append(measure("\(spec) (\(id))", id, client, error))
        ctx.sample("after-open-\(id)")
    }

    func describe(_ r: ContextResult) -> String {
        if let loadError = r.loadError {
            return "\(r.name): \(loadError)"
        }
        return "\(r.name): content-script=\(r.contentScript ? "ran" : "absent") "
            + "blocked-script=\(r.blockedScriptRan ? "ran" : "blocked") origin-requests=\(r.blockedRequests)"
    }
    for r in results {
        print("NOTE \(describe(r))")
    }

    // 2 and 3. The content script runs in the global context and in a persistent profile.
    let global = results[0]
    check("ext-content-script-global", global.contentScript ? nil : describe(global))
    let persistent = results[1]
    check("ext-content-script-persistent", persistent.contentScript ? nil : describe(persistent))
    // An ephemeral profile is an off-the-record context, and Autoweb keeps it free of extensions by design: the page
    // loads, no content script runs, and no extension rule blocks the page's script.
    let ephemeral = results[2]
    check("ext-ephemeral-no-extension", {
        if let loadError = ephemeral.loadError { return "the ephemeral page did not load: \(loadError)" }
        if ephemeral.contentScript { return "the content script ran: \(describe(ephemeral))" }
        if !ephemeral.blockedScriptRan || ephemeral.blockedRequests == 0 {
            return "an extension rule blocked the page's script: \(describe(ephemeral))"
        }
        return nil
    }())

    // 4. Wherever the extension runs, its rule blocks the script before the request leaves the browser.
    let loaded = results.filter(\.contentScript)
    if loaded.isEmpty {
        fail("ext-dnr-block", "the content script ran in no context, so the rule could not be judged; " +
             results.map(describe).joined(separator: "; "))
    } else {
        let leaks = loaded.filter { $0.blockedScriptRan || $0.blockedRequests > 0 }.map(describe)
        check("ext-dnr-block", leaks.isEmpty ? nil : leaks.joined(separator: "; "))
    }

    // 5. One on-screen window, and the page fills its content area: a Chrome toolbar or extension bar would sit
    // between the title bar and the page.
    let noToolbar: String? = {
        _ = app.control("show main")
        let pids = app.pids()
        let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        let windows = list.filter { pids.contains(pid_t(($0[kCGWindowOwnerPID as String] as? Int) ?? -1)) }
        guard windows.count == 1, let window = windows.first,
              let id = window[kCGWindowNumber as String] as? Int,
              let boundsDict = window[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsDict) else {
            let detail = windows.map { "id=\($0[kCGWindowNumber as String] ?? "?") layer=\($0[kCGWindowLayer as String] ?? "?")" }
            return "expected 1 on-screen window, found \(windows.count) \(detail)"
        }
        let shot = "\(ctx.tempBase)/extensions-window.png"
        let capture = runProcess("/usr/sbin/screencapture", ["-x", "-o", "-l\(id)", shot])
        if capture.status == 0 {
            print("NOTE window screenshot \(shot)")
        } else {
            print("NOTE screencapture failed (\(capture.status)): \(capture.stderr)")
        }
        guard let inner = (try? main.evaluate("window.innerHeight")) as? Int else {
            return "could not read window.innerHeight of the main browser"
        }
        // The title bar alone is under 40 points; Chrome's toolbar adds about 40 more.
        let gap = Int(bounds.height) - inner
        print("NOTE window height \(Int(bounds.height)), page innerHeight \(inner), gap \(gap)")
        return gap < 40 ? nil : "the page is \(gap) points shorter than the window: something sits above it"
    }()
    check("ext-no-toolbar", noToolbar)
    ctx.sample("after-screenshot")

    let cefLog = readFileText("\(ctx.root)/cef/cef.log")
        .split(separator: "\n")
        .filter { $0.localizedCaseInsensitiveContains("extension") || $0.localizedCaseInsensitiveContains("manifest") }
    for line in cefLog.prefix(12) {
        print("NOTE cef.log \(line)")
    }

    clients.forEach { $0.close() }
    clients.removeAll()
    check("graceful-quit", app.quit())

    runExtensionArchiveChecks(ctx: ctx, args: args)

    ctx.finish()
}

/// Packs the selftest extension into a folder-wrapped `.zip` and a synthetic CRX3 `.crx`, then verifies `ext load`,
/// `ext list`, and `ext remove` through the CLI against an isolated Autoweb instance.
private func runExtensionArchiveChecks(ctx: SelftestContext, args: SuiteArgs) {
    let zipPath = "\(ctx.tempBase)/selftest-ext.zip"
    let crxPath = "\(ctx.tempBase)/selftest-ext.crx"

    let pack = runProcess("/usr/bin/ditto", ["-c", "-k", "--norsrc", "--keepParent", args.extensionPath, zipPath])
    guard pack.status == 0 else {
        fail("ext-archive-pack", "ditto exited \(pack.status): \(pack.stderr)")
        return
    }
    do {
        let zipData = try Data(contentsOf: URL(fileURLWithPath: zipPath))
        var crxData = Data("Cr24".utf8)
        var version = UInt32(3).littleEndian
        var headerLen = UInt32(16).littleEndian
        withUnsafeBytes(of: &version) { crxData.append(contentsOf: $0) }
        withUnsafeBytes(of: &headerLen) { crxData.append(contentsOf: $0) }
        crxData.append(Data(repeating: 0xAB, count: 16))
        crxData.append(zipData)
        try crxData.write(to: URL(fileURLWithPath: crxPath))
    } catch {
        fail("ext-archive-pack", "could not create synthetic CRX3: \(error)")
        return
    }

    let cliRoot = "\(ctx.tempBase)/archive-root"
    guard ctx.launchProductApp(root: cliRoot, logPath: "\(ctx.tempBase)/archive-stderr.log", checkName: "ext-archive-launch") != nil else {
        return
    }
    let cli = ctx.cli(root: cliRoot)
    let extensionID = "autoweb-selftest-extension"
    let staged = "\(cliRoot)/extensions/\(extensionID)"

    func verifyArchiveRoundTrip(label: String, archivePath: String, expectedFileName: String) {
        let load = cli.run("-p", "work", "ext", "load", archivePath)
        check("ext-load-\(label)", {
            guard load.status == 0 else { return "ext load exited \(load.status): \(load.stderr)" }
            guard load.stdout.contains(extensionID), load.stdout.contains("restart Autoweb to activate") else {
                return "ext load printed \(load.stdout)"
            }
            guard FileManager.default.fileExists(atPath: "\(staged)/manifest.json"),
                  FileManager.default.fileExists(atPath: "\(staged)/content.js") else {
                return "staged copy missing expected files at \(staged)"
            }
            if fileMode(staged) != 0o700 {
                return "\(staged) has mode \(octal(fileMode(staged))), not 700"
            }
            return nil
        }())

        let list = cli.run("ext", "list")
        check("ext-list-\(label)", list.status == 0
            && list.stdout.contains("- \(extensionID): Autoweb Selftest Extension 1.0")
            && list.stdout.contains(expectedFileName)
            ? nil : "ext list printed \(list.stdout) \(list.stderr)")

        let remove = cli.run("ext", "remove", extensionID)
        check("ext-remove-\(label)", {
            guard remove.status == 0, remove.stdout.contains("removed extension \(extensionID)") else {
                return "ext remove printed \(remove.stdout) \(remove.stderr)"
            }
            guard !FileManager.default.fileExists(atPath: staged) else { return "\(staged) is still there" }
            let afterList = cli.run("ext", "list")
            guard afterList.status == 0, afterList.stdout.contains("no extensions are installed") else {
                return "ext list after remove printed \(afterList.stdout) \(afterList.stderr)"
            }
            return nil
        }())
    }

    verifyArchiveRoundTrip(label: "zip", archivePath: zipPath, expectedFileName: "selftest-ext.zip")
    verifyArchiveRoundTrip(label: "crx", archivePath: crxPath, expectedFileName: "selftest-ext.crx")
    ctx.sample("after-ext-archives")
    check("ext-archive-quit", ctx.quitAndWait(cli: cli))
}
