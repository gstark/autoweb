import CoreGraphics
import Darwin
import Foundation

// The full window (sidebar, tab container, menus) under agent load. Everything goes through the CLI: workspaces and
// tabs open, switch, show and close while another app keeps focus, and Autoweb must never come to the front, never
// raise its window, never hold Secure Event Input, and quit cleanly.
func runUISuite(_ args: SuiteArgs) {
    let ctx = SelftestContext(name: "ui", appPath: args.appPath, appID: args.appID)
    defer { ctx.cleanup() }

    let origin: TestHTTPServer
    do {
        origin = try makeUIOrigin()
    } catch {
        fail("test-servers", "\(error)")
        return
    }
    defer { _ = origin.stop() }
    func at(_ path: String) -> String { "http://127.0.0.1:\(origin.port)\(path)" }

    guard let pid = ctx.launchProductApp(checkName: "ui-launch") else {
        ctx.finish(secureInputCheck: "ui-no-secure-input")
        return
    }
    ctx.sample("after-launch")
    let shell = ctx.cli()
    func cli(_ args: String...) -> ProcessResult { shell.run(args) }

    // The full window opens at a size that depends on the screen it lands on; it only has to be a sane main window
    // rather than the plain 1280×800 spike window or a collapsed one.
    check("ui-main-window", {
        guard let (width, height) = windowSize(pid: pid) else { return "expected one on-screen window" }
        return (800...1600).contains(width) && (600...1200).contains(height)
            ? nil : "window is \(width)×\(height), outside 800-1600 × 600-1200"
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
    ctx.sample("after-open")

    // A focused password field in a background window must never turn on Secure Event Input.
    check("ui-password-page", {
        let res = cli("-w", "ui-b", "tab", "new", at("/password"))
        return res.status == 0 && res.stdout.contains("- Title: ui password") ? nil : "password page: \(res.stdout) \(res.stderr)"
    }())
    // The page focuses its password field from a script after the load; the sample must come after that focus.
    waitUntil(timeout: 2.0) { shell.raw(["-w", "ui-b", "eval", "document.activeElement?.type === 'password'"]) == "true" }
    ctx.sample("after-password")

    check("ui-tab-select", {
        let tabs = cli("-w", "ui-a", "tab", "list").stdout
        guard let line = tabs.split(separator: "\n").first(where: { $0.contains("ui a1") }),
              let id = line.dropFirst(2).split(separator: ":").first.map(String.init) else { return "tab list: \(tabs)" }
        let selected = cli("-w", "ui-a", "tab", "select", id)
        return selected.status == 0 && selected.stdout.contains("* \(id): ui a1") ? nil : "tab select: \(selected.stdout) \(selected.stderr)"
    }())
    ctx.sample("after-select")

    check("ui-show", {
        let shown = cli("-w", "ui-b", "show")
        guard shown.status == 0, shown.stdout.contains("showing workspace ui-b") else { return "show: \(shown.stdout) \(shown.stderr)" }
        let back = cli("-w", "ui-a", "show")
        return back.status == 0 && back.stdout.contains("showing workspace ui-a") ? nil : "show ui-a: \(back.stdout) \(back.stderr)"
    }())
    ctx.sample("after-show")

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
    ctx.sample("after-close")

    // An agent's show with every workspace closed still only puts the window behind the others.
    check("ui-show-empty", {
        let shown = cli("-w", "gone", "show")
        return shown.status == 0 && shown.stdout.contains("workspace gone is not open") ? nil : "show: \(shown.stdout) \(shown.stderr)"
    }())
    ctx.sample("after-show-empty")

    ctx.quitClean(cli: shell, prefix: "ui-")
    ctx.finish(secureInputCheck: "ui-no-secure-input")
}

/// The width and height of the one on-screen window of `pid`, or nil when it has none or several.
func windowSize(pid: pid_t) -> (width: Double, height: Double)? {
    let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
    let windows = list.filter { pid_t(($0[kCGWindowOwnerPID as String] as? Int) ?? -1) == pid }
    guard windows.count == 1, let bounds = windows[0][kCGWindowBounds as String] as? [String: Any] else { return nil }
    return ((bounds["Width"] as? Double) ?? 0, (bounds["Height"] as? Double) ?? 0)
}

// /?b=<id> is titled "ui <id>"; /password has a focused password field.
private func makeUIOrigin() throws -> TestHTTPServer {
    let server = try TestHTTPServer(name: "ui-origin") { requestLine in
        let (path, query) = requestTarget(requestLine)
        if path == "/password" {
            return ("200 OK", """
                <!doctype html><title>ui password</title>
                <input type=password autofocus><script>document.querySelector('input').focus()</script>
                """, htmlType)
        }
        let id = query["b"] ?? ""
        return ("200 OK", "<!doctype html><title>ui \(id)</title><p>ui \(id)</p>", htmlType)
    }
    try server.start()
    return server
}
