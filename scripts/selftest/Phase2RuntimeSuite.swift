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
func runPhase2RuntimeSuite(appPath: String, appID: String) {
    print("== phase2-runtime")
    let tempBase = "/tmp/aw-selftest-p2rt-\(getpid())"
    let root = "\(tempBase)/root"
    let badRoot = "\(tempBase)/bad-root"
    let exePattern = "\(appPath)/Contents/MacOS/Autoweb"
    // pgrep reads a pattern as a regular expression: the dots stand for the parentheses around Renderer.
    let rendererPattern = "\(appPath)/Contents/Frameworks/Autoweb Helper .Renderer."
    try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(atPath: badRoot, withIntermediateDirectories: true)
    let frameKeys = [root, badRoot].map { path -> String in
        let resolved = realpath(path, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        } ?? path
        return "autoweb.root.\(String(resolved.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "_" })).windowFrame"
    }
    defer {
        for pid in matchingPIDs(pattern: appPath) { kill(pid, SIGKILL) }
        for key in frameKeys { _ = runProcess("/usr/bin/defaults", ["delete", appID, key]) }
        removeTempDir(tempBase)
    }

    let pageA: TestHTTPServer
    let pageB: TestHTTPServer
    do {
        pageA = try TestHTTPServer(name: "p2rt-a") { requestLine in
            let parts = requestLine.split(separator: " ")
            let target = parts.count == 3 ? URLComponents(string: String(parts[1])) : nil
            let id = target?.queryItems?.first(where: { $0.name == "b" })?.value ?? ""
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

    let sampler = FrontmostSampler()
    sampler.record(frontmostASN())
    let tracker = WindowTracker()
    sampler.start()
    var asns: [String?] = []
    func sample(_ stage: String) { tracker.sample(stage: stage, appPIDs: Set(matchingPIDs(pattern: appPath))) }

    func cliEnv(_ root: String) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["AUTOWEB_WORKSPACE"] = nil
        env["AUTOWEB_APP"] = nil
        env["AUTOWEB_ROOT"] = root
        return env
    }
    let cliPath = "\(appPath)/Contents/Helpers/autoweb"
    func cli(_ args: [String], root: String = root) -> ProcessResult { runProcess(cliPath, args, env: cliEnv(root)) }

    /// Opens the app on `root` in the background and waits for its socket. nil on success.
    func launch(_ root: String, log: String) -> String? {
        let opened = runProcess("/usr/bin/open", ["-g", "-n", "--env", "AUTOWEB_ROOT=\(root)", "--stderr", log, appPath])
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline, !FileManager.default.fileExists(atPath: "\(root)/autoweb.sock") { usleep(100_000) }
        var pid: pid_t?
        let pidDeadline = Date().addingTimeInterval(5)
        while Date() < pidDeadline {
            if let found = matchingPIDs(pattern: exePattern).first, let asn = runningASN(pid: found) {
                asns.append(asn)
                pid = found
                break
            }
            usleep(50_000)
        }
        if pid == nil { asns.append(nil) }
        guard opened.status == 0, FileManager.default.fileExists(atPath: "\(root)/autoweb.sock"), pid != nil else {
            return "open exited \(opened.status): \(opened.stderr) \(readFileText(log))"
        }
        return nil
    }

    /// `quit` through the CLI; nil once every process is gone and the log ends with the shutdown line.
    func quit(_ root: String, log: String) -> String? {
        let res = cli(["quit"], root: root)
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline, !matchingPIDs(pattern: appPath).isEmpty { usleep(100_000) }
        guard res.status == 0, res.stdout.contains("Autoweb is quitting") else { return "quit: \(res.status) \(res.stdout) \(res.stderr)" }
        let left = matchingPIDs(pattern: appPath)
        if !left.isEmpty { return "Autoweb processes still running after quit: \(left)" }
        let last = readFileText(log).split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        return last == "autoweb: shutdown" ? nil : "stderr did not end with 'autoweb: shutdown' (last line: '\(last)')"
    }

    func mode(_ path: String) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: path))?[.posixPermissions] as? Int) ?? -1
    }

    // The Mac's clipboard, compared and never printed: it may hold the person's own secrets.
    let pasteboardBefore = runProcess("/usr/bin/pbpaste", []).stdout

    let firstLog = "\(tempBase)/first.log"
    if let problem = launch(root, log: firstLog) {
        fail("p2rt-launch", problem)
        reportWindowNeverRaised(tracker)
        reportNeverFrontmost(sampler: sampler, appID: appID, asns: asns)
        return
    }
    pass("p2rt-launch")
    sample("after-launch")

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
        return mode("\(root)/config.json") == 0o600 ? nil : "config.json mode is \(String(mode("\(root)/config.json"), radix: 8))"
    }())
    sample("after-config")

    // MARK: clipboard

    check("p2rt-clipboard-isolated", {
        func ok(_ args: [String]) -> String? {
            let res = cli(["-w", "clip"] + args)
            return res.status == 0 ? nil : "\(args.joined(separator: " ")): \(res.stdout) \(res.stderr)"
        }
        func raw(_ args: [String]) -> String {
            cli(["-w", "clip"] + args + ["--raw"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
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
        usleep(300_000)
        let read = raw(["eval", "document.getElementById('out').textContent"])
        guard read.hasPrefix("denied:") else { return "cross-origin read gave '\(read)'" }
        return nil
    }())
    check("p2rt-host-pasteboard-unchanged",
          runProcess("/usr/bin/pbpaste", []).stdout == pasteboardBefore ? nil : "the Mac's clipboard changed during the agent's copies")
    sample("after-clipboard")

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
    check("p2rt-quit-clean", quit(root, log: firstLog))
    check("p2rt-workspaces-file", {
        let path = "\(root)/workspaces.json"
        guard mode(path) == 0o600 else { return "workspaces.json mode is \(String(mode(path), radix: 8))" }
        let text = readFileText(path)
        return text.contains("\"keep\"") && text.contains("p2keep") && text.contains("?b=two") ? nil : "workspaces.json: \(text)"
    }())

    let secondLog = "\(tempBase)/second.log"
    if let problem = launch(root, log: secondLog) {
        fail("p2rt-relaunch", problem)
    } else {
        pass("p2rt-relaunch")
        sample("after-relaunch")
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
        sample("after-restore")
        check("p2rt-requit-clean", quit(root, log: secondLog))
    }

    // MARK: corrupt workspaces.json

    let badLog = "\(tempBase)/bad.log"
    FileManager.default.createFile(atPath: "\(badRoot)/.autoweb-root", contents: Data("autoweb\n".utf8))
    FileManager.default.createFile(atPath: "\(badRoot)/workspaces.json", contents: Data("{corrupt".utf8))
    if let problem = launch(badRoot, log: badLog) {
        fail("p2rt-corrupt-launch", problem)
    } else {
        pass("p2rt-corrupt-launch")
        sample("after-corrupt-launch")
        check("p2rt-corrupt-quarantined", {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: badRoot)) ?? []
            guard let backup = names.first(where: { $0.hasPrefix("workspaces.json.bad-") }) else { return "no backup in \(names)" }
            guard readFileText("\(badRoot)/\(backup)") == "{corrupt" else { return "the backup does not hold the original" }
            let log = "\(badRoot)/logs/workspaces.log"
            guard mode(log) == 0o600, readFileText(log).contains("corrupt") else {
                return "workspaces.log mode \(String(mode(log), radix: 8)): \(readFileText(log))"
            }
            // Saving stays paused: a new workspace never writes over the person's file.
            let opened = cli(["-w", "after", "open"], root: badRoot)
            guard opened.status == 0 else { return "open: \(opened.stdout) \(opened.stderr)" }
            usleep(1_500_000)
            return FileManager.default.fileExists(atPath: "\(badRoot)/workspaces.json") ? "workspaces.json was written again" : nil
        }())
        check("p2rt-corrupt-quit-clean", quit(badRoot, log: badLog))
    }

    check("p2rt-no-lingering-processes", matchingPIDs(pattern: appPath).isEmpty ? nil : "still running: \(matchingPIDs(pattern: appPath))")
    reportWindowNeverRaised(tracker)
    reportNeverFrontmost(sampler: sampler, appID: appID, asns: asns)
}
