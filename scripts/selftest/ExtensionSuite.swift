import CoreGraphics
import Darwin
import Foundation

// Our own MV3 test extension (scripts/selftest/extension), loaded through the .test-only AUTOWEB_TEST_LOAD_EXTENSION
// hook: its service worker, its content script in each kind of request context, its declarativeNetRequest rule, and
// no Chrome toolbar or extension UI in the window. It must run in the global context and a persistent profile, and
// never in an ephemeral one.
func runExtensionSuite(appPath: String, appID: String, extensionPath: String) {
    print("== extensions")
    let tempBase = "/tmp/aw-selftest-ext-\(getpid())"
    // Chrome writes indexed rulesets (_metadata/) into an unpacked extension's directory, so it loads a copy.
    let extensionCopy = "\(tempBase)/extension"
    let app = AppInstance(appPath: appPath, bundleID: appID, root: "\(tempBase)/root",
                          extraEnv: ["AUTOWEB_TEST_LOAD_EXTENSION": extensionCopy])
    var clients: [CDPClient] = []
    defer {
        clients.forEach { $0.close() }
        app.forceKill()
        removeTempDir(tempBase)
    }

    let origin: TestHTTPServer
    do {
        try FileManager.default.createDirectory(atPath: tempBase, withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: extensionPath, toPath: extensionCopy)
        origin = try makeOriginServer()
    } catch {
        fail("test-servers", "\(error)")
        return
    }
    defer { _ = origin.stop() }
    func extURL(_ id: String) -> String { "http://127.0.0.1:\(origin.port)/ext?b=\(id)" }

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
    let main = CDPClient(wsURL: mainWS)
    clients.append(main)
    sample("after-launch")

    // 1. The extension's service worker runs: a chrome-extension:// worker target for our script, whose manifest is
    // ours and whose onInstalled handler wrote extension storage.
    let workerFailure: String? = {
        let deadline = Date().addingTimeInterval(15.0)
        var found: [String: Any]?
        while found == nil, Date() < deadline {
            found = cdpTargets(port: app.cdpPort).first { target in
                let type = target["type"] as? String ?? ""
                let url = target["url"] as? String ?? ""
                return ["service_worker", "background_page"].contains(type)
                    && url.hasPrefix("chrome-extension://") && url.hasSuffix("/autoweb-selftest-sw.js")
            }
            if found == nil { usleep(250_000) }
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
        let evalDeadline = Date().addingTimeInterval(5.0)
        repeat {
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
            if value == expected { break }
            usleep(200_000)
        } while Date() < evalDeadline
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
        // A blocked script never runs and a content script runs at document_start, so a short settle is enough.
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
    sample("after-main")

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
        sample("after-open-\(id)")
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
        let shot = "\(tempBase)/extensions-window.png"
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
    sample("after-screenshot")

    let cefLog = readFileText("\(tempBase)/root/cef/cef.log")
        .split(separator: "\n")
        .filter { $0.localizedCaseInsensitiveContains("extension") || $0.localizedCaseInsensitiveContains("manifest") }
    for line in cefLog.prefix(12) {
        print("NOTE cef.log \(line)")
    }

    reportWindowNeverRaised(tracker)
    clients.forEach { $0.close() }
    clients.removeAll()
    check("graceful-quit", app.quit())
    reportNeverFrontmost(sampler: sampler, appID: appID, asns: [app.asn])
}
