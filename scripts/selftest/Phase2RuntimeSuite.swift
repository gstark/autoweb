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
// - runtime config: images=off fails image requests, autoplay=off holds media until a click, back-forward-cache=off
//   gives Back a fresh page, and a global proxy routes ephemeral and named workspaces that set none of their own.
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
    let pageC: TestHTTPServer
    let proxy: TestHTTPServer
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
        weak var weakC: TestHTTPServer?
        let silence = silentWAVDataURL()
        pageC = try TestHTTPServer(name: "p2rt-c") { requestLine in
            let (path, query) = requestTarget(requestLine)
            switch path {
            case "/img":
                return ("200 OK", #"<!doctype html><title>img</title><img id="pic" src="/pic.svg">"#, htmlType)
            case "/pic.svg":
                weakC?.record("pic \(query["b"] ?? "")")
                return ("200 OK", #"<svg xmlns="http://www.w3.org/2000/svg" width="8" height="8"><rect width="8" height="8"/></svg>"#,
                        "image/svg+xml")
            case "/media":
                return ("200 OK", """
                    <!doctype html><title>media</title>
                    <audio id="auto" autoplay loop src="\(silence)"></audio>
                    <audio id="manual" loop src="\(silence)"></audio>
                    <div id="out">none</div>
                    <button id="play" onclick="document.getElementById('manual').play().then(
                      () => { document.getElementById('out').textContent = 'played'; },
                      (e) => { document.getElementById('out').textContent = e.name; })">Play</button>
                    """, htmlType)
            default:
                return ("200 OK", "<!doctype html><title>bf \(query["n"] ?? "")</title><p>bf</p>", htmlType)
            }
        }
        weakC = pageC
        // A page Chrome may keep in its back-forward cache.
        pageC.cacheControl = nil
        proxy = try makeProxyServer()
        try pageA.start()
        try pageB.start()
        try pageC.start()
    } catch {
        fail("test-servers", "\(error)")
        return
    }
    defer {
        _ = pageA.stop()
        _ = pageB.stop()
        _ = pageC.stop()
        _ = proxy.stop()
    }
    func atC(_ path: String) -> String { "http://127.0.0.1:\(pageC.port)\(path)" }
    // Chrome sends loopback requests direct even with a proxy set, so a proxied page needs a name; the resolver rule
    // sends that name to pageC when a load goes direct.
    func proxied(_ id: String) -> String { "http://proxy-target.test:\(pageC.port)/?n=\(id)" }
    func atA(_ id: String) -> String { "http://127.0.0.1:\(pageA.port)/?b=\(id)" }
    let atB = "http://127.0.0.1:\(pageB.port)/"

    let main = ctx.cli()
    let bad = ctx.cli(root: badRoot)
    func cli(_ args: [String]) -> ProcessResult { main.run(args) }

    // The Mac's clipboard, compared and never printed: it may hold the person's own secrets.
    let pasteboardBefore = runProcess("/usr/bin/pbpaste", []).stdout

    guard ctx.launchProductApp(logPath: "\(ctx.tempBase)/first.log", extraArgs: ["--host-resolver-rules=MAP proxy-target.test 127.0.0.1"],
                               checkName: "p2rt-launch") != nil else {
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

    // MARK: runtime config

    func ok(_ args: [String]) -> String? { main.ok(args) }
    func raw(_ args: [String]) -> String { main.raw(args) }

    check("p2rt-images", {
        // Set before the workspace opens: the tab's first page already loads without images.
        if let problem = ok(["-w", "img", "config", "set", "images", "off"]) ?? ok(["-w", "img", "open", atC("/img?b=1")]) {
            return problem
        }
        let width = raw(["-w", "img", "eval", "document.getElementById('pic').naturalWidth"])
        guard width == "0", !pageC.requests.contains(where: { $0.hasPrefix("pic") }) else { return "images=off: width \(width), requests \(pageC.requests)" }
        // A live change applies before config set returns.
        if let problem = ok(["-w", "img", "config", "set", "images", "on"]) ?? ok(["-w", "img", "reload"]) { return problem }
        var loaded = ""
        waitUntil(timeout: 3) {
            loaded = raw(["-w", "img", "eval", "document.getElementById('pic').naturalWidth"])
            return loaded == "8"
        }
        return loaded == "8" ? nil : "images=on: width \(loaded), requests \(pageC.requests)"
    }())

    check("p2rt-autoplay", {
        func media() -> (paused: String, play: String) {
            (raw(["-w", "media", "eval", "document.getElementById('auto').paused"]),
             raw(["-w", "media", "eval", "document.getElementById('manual').play().then(() => 'played', (e) => e.name)"]))
        }
        if let problem = ok(["-w", "media", "open", atC("/media")]) { return problem }
        usleep(500_000)
        let off = media()
        guard off.paused == "true", off.play == "NotAllowedError" else { return "autoplay=off: \(off)" }
        // A click is a user gesture, so the page may play after it.
        if let problem = ok(["-w", "media", "click", "#play"]) { return problem }
        var out = ""
        waitUntil(timeout: 3) {
            out = raw(["-w", "media", "eval", "document.getElementById('out').textContent"])
            return out != "none"
        }
        guard out == "played" else { return "play after a click: \(out)" }
        if let problem = ok(["-w", "media", "config", "set", "autoplay", "on"]) ?? ok(["-w", "media", "reload"]) { return problem }
        var on = media()
        waitUntil(timeout: 3) {
            on = media()
            return on.paused == "false"
        }
        return on.paused == "false" && on.play == "played" ? nil : "autoplay=on: \(on)"
    }())

    check("p2rt-back-forward-cache", {
        // A value set on the first page survives Back only when Chrome restored that page from its back-forward cache.
        func roundTrip(_ ws: String) -> (String, String?) {
            if let problem = ok(["-w", ws, "open", atC("/bf?n=1")])
                ?? ok(["-w", ws, "eval", "(() => { window.kept = 'yes'; return 1; })()"])
                ?? ok(["-w", ws, "goto", atC("/bf?n=2")])
                ?? ok(["-w", ws, "back"]) {
                return ("", problem)
            }
            return (raw(["-w", ws, "eval", "String(window.kept)"]), nil)
        }
        let (on, onProblem) = roundTrip("bfon")
        if let onProblem { return onProblem }
        guard on == "yes" else { return "back-forward-cache=on lost the page's state: \(on)" }
        if let problem = ok(["-w", "bfoff", "config", "set", "back-forward-cache", "off"]) { return problem }
        let (off, offProblem) = roundTrip("bfoff")
        if let offProblem { return offProblem }
        let title = raw(["-w", "bfoff", "eval", "document.title"])
        return off == "undefined" && title == "bf 1" ? nil : "back-forward-cache=off kept '\(off)' on '\(title)'"
    }())

    check("p2rt-global-proxy", {
        func title(_ args: [String]) -> String {
            main.run(args).stdout.split(whereSeparator: \.isNewline).first { $0.contains("- Title:") }.map(String.init) ?? ""
        }
        // An ephemeral workspace open before the change, and a named profile, both pick the global proxy up live.
        if let problem = ok(["-w", "gpe", "open", proxied("before")]) { return problem }
        guard title(["-w", "gpe", "goto", proxied("before2")]).contains("bf before2") else { return "direct before the global proxy" }
        if let problem = ok(["config", "set", "proxy", "http://127.0.0.1:\(proxy.port)", "--global"]) { return problem }
        guard title(["-w", "gpe", "goto", proxied("eph")]).contains("via-proxy") else { return "ephemeral workspace went around the global proxy" }
        guard title(["-w", "gpn", "-p", "p2proxy", "open", proxied("named")]).contains("via-proxy") else {
            return "named profile went around the global proxy"
        }
        let list = main.run("profile", "list").stdout
        guard list.contains("- p2proxy: open in gpn, proxy http://127.0.0.1:\(proxy.port) (global)") else { return "profile list: \(list)" }
        // `direct` on the profile wins over the global proxy.
        if let problem = ok(["-p", "p2proxy", "config", "set", "proxy", "direct"]) { return problem }
        guard title(["-w", "gpn", "goto", proxied("direct")]).contains("bf direct") else { return "profile direct did not override the global proxy" }
        if let problem = ok(["-p", "p2proxy", "config", "unset", "proxy"]) ?? ok(["config", "unset", "proxy", "--global"]) {
            return problem
        }
        guard title(["-w", "gpe", "goto", proxied("after")]).contains("bf after") else { return "the global proxy stayed after unset" }
        let seen = proxy.requests
        guard seen.contains(where: { $0.contains("?n=eph") }), seen.contains(where: { $0.contains("?n=named") }),
              !seen.contains(where: { $0.contains("?n=before") || $0.contains("?n=direct") || $0.contains("?n=after") }) else {
            return "proxy saw \(seen)"
        }
        for ws in ["img", "media", "bfon", "bfoff", "gpe", "gpn"] { _ = main.run("ws", "close", ws) }
        return nil
    }())
    ctx.sample("after-runtime-config")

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

/// One second of 8 kHz 8-bit mono silence as a data: URL, so a media check needs no file and makes no sound.
private func silentWAVDataURL() -> String {
    let samples = 8000
    var data = Data("RIFF".utf8)
    func le32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { data.append(contentsOf: $0) } }
    func le16(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { data.append(contentsOf: $0) } }
    le32(36 + samples)
    data.append(contentsOf: Data("WAVEfmt ".utf8))
    le32(16); le16(1); le16(1); le32(8000); le32(8000); le16(1); le16(8)
    data.append(contentsOf: Data("data".utf8))
    le32(samples)
    data.append(Data(repeating: 0x80, count: samples))
    return "data:audio/wav;base64," + data.base64EncodedString()
}
