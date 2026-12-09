import CoreGraphics
import Darwin
import Foundation

// The full window (sidebar, tab container, menus) under agent load. Everything goes through the CLI: workspaces and
// tabs open, switch, show and close while another app keeps focus, and Autoweb must never come to the front, never
// raise its window, never hold Secure Event Input, and quit cleanly.
func runUISuite(appPath: String, appID: String) {
    print("== ui")
    let tempBase = "/tmp/aw-selftest-ui-\(getpid())"
    let root = "\(tempBase)/root"
    let stderrLog = "\(tempBase)/stderr.log"
    let exePattern = "\(appPath)/Contents/MacOS/Autoweb"
    try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    // The app keeps its window frame in its defaults under a key named after the resolved root.
    let resolvedRoot = realpath(root, nil).map { pointer in
        defer { free(pointer) }
        return String(cString: pointer)
    } ?? root
    let frameKey = "autoweb.root.\(String(resolvedRoot.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "_" })).windowFrame"
    defer {
        for pid in matchingPIDs(pattern: appPath) { kill(pid, SIGKILL) }
        _ = runProcess("/usr/bin/defaults", ["delete", appID, frameKey])
        removeTempDir(tempBase)
    }

    let origin: TestHTTPServer
    do {
        origin = try makeUIOrigin()
    } catch {
        fail("test-servers", "\(error)")
        return
    }
    defer { _ = origin.stop() }
    func at(_ path: String) -> String { "http://127.0.0.1:\(origin.port)\(path)" }

    let sampler = FrontmostSampler()
    sampler.record(frontmostASN())
    let tracker = WindowTracker()
    sampler.start()
    var asns: [String?] = []
    var secureInputLeaks: [String] = []
    func sample(_ stage: String) {
        let pids = Set(matchingPIDs(pattern: appPath))
        tracker.sample(stage: stage, appPIDs: pids)
        let holders = secureInputPIDs().intersection(pids)
        if !holders.isEmpty { secureInputLeaks.append("\(stage): \(holders.sorted())") }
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
    guard opened.status == 0, socketReady, let pid else {
        fail("ui-launch", "open exited \(opened.status), socket ready \(socketReady): \(opened.stderr) \(readFileText(stderrLog))")
        reportWindowNeverRaised(tracker)
        reportNeverFrontmost(sampler: sampler, appID: appID, asns: asns)
        return
    }
    pass("ui-launch")
    sample("after-launch")

    var env = ProcessInfo.processInfo.environment
    env["AUTOWEB_WORKSPACE"] = nil
    env["AUTOWEB_APP"] = nil
    env["AUTOWEB_ROOT"] = root
    let cliPath = "\(appPath)/Contents/Helpers/autoweb"
    func cli(_ args: String...) -> ProcessResult { runProcess(cliPath, args, env: env) }

    // The plain test window is 1280×800 inside a title bar; the full window is 1280×820 with the title bar over it.
    check("ui-main-window", {
        let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        let windows = list.filter { pid_t(($0[kCGWindowOwnerPID as String] as? Int) ?? -1) == pid }
        guard windows.count == 1, let bounds = windows[0][kCGWindowBounds as String] as? [String: Any] else {
            return "expected one on-screen window, found \(windows.count)"
        }
        let width = (bounds["Width"] as? Double) ?? 0, height = (bounds["Height"] as? Double) ?? 0
        return width == 1280 && height == 820 ? nil : "window is \(width)×\(height), expected the 1280×820 main window"
    }())

    check("ui-workspaces-and-tabs", {
        let a1 = cli("-w", "ui-a", "open", at("/?b=a1"))
        guard a1.status == 0, a1.stdout.contains("- Title: ui a1") else { return "ui-a open: \(a1.stdout) \(a1.stderr)" }
        let a2 = cli("-w", "ui-a", "tab", "new", at("/?b=a2"))
        guard a2.status == 0, a2.stdout.contains("- Title: ui a2") else { return "ui-a tab new: \(a2.stdout) \(a2.stderr)" }
        let b1 = cli("-w", "ui-b", "-p", "uiprofile", "open", at("/?b=b1"))
        guard b1.status == 0, b1.stdout.contains("- Title: ui b1") else { return "ui-b open: \(b1.stdout) \(b1.stderr)" }
        let list = cli("ws", "list").stdout
        guard list.contains("- ui-a: profile ephemeral, 2 tab(s)"), list.contains("- ui-b: profile uiprofile, 1 tab(s)") else {
            return "ws list: \(list)"
        }
        return nil
    }())
    sample("after-open")

    // A focused password field in a background window must never turn on Secure Event Input.
    check("ui-password-page", {
        let res = cli("-w", "ui-b", "tab", "new", at("/password"))
        return res.status == 0 && res.stdout.contains("- Title: ui password") ? nil : "password page: \(res.stdout) \(res.stderr)"
    }())
    usleep(500_000)
    sample("after-password")

    check("ui-tab-select", {
        let tabs = cli("-w", "ui-a", "tab", "list").stdout
        guard let line = tabs.split(separator: "\n").first(where: { $0.contains("ui a1") }),
              let id = line.dropFirst(2).split(separator: ":").first.map(String.init) else { return "tab list: \(tabs)" }
        let selected = cli("-w", "ui-a", "tab", "select", id)
        return selected.status == 0 && selected.stdout.contains("* \(id): ui a1") ? nil : "tab select: \(selected.stdout) \(selected.stderr)"
    }())
    sample("after-select")

    check("ui-show", {
        let shown = cli("-w", "ui-b", "show")
        guard shown.status == 0, shown.stdout.contains("showing workspace ui-b") else { return "show: \(shown.stdout) \(shown.stderr)" }
        let back = cli("-w", "ui-a", "show")
        return back.status == 0 && back.stdout.contains("showing workspace ui-a") ? nil : "show ui-a: \(back.stdout) \(back.stderr)"
    }())
    sample("after-show")

    check("ui-close", {
        let tab = cli("-w", "ui-a", "tab", "close")
        guard tab.status == 0, tab.stdout.contains("closed tab") else { return "tab close: \(tab.stdout) \(tab.stderr)" }
        let ws = cli("ws", "close", "ui-b")
        guard ws.status == 0, ws.stdout.contains("closed workspace ui-b") else { return "ws close: \(ws.stdout) \(ws.stderr)" }
        let all = cli("ws", "close-all")
        guard all.status == 0 else { return "ws close-all: \(all.stderr)" }
        let list = cli("ws", "list").stdout
        return list.contains("no workspaces are open") ? nil : "ws list after closing: \(list)"
    }())
    sample("after-close")

    // An agent's show with every workspace closed still only puts the window behind the others.
    check("ui-show-empty", {
        let shown = cli("-w", "gone", "show")
        return shown.status == 0 && shown.stdout.contains("workspace gone is not open") ? nil : "show: \(shown.stdout) \(shown.stderr)"
    }())
    sample("after-show-empty")

    check("ui-no-secure-input", secureInputLeaks.isEmpty ? nil : "Autoweb held Secure Event Input: \(secureInputLeaks.joined(separator: "; "))")

    let quit = cli("quit")
    let left: [pid_t] = {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if matchingPIDs(pattern: appPath).isEmpty { return [] }
            usleep(100_000)
        }
        return matchingPIDs(pattern: appPath)
    }()
    check("ui-quit-clean", {
        guard quit.status == 0, quit.stdout.contains("Autoweb is quitting") else { return "quit: \(quit.status) \(quit.stdout) \(quit.stderr)" }
        if !left.isEmpty { return "Autoweb processes still running after quit: \(left)" }
        let last = readFileText(stderrLog).split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        return last == "autoweb: shutdown" ? nil : "stderr did not end with 'autoweb: shutdown' (last line: '\(last)')"
    }())
    check("ui-no-lingering-processes", matchingPIDs(pattern: appPath).isEmpty ? nil : "still running: \(matchingPIDs(pattern: appPath))")

    reportWindowNeverRaised(tracker)
    reportNeverFrontmost(sampler: sampler, appID: appID, asns: asns)
}

// /?b=<id> is titled "ui <id>"; /password has a focused password field.
private func makeUIOrigin() throws -> TestHTTPServer {
    let server = try TestHTTPServer(name: "ui-origin") { requestLine in
        let parts = requestLine.split(separator: " ")
        let target = parts.count == 3 ? URLComponents(string: String(parts[1])) : nil
        if target?.path == "/password" {
            return ("200 OK", """
                <!doctype html><title>ui password</title>
                <input type=password autofocus><script>document.querySelector('input').focus()</script>
                """, htmlType)
        }
        let id = target?.queryItems?.first(where: { $0.name == "b" })?.value ?? ""
        return ("200 OK", "<!doctype html><title>ui \(id)</title><p>ui \(id)</p>", htmlType)
    }
    try server.start()
    return server
}
