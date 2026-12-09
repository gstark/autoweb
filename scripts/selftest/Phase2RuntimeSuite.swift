import CoreGraphics
import Darwin
import Foundation

// Settings, the workspace clipboard and workspace persistence, through the real CLI only:
// - config: workspace > profile > global > default, with get, set, unset and list.
// - clipboard: agent copies and pastes stay in the workspace; a page of another origin cannot read them; the Mac's
//   clipboard (pbpaste) never changes.
// - persistence: a quit saves workspaces.json (0600); the relaunch brings the tabs back unloaded, with no renderer
//   until one is used, and a used tab gets its sessionStorage back.
// - a corrupt workspaces.json is kept aside as workspaces.json.bad-<time>, logged 0600, and never overwritten.
// Another app keeps focus throughout: Autoweb must never come to the front or raise its window, and must quit cleanly.
func runPhase2RuntimeSuite(_ args: SuiteArgs) {
    let ctx = SelftestContext(name: "phase2-runtime", appPath: args.appPath, appID: args.appID)
    defer { ctx.cleanup() }
    let root = ctx.root
    let badRoot = "\(ctx.tempBase)/bad-root"
    // pgrep reads a pattern as a regular expression: the dots stand for the parentheses around Renderer.
    let rendererPattern = "\(args.appPath)/Contents/Frameworks/Autoweb Helper .Renderer."
    ctx.registerRoot(badRoot)

    let pageA: TestHTTPServer
    let pageB: TestHTTPServer
    do {
        pageA = try TestHTTPServer(name: "p2rt-a") { requestLine in
            let id = requestTarget(requestLine).query["b"] ?? ""
            return ("200 OK", """
                <!doctype html><title>p2rt \(id)</title>
                <input id="src" value="select-me-456"> <input id="dst">
                <button id="copy" onclick="navigator.clipboard.writeText('button-copy-789')">Copy</button>
                """, htmlType)
        }
        pageB = try TestHTTPServer(name: "p2rt-b") { _ in
            ("200 OK", """
                <!doctype html><title>p2rt other</title><div id="out">none</div>
                <button id="read" onclick="navigator.clipboard.readText().then(
                  (t) => { document.getElementById('out').textContent = 'read:' + t; },
                  (e) => { document.getElementById('out').textContent = 'denied:' + e.name; })">Read</button>
                """, htmlType)
        }
        try pageA.start()
        try pageB.start()
    } catch {
        fail("test-servers", "\(error)")
        return
    }
    defer {
        _ = pageA.stop()
        _ = pageB.stop()
    }
    func atA(_ id: String) -> String { "http://127.0.0.1:\(pageA.port)/?b=\(id)" }
    let atB = "http://127.0.0.1:\(pageB.port)/"

    let main = ctx.cli()
    let bad = ctx.cli(root: badRoot)
    func cli(_ args: [String]) -> ProcessResult { main.run(args) }

    // The Mac's clipboard, compared and never printed: it may hold the person's own secrets.
    let pasteboardBefore = runProcess("/usr/bin/pbpaste", []).stdout

    guard ctx.launchProductApp(logPath: "\(ctx.tempBase)/first.log", checkName: "p2rt-launch") != nil else {
        ctx.finish()
        return
    }
    ctx.sample("after-launch")

    // MARK: config

    check("p2rt-config-precedence", {
        for args in [["config", "set", "--global", "images", "off"], ["-p", "p2work", "config", "set", "images", "on"],
                     ["-w", "ws1", "config", "set", "images", "off"]] {
            let res = cli(args)
            if res.status != 0 { return "\(args.joined(separator: " ")): \(res.stdout) \(res.stderr)" }
        }
        func get() -> (value: String, all: String) {
            let raw = cli(["-w", "ws1", "-p", "p2work", "config", "get", "images", "--raw"]).stdout
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (raw, cli(["-w", "ws1", "-p", "p2work", "config", "get", "images"]).stdout)
        }
        var now = get()
        guard now.value == "off", now.all.contains("workspace:ws1") else { return "workspace level: \(now.all)" }
        let list = cli(["-w", "ws1", "-p", "p2work", "config", "list"]).stdout
        guard list.contains("images"), list.contains("workspace:ws1"), list.contains("unload-minutes"), list.contains("default") else {
            return "config list: \(list)"
        }
        _ = cli(["-w", "ws1", "config", "unset", "images"])
        now = get()
        guard now.value == "on", now.all.contains("profile:p2work") else { return "profile level: \(now.all)" }
        _ = cli(["-p", "p2work", "config", "unset", "images"])
        now = get()
        guard now.value == "off", now.all.contains("global") else { return "global level: \(now.all)" }
        _ = cli(["config", "unset", "--global", "images"])
        now = get()
        guard now.value == "on", now.all.contains("default") else { return "default level: \(now.all)" }
        let bad = cli(["config", "set", "unload-minutes", "0"])
        guard bad.status != 0, bad.stderr.contains("between 1 and 1440") else { return "unload-minutes 0: \(bad.stdout) \(bad.stderr)" }
        return fileMode("\(root)/config.json") == 0o600 ? nil : "config.json mode is \(octal(fileMode("\(root)/config.json")))"
    }())
    ctx.sample("after-config")

    // MARK: clipboard

    check("p2rt-clipboard-isolated", {
        func ok(_ args: [String]) -> String? { main.ok(["-w", "clip"] + args) }
        func raw(_ args: [String]) -> String { main.raw(["-w", "clip"] + args) }
        if let problem = ok(["open", atA("clip")]) { return problem }
        // The CLI's text pastes into a field of the page.
        if let problem = ok(["clipboard", "set", "agent-clip-123"]) { return problem }
        guard raw(["clipboard", "get"]) == "agent-clip-123" else { return "clipboard get after set: \(raw(["clipboard", "get"]))" }
        if let problem = ok(["click", "#dst"]) ?? ok(["press", "Meta+v"]) { return problem }
        let pasted = raw(["eval", "document.getElementById('dst').value"])
        guard pasted == "agent-clip-123" else { return "Meta+v pasted '\(pasted)'" }
        // A page's Copy button.
        let click = cli(["-w", "clip", "click", "#copy"])
        guard click.status == 0 else { return "click #copy: \(click.stdout) \(click.stderr)" }
        guard raw(["clipboard", "get"]) == "button-copy-789" else { return "after Copy button: \(raw(["clipboard", "get"]))" }
        guard cli(["-w", "clip", "clipboard", "get"]).stdout.contains("127.0.0.1:\(pageA.port)") else { return "no origin note" }
        // Meta+c on a selection.
        if let problem = ok(["eval", "(() => { const e = document.getElementById('src'); e.focus(); e.select(); return 1; })()"])
            ?? ok(["press", "Meta+c"]) { return problem }
        guard raw(["clipboard", "get"]) == "select-me-456" else { return "after Meta+c: \(raw(["clipboard", "get"]))" }
        // A page of another origin may not read what this one copied.
        if let problem = ok(["goto", atB]) ?? ok(["click", "#read"]) { return problem }
        var read = ""
        waitUntil(timeout: 3) {
            read = raw(["eval", "document.getElementById('out').textContent"])
            return read != "none"
        }
        guard read.hasPrefix("denied:") else { return "cross-origin read gave '\(read)'" }
        return nil
    }())
    check("p2rt-host-pasteboard-unchanged",
          runProcess("/usr/bin/pbpaste", []).stdout == pasteboardBefore ? nil : "the Mac's clipboard changed during the agent's copies")
    ctx.sample("after-clipboard")

    // MARK: persistence

    var restoredTabID = ""
    check("p2rt-persist-save", {
        let steps: [[String]] = [
            ["-w", "keep", "-p", "p2keep", "open", atA("one")],
            ["-w", "keep", "eval", "(() => { sessionStorage.setItem('k', 'v'); return 1; })()"],
            ["-w", "keep", "tab", "new", atA("two")],
        ]
        for args in steps {
            let res = cli(args)
            if res.status != 0 { return "\(args.joined(separator: " ")): \(res.stdout) \(res.stderr)" }
        }
        let tabs = cli(["-w", "keep", "tab", "list"]).stdout
        guard let line = tabs.split(whereSeparator: \.isNewline).first(where: { $0.contains("?b=one") }),
              let id = line.split(separator: ":").first?.trimmingCharacters(in: CharacterSet(charactersIn: "* ")) else {
            return "tab list: \(tabs)"
        }
        restoredTabID = id
        return nil
    }())
    check("p2rt-quit-clean", ctx.quitAndWait(cli: main))
    check("p2rt-workspaces-file", {
        let path = "\(root)/workspaces.json"
        guard fileMode(path) == 0o600 else { return "workspaces.json mode is \(octal(fileMode(path)))" }
        let text = readFileText(path)
        return text.contains("\"keep\"") && text.contains("p2keep") && text.contains("?b=two") ? nil : "workspaces.json: \(text)"
    }())

    if ctx.launchProductApp(logPath: "\(ctx.tempBase)/second.log", checkName: "p2rt-relaunch") != nil {
        ctx.sample("after-relaunch")
        check("p2rt-lazy-restore", {
            let list = cli(["ws", "list"]).stdout
            guard list.contains("- keep: profile p2keep, 2 tab(s)"), list.contains("(unloaded)") else { return "ws list: \(list)" }
            let tabs = cli(["-w", "keep", "tab", "list"]).stdout
            let unloaded = tabs.split(whereSeparator: \.isNewline).filter { $0.contains("(unloaded)") }.count
            guard unloaded == 2 else { return "expected 2 unloaded tabs: \(tabs)" }
            let renderers = matchingPIDs(pattern: rendererPattern)
            return renderers.isEmpty ? nil : "renderer processes before any tab was used: \(renderers)"
        }())
        check("p2rt-session-storage-restored", {
            let select = cli(["-w", "keep", "tab", "select", restoredTabID])
            guard select.status == 0 else { return "tab select \(restoredTabID): \(select.stdout) \(select.stderr)" }
            let value = cli(["-w", "keep", "eval", "sessionStorage.getItem('k')", "--raw"]).stdout
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard value == "v" else { return "sessionStorage.getItem('k') is '\(value)'" }
            let tabs = cli(["-w", "keep", "tab", "list"]).stdout
            let unloaded = tabs.split(whereSeparator: \.isNewline).filter { $0.contains("(unloaded)") }
            guard unloaded.count == 1, unloaded[0].contains("?b=two") else { return "only the used tab should load: \(tabs)" }
            return matchingPIDs(pattern: rendererPattern).isEmpty ? "no renderer after the tab was used" : nil
        }())
        ctx.sample("after-restore")
        check("p2rt-requit-clean", ctx.quitAndWait(cli: main))
    }

    // MARK: corrupt workspaces.json

    FileManager.default.createFile(atPath: "\(badRoot)/.autoweb-root", contents: Data("autoweb\n".utf8))
    FileManager.default.createFile(atPath: "\(badRoot)/workspaces.json", contents: Data("{corrupt".utf8))
    if ctx.launchProductApp(root: badRoot, logPath: "\(ctx.tempBase)/bad.log", checkName: "p2rt-corrupt-launch") != nil {
        ctx.sample("after-corrupt-launch")
        check("p2rt-corrupt-quarantined", {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: badRoot)) ?? []
            guard let backup = names.first(where: { $0.hasPrefix("workspaces.json.bad-") }) else { return "no backup in \(names)" }
            guard readFileText("\(badRoot)/\(backup)") == "{corrupt" else { return "the backup does not hold the original" }
            let log = "\(badRoot)/logs/workspaces.log"
            guard fileMode(log) == 0o600, readFileText(log).contains("corrupt") else {
                return "workspaces.log mode \(octal(fileMode(log))): \(readFileText(log))"
            }
            // Saving stays paused: a new workspace never writes over the person's file.
            let opened = bad.run("-w", "after", "open")
            guard opened.status == 0 else { return "open: \(opened.stdout) \(opened.stderr)" }
            // A negative check: the app saves workspaces.json shortly after a change, so give a wrong save its chance.
            usleep(1_500_000)
            return FileManager.default.fileExists(atPath: "\(badRoot)/workspaces.json") ? "workspaces.json was written again" : nil
        }())
        check("p2rt-corrupt-quit-clean", ctx.quitAndWait(cli: bad))
    }

    check("p2rt-no-lingering-processes", ctx.lingeringProblem())
    ctx.finish()
}
