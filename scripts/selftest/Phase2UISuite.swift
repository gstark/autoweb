import CoreGraphics
import Darwin
import Foundation

// The Dashboard under agent load, through the CLI only: two workspaces work in parallel, then `dashboard -o` draws the
// grid offscreen into a PNG (no Screen Recording permission), and `dashboard` and `dashboard --hide` open and close it.
// Another app keeps focus throughout: Autoweb must never come to the front or raise its window, and must quit cleanly.
func runPhase2UISuite(_ args: SuiteArgs) {
    let ctx = SelftestContext(name: "phase2-ui", appPath: args.appPath, appID: args.appID)
    defer { ctx.cleanup() }
    let gridPath = "\(ctx.tempBase)/out/grid.png"
    try? FileManager.default.createDirectory(atPath: "\(ctx.tempBase)/out", withIntermediateDirectories: true)

    let origin: TestHTTPServer
    do {
        origin = try TestHTTPServer(name: "p2ui-origin") { requestLine in
            let id = requestTarget(requestLine).query["b"] ?? ""
            return ("200 OK", "<!doctype html><title>p2 \(id)</title><h1>page \(id)</h1>", htmlType)
        }
        try origin.start()
    } catch {
        fail("test-servers", "\(error)")
        return
    }
    defer { _ = origin.stop() }
    func at(_ id: String) -> String { "http://127.0.0.1:\(origin.port)/?b=\(id)" }

    guard let pid = ctx.launchProductApp(checkName: "p2ui-launch") else {
        ctx.finish()
        return
    }
    ctx.sample("after-launch")
    let shell = ctx.cli()
    @Sendable func cli(_ args: [String]) -> ProcessResult { shell.run(args) }

    // The size the window opened at, whatever the screen; the overlays below must leave it as it is.
    let initialSize = windowSize(pid: pid)
    check("p2ui-main-window", {
        guard let (width, height) = initialSize else { return "expected one on-screen window" }
        return (800...1600).contains(width) && (600...1200).contains(height)
            ? nil : "window is \(width)×\(height), outside 800-1600 × 600-1200"
    }())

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
    ctx.sample("after-workspaces")

    check("p2ui-dashboard-png", {
        let res = cli(["dashboard", "-o", gridPath])
        guard res.status == 0, res.stdout.contains(gridPath), res.stdout.contains("- Tiles: 4") else {
            return "dashboard -o: \(res.status) \(res.stdout) \(res.stderr)"
        }
        guard let data = FileManager.default.contents(atPath: gridPath), data.count > 1000 else {
            return "no PNG at \(gridPath), or under 1000 bytes"
        }
        guard data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) else { return "\(gridPath) is not a PNG" }
        return fileMode(gridPath) == 0o600 ? nil : "grid.png mode is \(octal(fileMode(gridPath))), expected 600"
    }())
    ctx.sample("after-export")

    check("p2ui-dashboard-open", {
        let res = cli(["dashboard"])
        guard res.status == 0, res.stdout.contains("the Dashboard is open with 4 tile(s)"),
              res.stdout.contains("p2 a1"), res.stdout.contains("p2 b2") else {
            return "dashboard: \(res.status) \(res.stdout) \(res.stderr)"
        }
        return nil
    }())
    // A negative check: a window the Dashboard wrongly raised or resized needs a moment to reach the window list.
    usleep(500_000)
    ctx.sample("after-dashboard-open")

    check("p2ui-dashboard-hide", {
        let res = cli(["dashboard", "--hide"])
        guard res.status == 0, res.stdout.contains("closed the Dashboard") else {
            return "dashboard --hide: \(res.status) \(res.stdout) \(res.stderr)"
        }
        let again = cli(["dashboard", "--hide"])
        return again.status == 0 && again.stdout.contains("the Dashboard was not open")
            ? nil : "second dashboard --hide: \(again.stdout) \(again.stderr)"
    }())
    ctx.sample("after-dashboard-hide")

    // The Dashboard, Settings and find bar hosts sit in the content area; none of them may size the window.
    check("p2ui-main-window-size", {
        guard let (initialWidth, initialHeight) = initialSize else { return "no window size after launch" }
        guard let (width, height) = windowSize(pid: pid) else { return "expected one on-screen window" }
        return abs(width - initialWidth) < 1 && abs(height - initialHeight) < 1
            ? nil : "window is \(width)×\(height), was \(initialWidth)×\(initialHeight) before the Dashboard"
    }())

    check("p2ui-dashboard-hide-and-out", {
        let res = cli(["dashboard", "--hide", "-o", gridPath])
        return res.status != 0 && res.stderr.contains("not both") ? nil : "dashboard --hide -o: \(res.status) \(res.stdout) \(res.stderr)"
    }())

    ctx.quitClean(cli: shell, prefix: "p2ui-")
    ctx.finish()
}

/// Failure messages from concurrent workers.
private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    var values: [String] { lock.withLock { items } }
    func append(_ value: String) { lock.withLock { items.append(value) } }
}
