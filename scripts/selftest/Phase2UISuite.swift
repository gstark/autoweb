import CoreGraphics
import Darwin
import Foundation

// The Dashboard under agent load, through the CLI only: two workspaces work in parallel, then `dashboard -o` draws the
// grid offscreen into a PNG (no Screen Recording permission), and `dashboard` and `dashboard --hide` open and close it.
// Another app keeps focus throughout: Autoweb must never come to the front or raise its window, and must quit cleanly.
func runPhase2UISuite(appPath: String, appID: String) {
    print("== phase2-ui")
    let tempBase = "/tmp/aw-selftest-p2ui-\(getpid())"
    let root = "\(tempBase)/root"
    let stderrLog = "\(tempBase)/stderr.log"
    let gridPath = "\(tempBase)/out/grid.png"
    let exePattern = "\(appPath)/Contents/MacOS/Autoweb"
    try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(atPath: "\(tempBase)/out", withIntermediateDirectories: true)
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
        origin = try TestHTTPServer(name: "p2ui-origin") { requestLine in
            let parts = requestLine.split(separator: " ")
            let target = parts.count == 3 ? URLComponents(string: String(parts[1])) : nil
            let id = target?.queryItems?.first(where: { $0.name == "b" })?.value ?? ""
            return ("200 OK", "<!doctype html><title>p2 \(id)</title><h1>page \(id)</h1>", htmlType)
        }
        try origin.start()
    } catch {
        fail("test-servers", "\(error)")
        return
    }
    defer { _ = origin.stop() }
    func at(_ id: String) -> String { "http://127.0.0.1:\(origin.port)/?b=\(id)" }

    let sampler = FrontmostSampler()
    sampler.record(frontmostASN())
    let tracker = WindowTracker()
    sampler.start()
    var asns: [String?] = []
    func sample(_ stage: String) { tracker.sample(stage: stage, appPIDs: Set(matchingPIDs(pattern: appPath))) }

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
        fail("p2ui-launch", "open exited \(opened.status), socket ready \(socketReady): \(opened.stderr) \(readFileText(stderrLog))")
        reportWindowNeverRaised(tracker)
        reportNeverFrontmost(sampler: sampler, appID: appID, asns: asns)
        return
    }
    pass("p2ui-launch")
    sample("after-launch")

    var env = ProcessInfo.processInfo.environment
    env["AUTOWEB_WORKSPACE"] = nil
    env["AUTOWEB_APP"] = nil
    env["AUTOWEB_ROOT"] = root
    let cliPath = "\(appPath)/Contents/Helpers/autoweb"
    let cliEnv = env
    @Sendable func cli(_ args: [String]) -> ProcessResult { runProcess(cliPath, args, env: cliEnv) }

    // Two agents at once, each in its own workspace, each with two tabs and a command after the loads.
    check("p2ui-parallel-workspaces", {
        let scripts: [[[String]]] = [
            [["-w", "p2-a", "open", at("a1")], ["-w", "p2-a", "tab", "new", at("a2")], ["-w", "p2-a", "find", "page"]],
            [["-w", "p2-b", "open", at("b1")], ["-w", "p2-b", "tab", "new", at("b2")], ["-w", "p2-b", "find", "page"]],
        ]
        let failures = ResultBox()
        DispatchQueue.concurrentPerform(iterations: scripts.count) { index in
            for args in scripts[index] {
                let res = cli(args)
                if res.status != 0 { failures.append("\(args.joined(separator: " ")): \(res.stdout) \(res.stderr)") }
            }
        }
        if let first = failures.values.first { return first }
        let list = cli(["ws", "list"]).stdout
        return list.contains("- p2-a: profile ephemeral, 2 tab(s)") && list.contains("- p2-b: profile ephemeral, 2 tab(s)")
            ? nil : "ws list: \(list)"
    }())
    sample("after-workspaces")

    check("p2ui-dashboard-png", {
        let res = cli(["dashboard", "-o", gridPath])
        guard res.status == 0, res.stdout.contains(gridPath), res.stdout.contains("- Tiles: 4") else {
            return "dashboard -o: \(res.status) \(res.stdout) \(res.stderr)"
        }
        guard let data = FileManager.default.contents(atPath: gridPath), data.count > 1000 else {
            return "no PNG at \(gridPath), or under 1000 bytes"
        }
        guard data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) else { return "\(gridPath) is not a PNG" }
        let mode = ((try? FileManager.default.attributesOfItem(atPath: gridPath))?[.posixPermissions] as? Int) ?? -1
        return mode == 0o600 ? nil : "grid.png mode is \(String(mode, radix: 8)), expected 600"
    }())
    sample("after-export")

    check("p2ui-dashboard-open", {
        let res = cli(["dashboard"])
        guard res.status == 0, res.stdout.contains("the Dashboard is open with 4 tile(s)"),
              res.stdout.contains("p2 a1"), res.stdout.contains("p2 b2") else {
            return "dashboard: \(res.status) \(res.stdout) \(res.stderr)"
        }
        return nil
    }())
    usleep(500_000)
    sample("after-dashboard-open")

    check("p2ui-dashboard-hide", {
        let res = cli(["dashboard", "--hide"])
        guard res.status == 0, res.stdout.contains("closed the Dashboard") else {
            return "dashboard --hide: \(res.status) \(res.stdout) \(res.stderr)"
        }
        let again = cli(["dashboard", "--hide"])
        return again.status == 0 && again.stdout.contains("the Dashboard was not open")
            ? nil : "second dashboard --hide: \(again.stdout) \(again.stderr)"
    }())
    sample("after-dashboard-hide")

    // The Dashboard, Settings and find bar hosts sit in the content area; none of them may size the window.
    check("p2ui-main-window-size", {
        let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        let windows = list.filter { pid_t(($0[kCGWindowOwnerPID as String] as? Int) ?? -1) == pid }
        guard windows.count == 1, let bounds = windows[0][kCGWindowBounds as String] as? [String: Any] else {
            return "expected one on-screen window, found \(windows.count)"
        }
        let width = (bounds["Width"] as? Double) ?? 0, height = (bounds["Height"] as? Double) ?? 0
        return width == 1280 && height == 820 ? nil : "window is \(width)×\(height), expected 1280×820"
    }())

    check("p2ui-dashboard-hide-and-out", {
        let res = cli(["dashboard", "--hide", "-o", gridPath])
        return res.status != 0 && res.stderr.contains("not both") ? nil : "dashboard --hide -o: \(res.status) \(res.stdout) \(res.stderr)"
    }())

    let quit = cli(["quit"])
    let left: [pid_t] = {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if matchingPIDs(pattern: appPath).isEmpty { return [] }
            usleep(100_000)
        }
        return matchingPIDs(pattern: appPath)
    }()
    check("p2ui-quit-clean", {
        guard quit.status == 0, quit.stdout.contains("Autoweb is quitting") else { return "quit: \(quit.status) \(quit.stdout) \(quit.stderr)" }
        if !left.isEmpty { return "Autoweb processes still running after quit: \(left)" }
        let last = readFileText(stderrLog).split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        return last == "autoweb: shutdown" ? nil : "stderr did not end with 'autoweb: shutdown' (last line: '\(last)')"
    }())
    check("p2ui-no-lingering-processes", matchingPIDs(pattern: appPath).isEmpty ? nil : "still running: \(matchingPIDs(pattern: appPath))")

    reportWindowNeverRaised(tracker)
    reportNeverFrontmost(sampler: sampler, appID: appID, asns: asns)
}

/// Failure messages from concurrent workers.
private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    var values: [String] { lock.withLock { items } }
    func append(_ value: String) { lock.withLock { items.append(value) } }
}
