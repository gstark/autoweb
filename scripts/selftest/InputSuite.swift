import Darwin
import Foundation

// Agent input through the real autoweb CLI: trusted clicks, keys and wheel at human pace and --instant, actionability
// and occlusion, fill with a secret, wait, JavaScript dialogs, upload and download. None of it may raise the window,
// activate the app, open a native dialog or panel, or hold Secure Event Input.
func runInputSuite(appPath: String, appID: String) {
    print("== input")
    let tempBase = "/tmp/aw-selftest-input-\(getpid())"
    let root = "\(tempBase)/root"
    let stderrLog = "\(tempBase)/stderr.log"
    let exePattern = "\(appPath)/Contents/MacOS/Autoweb"
    defer {
        for pid in matchingPIDs(pattern: appPath) { kill(pid, SIGKILL) }
        removeTempDir(tempBase)
    }
    try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)

    let pages: TestHTTPServer
    do {
        pages = try makeInputServer()
    } catch {
        fail("input-server", "\(error)")
        return
    }
    defer { _ = pages.stop() }
    func at(_ path: String) -> String { "http://127.0.0.1:\(pages.port)\(path)" }

    let sampler = FrontmostSampler()
    sampler.record(frontmostASN())
    let tracker = WindowTracker()
    sampler.start()
    var asns: [String?] = []
    var secureLeaks: [String] = []
    func sample(_ stage: String) {
        let pids = Set(matchingPIDs(pattern: appPath))
        tracker.sample(stage: stage, appPIDs: pids)
        let holders = secureInputPIDs().intersection(pids)
        if !holders.isEmpty { secureLeaks.append("\(stage): \(holders.sorted())") }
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
    guard opened.status == 0, socketReady, pid != nil else {
        fail("input-launch", "open exited \(opened.status), socket ready \(socketReady): \(opened.stderr) \(readFileText(stderrLog))")
        reportWindowNeverRaised(tracker)
        reportNeverFrontmost(sampler: sampler, appID: appID, asns: asns)
        return
    }
    let cli = InputCLI(path: "\(appPath)/Contents/Helpers/autoweb", root: root)
    func js(_ expression: String) -> String { cli.run("--raw", "eval", expression).stdout.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// The page's input log since the last reset, as "type:id:trusted" entries.
    func events(_ types: String) -> [String] {
        let json = js("JSON.stringify(log.filter(e => '\(types)'.split(',').includes(e.t)).map(e => e.t + ':' + e.id + ':' + e.trusted))")
        return (try? JSONDecoder().decode([String].self, from: Data(json.utf8))) ?? []
    }
    func resetLog() { _ = js("(log.length = 0, true)") }
    func timed(_ args: String...) -> (ProcessResult, Double) {
        let start = Date()
        let result = runProcess(cli.path, args, env: cli.env)
        return (result, Date().timeIntervalSince(start))
    }

    check("input-open", {
        let res = cli.run("-w", "default", "open", at("/input"))
        return res.status == 0 && res.stdout.contains("- Title: input") ? nil : "open: \(res.status) \(res.stdout) \(res.stderr)"
    }())
    sample("after-open")

    // MARK: Human motion against --instant. First, so the pointer still comes in from an edge.
    check("input-human-vs-instant-click", {
        resetLog()
        let (human, humanSeconds) = timed("click", "#btn")
        guard human.status == 0 else { return "click: \(human.stderr)" }
        let humanMoves = events("mousemove").count
        resetLog()
        let (instant, instantSeconds) = timed("--instant", "click", "#btn")
        guard instant.status == 0 else { return "click --instant: \(instant.stderr)" }
        let instantMoves = events("mousemove").count
        guard humanMoves >= 5 else { return "a human click made \(humanMoves) mousemove events" }
        guard instantMoves <= 2 else { return "an --instant click made \(instantMoves) mousemove events" }
        return humanSeconds > instantSeconds + 0.2 ? nil : "human \(humanSeconds) s is not slower than --instant \(instantSeconds) s"
    }())
    check("input-human-vs-instant-type", {
        _ = cli.run("--instant", "click", "#name")
        let (human, humanSeconds) = timed("type", "slow and steady")
        _ = cli.run("--instant", "press", "Meta+a")
        let (instant, instantSeconds) = timed("--instant", "type", "slow and steady")
        guard human.status == 0, instant.status == 0 else { return "type: \(human.stderr) \(instant.stderr)" }
        // AUTOWEB_INSTANT=1 does what --instant does.
        _ = cli.run("--instant", "press", "Meta+a")
        let start = Date()
        let env = runProcess(cli.path, ["type", "slow and steady"], env: cli.env.merging(["AUTOWEB_INSTANT": "1"]) { $1 })
        let envSeconds = Date().timeIntervalSince(start)
        guard env.status == 0 else { return "AUTOWEB_INSTANT=1 type: \(env.stderr)" }
        guard humanSeconds > instantSeconds + 1 else { return "human typing \(humanSeconds) s is not slower than --instant \(instantSeconds) s" }
        return envSeconds < humanSeconds - 1 ? nil : "AUTOWEB_INSTANT=1 typing took \(envSeconds) s, human \(humanSeconds) s"
    }())

    // MARK: Click, hover, check, uncheck.
    check("input-click-trusted-changes", {
        resetLog()
        let res = cli.run("--instant", "click", "#btn")
        guard res.status == 0 else { return "click: \(res.stderr)" }
        guard res.stdout.contains("### Changes"), res.stdout.contains("+ - button \"Clicked 3\"") else { return "no change reported: \(res.stdout)" }
        let clicks = events("click")
        return clicks == ["click:btn:true"] ? nil : "click events: \(clicks)"
    }())
    check("input-hover", {
        resetLog()
        let res = cli.run("hover", "#hov")
        guard res.status == 0 else { return "hover: \(res.stderr)" }
        guard js("document.querySelector('#hov').textContent") == "hovered" else { return "no mouseenter: \(res.stdout)" }
        return events("mouseover").contains("mouseover:hov:true") ? nil : "no trusted mouseover: \(events("mouseover"))"
    }())
    check("input-check-uncheck", {
        resetLog()
        let first = cli.run("--raw", "check", "#cb")
        guard first.status == 0, first.stdout.hasPrefix("checked #cb") else { return "check: \(first.stdout) \(first.stderr)" }
        let again = cli.run("--raw", "check", "#cb")
        guard again.stdout.hasPrefix("#cb was already checked") else { return "check again: \(again.stdout) \(again.stderr)" }
        let off = cli.run("--raw", "uncheck", "#cb")
        guard off.status == 0, js("document.querySelector('#cb').checked") == "false" else { return "uncheck: \(off.stdout) \(off.stderr)" }
        let radio = cli.run("--raw", "uncheck", "#r1")
        guard radio.status != 0, radio.stderr.contains("radio button") else { return "uncheck a radio: \(radio.status) \(radio.stderr)" }
        let clicks = events("click").filter { $0.hasPrefix("click:cb") }
        return clicks == ["click:cb:true", "click:cb:true"] ? nil : "checkbox clicks: \(clicks)"
    }())
    check("input-occlusion-and-force", {
        resetLog()
        let blocked = cli.run("--instant", "click", "#covered")
        guard blocked.status != 0, blocked.stderr.contains("#covered is covered by div#overlay"), blocked.stderr.contains("--force") else {
            return "a covered click: \(blocked.status) \(blocked.stderr)"
        }
        guard events("click").isEmpty else { return "the covered click still clicked: \(events("click"))" }
        // --force clicks the spot anyway, so the overlay on top gets it, as Playwright's force does.
        let forced = cli.run("--instant", "click", "#covered", "--force")
        guard forced.status == 0 else { return "click --force: \(forced.stderr)" }
        return events("click") == ["click:overlay:true"] ? nil : "--force clicks: \(events("click"))"
    }())
    check("input-wait-for-enabled-before-click", {
        _ = js("(document.querySelector('#later').disabled = true, setTimeout(() => document.querySelector('#later').disabled = false, 700), true)")
        let res = cli.run("--instant", "--raw", "click", "#later")
        guard res.status == 0, js("document.querySelector('#later').textContent") == "Later done" else { return "click #later: \(res.stdout) \(res.stderr)" }
        _ = js("(document.querySelector('#later').disabled = true, true)")
        let refused = cli.run("--instant", "click", "#later", "--timeout", "2")
        return refused.status != 0 && refused.stderr.contains("#later is disabled") ? nil : "a disabled button: \(refused.status) \(refused.stderr)"
    }())
    sample("after-click")

    // MARK: Drag.
    check("input-drag-html5", {
        resetLog()
        let res = cli.run("--raw", "drag", "#src", "#dst")
        guard res.status == 0, js("document.querySelector('#dst').textContent") == "dropped" else { return "drag: \(res.stdout) \(res.stderr)" }
        return events("drop").first?.hasSuffix(":true") == true ? nil : "drop events: \(events("drop"))"
    }())
    check("input-drag-pointer", {
        let res = cli.run("--instant", "--raw", "drag", "#psrc", "#pdst")
        return res.status == 0 && js("document.querySelector('#pdst').textContent") == "pointer dropped" ? nil : "drag: \(res.stdout) \(res.stderr)"
    }())
    sample("after-drag")

    // MARK: Fill, select, secrets.
    check("input-fill-submit", {
        resetLog()
        let res = cli.run("--raw", "fill", "#name", "Ada Lovelace", "--submit")
        guard res.status == 0 else { return "fill: \(res.stderr)" }
        guard js("document.querySelector('#name').value") == "Ada Lovelace" else { return "value: \(js("document.querySelector('#name').value"))" }
        guard js("document.querySelector('#out').textContent") == "submitted Ada Lovelace" else { return "no submit: \(js("document.querySelector('#out').textContent"))" }
        return events("keydown").allSatisfy { $0.hasSuffix(":true") } ? nil : "untrusted keys: \(events("keydown"))"
    }())
    check("input-fill-select-date", {
        let color = cli.run("--instant", "fill", "#color", "Green")
        let day = cli.run("--instant", "fill", "#day", "2024-02-03")
        guard color.status == 0, day.status == 0 else { return "fill: \(color.stderr) \(day.stderr)" }
        let values = js("JSON.stringify([document.querySelector('#color').value, document.querySelector('#day').value])")
        return values == #"["g","2024-02-03"]"# ? nil : "values: \(values)"
    }())
    check("input-select", {
        resetLog()
        let res = cli.run("--raw", "select", "#color", "Blue")
        guard res.status == 0, js("document.querySelector('#color').value") == "b" else { return "select: \(res.stdout) \(res.stderr)" }
        guard events("change").contains("change:color:false") else { return "no change event: \(events("change"))" }
        let missing = cli.run("select", "#color", "Purple")
        return missing.status != 0 && missing.stderr.contains("no option \"Purple\"") ? nil : "a missing option: \(missing.stderr)"
    }())
    check("input-fill-secret", {
        let secret = "hunter2-Secret-\(getpid())"
        let file = "\(tempBase)/secret.txt"
        try? (secret + "\n").write(toFile: file, atomically: true, encoding: .utf8)
        sample("before-secret")
        let res = cli.run("fill", "#pw", "--secret-file", file)
        sample("after-secret")
        guard res.status == 0, res.stdout.contains("filled #pw with <hidden>") else { return "fill: \(res.stdout) \(res.stderr)" }
        let named = cli.run("--instant", "fill", "#name", "--secret-file", file)
        guard named.status == 0 else { return "fill #name: \(named.stderr)" }
        let snap = cli.run("snapshot").stdout
        guard snap.contains("textbox \"Password\" [value=<hidden>]"), snap.contains("textbox \"Name\" [value=<hidden>]") else { return "snapshot: \(snap)" }
        let value = cli.run("--raw", "eval", "document.querySelector('#name').value")
        guard value.stdout.contains("<hidden>") else { return "eval: \(value.stdout)" }
        let thrown = cli.run("eval", "(() => { throw new Error('echo ' + document.querySelector('#pw').value) })()")
        guard thrown.status != 0, thrown.stderr.contains("echo <hidden>") else { return "error: \(thrown.stderr)" }
        let everything = [res, named, value, thrown].map { $0.stdout + $0.stderr }.joined() + snap
        if everything.contains(secret) { return "the secret shows in a reply" }
        return readFileText("\(root)/logs/commands.log").contains(secret) ? "the secret is in commands.log" : nil
    }())

    // MARK: Type, press, key.
    check("input-type-press", {
        _ = cli.run("--instant", "click", "#note")
        let typed = cli.run("--raw", "type", "Hi there!")
        guard typed.status == 0, js("document.querySelector('#note').value") == "Hi there!" else { return "type: \(typed.stdout) \(typed.stderr)" }
        _ = cli.run("--instant", "press", "Meta+a")
        _ = cli.run("--instant", "type", "Replaced")
        guard js("document.querySelector('#note').value") == "Replaced" else { return "Meta+a then type: \(js("document.querySelector('#note').value"))" }
        _ = cli.run("--instant", "press", "Backspace")
        guard js("document.querySelector('#note').value") == "Replace" else { return "Backspace: \(js("document.querySelector('#note').value"))" }
        let back = cli.run("--instant", "press", "Shift+Tab")
        guard back.status == 0, js("document.activeElement.id") == "save" else { return "Shift+Tab: \(js("document.activeElement.id"))" }
        let bad = cli.run("press", "Hyper+q")
        return bad.status != 0 && bad.stderr.contains("unknown modifier Hyper") ? nil : "a bad chord: \(bad.stderr)"
    }())
    check("input-key-down-up", {
        resetLog()
        _ = cli.run("--instant", "click", "#note")
        _ = cli.run("key", "down", "Shift")
        _ = cli.run("key", "press", "a")
        _ = cli.run("key", "up", "Shift")
        let keys = js("JSON.stringify(log.filter(e => e.t === 'keydown').map(e => e.key + (e.shift ? '+shift' : '') + ':' + e.trusted))")
        return keys == #"["Shift+shift:true","A+shift:true"]"# ? nil : "key events: \(keys)"
    }())
    sample("after-keys")

    // MARK: Scroll, mouse, highlight.
    check("input-scroll", {
        let into = cli.run("--raw", "scroll", "#far")
        guard into.status == 0, (Double(js("scrollY")) ?? 0) > 500 else { return "scroll #far: \(into.stdout) \(into.stderr) \(js("scrollY"))" }
        let before = Double(js("scrollY")) ?? 0
        let wheel = cli.run("scroll", "0", "-300")
        let after = Double(js("scrollY")) ?? 0
        guard wheel.status == 0, abs(before - 300 - after) < 2 else { return "scroll 0 -300 went from \(before) to \(after)" }
        let mouse = cli.run("mouse", "wheel", "0", "-5000")
        return mouse.status == 0 && js("scrollY") == "0" ? nil : "mouse wheel: \(mouse.stderr) \(js("scrollY"))"
    }())
    check("input-mouse", {
        resetLog()
        let json = js("JSON.stringify((r => [r.left + r.width / 2, r.top + r.height / 2])(document.querySelector('#btn').getBoundingClientRect()))")
        guard let point = try? JSONDecoder().decode([Double].self, from: Data(json.utf8)), point.count == 2 else { return "no point: \(json)" }
        let (x, y) = (String(Int(point[0])), String(Int(point[1])))
        let click = cli.run("mouse", "click", x, y)
        guard click.status == 0, events("click") == ["click:btn:true"] else { return "mouse click: \(click.stderr) \(events("click"))" }
        _ = cli.run("--instant", "mouse", "move", x, y)
        let down = cli.run("mouse", "down")
        let up = cli.run("mouse", "up")
        guard down.status == 0, up.status == 0 else { return "mouse down/up: \(down.stderr) \(up.stderr)" }
        let presses = events("mousedown,mouseup").filter { $0.contains(":btn:") }
        return presses == ["mousedown:btn:true", "mouseup:btn:true", "mousedown:btn:true", "mouseup:btn:true"] ? nil : "presses: \(presses)"
    }())
    check("input-highlight", {
        let before = cli.run("snapshot").stdout
        let res = cli.run("--raw", "highlight", "#btn")
        guard res.status == 0, res.stdout.hasPrefix("highlighted #btn") else { return "highlight: \(res.stdout) \(res.stderr)" }
        let shown = js("document.querySelectorAll('div[aria-hidden=\"true\"][style*=\"pointer-events\"]').length")
        guard shown == "1" else { return "no outline on the page: \(shown)" }
        guard cli.run("snapshot").stdout == before else { return "the outline shows in the snapshot" }
        usleep(2_500_000)
        let left = js("document.querySelectorAll('div[aria-hidden=\"true\"][style*=\"pointer-events\"]').length")
        return left == "0" ? nil : "the outline is still there after 2.5 s"
    }())
    sample("after-mouse")

    // MARK: Wait.
    check("input-wait-ms-target-gone-enabled", {
        let ms = cli.run("--raw", "wait", "300")
        guard ms.status == 0, ms.stdout.hasPrefix("waited 300 ms") else { return "wait 300: \(ms.stdout) \(ms.stderr)" }
        _ = js("(setTimeout(() => document.body.append(Object.assign(document.createElement('p'), {id: 'late', textContent: 'Late text'})), 600), true)")
        let target = cli.run("--raw", "wait", "#late")
        guard target.status == 0, target.stdout.hasPrefix("waited") else { return "wait #late: \(target.stdout) \(target.stderr)" }
        _ = js("(setTimeout(() => document.querySelector('#late').remove(), 600), true)")
        let gone = cli.run("--raw", "wait", "#late", "--gone")
        guard gone.status == 0, gone.stdout.hasPrefix("waited") else { return "wait --gone: \(gone.stdout) \(gone.stderr)" }
        _ = js("(document.querySelector('#later').disabled = true, setTimeout(() => document.querySelector('#later').disabled = false, 600), true)")
        let enabled = cli.run("--raw", "wait", "#later", "--enabled")
        guard enabled.status == 0, enabled.stdout.hasPrefix("waited") else { return "wait --enabled: \(enabled.stdout) \(enabled.stderr)" }
        let timeout = cli.run("wait", "#never", "--timeout", "2")
        return timeout.status != 0 && timeout.stderr.contains("timed out") ? nil : "wait #never: \(timeout.stderr)"
    }())
    check("input-wait-text-url-load", {
        _ = js("(setTimeout(() => document.querySelector('#out').textContent = 'Shown later', 500), true)")
        let text = cli.run("--raw", "wait", "--text", "Shown later")
        guard text.status == 0, text.stdout.hasPrefix("waited") else { return "wait --text: \(text.stdout) \(text.stderr)" }
        // The link opens a tab, which becomes the agent's current one; the wait finds its URL there.
        _ = cli.run("--instant", "click", "#pop")
        let url = cli.run("--raw", "wait", "--url", "b=popped")
        guard url.status == 0, url.stdout.contains("a URL containing b=popped") else { return "wait --url: \(url.stdout) \(url.stderr)" }
        let tabs = cli.run("--raw", "tab", "list").stdout
        guard let popped = tabs.split(separator: "\n").first(where: { $0.contains("b=popped") }) else { return "no popup tab: \(tabs)" }
        let id = popped.dropFirst(2).prefix { $0 != ":" }
        _ = cli.run("tab", "close", String(id))
        let first = tabs.split(separator: "\n").first { $0.contains("/input") }?.dropFirst(2).prefix { $0 != ":" } ?? "1"
        _ = cli.run("tab", "select", String(first))
        _ = cli.run("eval", "(location.href = '/slow', true)")
        let load = cli.run("--raw", "wait", "--load")
        guard load.status == 0, load.stdout.contains("the page to load") else { return "wait --load: \(load.stdout) \(load.stderr)" }
        return js("document.querySelector('img').complete") == "true" ? nil : "wait --load returned before the image loaded"
    }())
    _ = cli.run("goto", at("/input"))
    sample("after-wait")

    // MARK: Dialogs.
    check("input-dialog-confirm", {
        let click = cli.run("click", "#conf")
        guard click.status == 0, click.stdout.contains("- dialog confirm: \"Sure?\""), click.stdout.contains("dialog accept") else {
            return "click #conf: \(click.status) \(click.stdout) \(click.stderr)"
        }
        sample("dialog-open")
        let status = cli.run("dialog", "status")
        guard status.stdout.contains("- Type: confirm"), status.stdout.contains("- Message: Sure?") else { return "status: \(status.stdout)" }
        let accept = cli.run("--raw", "dialog", "accept")
        guard accept.status == 0, js("document.querySelector('#out').textContent") == "confirm true" else { return "accept: \(accept.stdout) \(accept.stderr)" }
        _ = cli.run("--instant", "click", "#conf")
        _ = cli.run("dialog", "dismiss")
        return js("document.querySelector('#out').textContent") == "confirm false" ? nil : "dismiss: \(js("document.querySelector('#out').textContent"))"
    }())
    check("input-dialog-prompt", {
        _ = cli.run("--instant", "click", "#prm")
        let accept = cli.run("--raw", "dialog", "accept", "hi")
        guard accept.status == 0, js("document.querySelector('#out').textContent") == "prompt hi" else { return "accept hi: \(accept.stdout) \(accept.stderr)" }
        let none = cli.run("dialog", "accept")
        guard none.status != 0, none.stderr.contains("no dialog is open") else { return "accept with none open: \(none.stderr)" }
        return cli.run("--raw", "dialog", "status").stdout.hasPrefix("no dialog is open") ? nil : "status with none open"
    }())
    check("input-dialog-auto-dismiss", {
        _ = cli.run("--instant", "click", "#conf")
        let next = cli.run("eval", "document.querySelector('#out').textContent")
        guard next.status == 0, next.stdout.contains("\"confirm false\""), next.stdout.contains("was dismissed before eval ran") else {
            return "the next command: \(next.stdout) \(next.stderr)"
        }
        // A dialog from eval itself returns at once instead of holding the command until its timeout.
        let start = Date()
        let evaled = cli.run("eval", "alert('from eval')")
        guard evaled.status == 0, evaled.stdout.contains("dialog alert: \"from eval\""), Date().timeIntervalSince(start) < 10 else {
            return "eval alert: \(evaled.stdout) \(evaled.stderr)"
        }
        _ = cli.run("dialog", "accept")
        return nil
    }())
    sample("after-dialogs")

    // MARK: Upload and download.
    check("input-upload", {
        let file = "\(tempBase)/upload-me.txt"
        try? "upload body\n".write(toFile: file, atomically: true, encoding: .utf8)
        resetLog()
        let res = cli.run("--raw", "upload", "#file", file)
        sample("after-upload")
        guard res.status == 0 else { return "upload: \(res.stderr)" }
        guard js("document.querySelector('#file').files[0].name") == "upload-me.txt" else { return "files: \(js("document.querySelector('#file').files.length"))" }
        guard events("change").contains("change:file:true") else { return "no change event: \(events("change"))" }
        // A button that opens the chooser gets the files the same way, with no Open panel.
        let viaButton = cli.run("--raw", "upload", "#pick", file)
        sample("after-upload-button")
        guard viaButton.status == 0, js("document.querySelector('#hidden-file').files[0]?.name") == "upload-me.txt" else {
            return "upload through a button: \(viaButton.stdout) \(viaButton.stderr)"
        }
        return nil
    }())
    check("input-download", {
        let out = "\(tempBase)/out/hello.txt"
        let res = cli.run("--raw", "download", "#dl", "-o", out)
        sample("after-download")
        guard res.status == 0, res.stdout.hasPrefix("saved \(out) (14 bytes)") else { return "download -o: \(res.stdout) \(res.stderr)" }
        guard readFileText(out) == "hello download" else { return "file holds '\(readFileText(out))'" }
        let attached = cli.run("--raw", "download", "#attach")
        let path = "\(root)/downloads/report.csv"
        guard attached.status == 0, attached.stdout.hasPrefix("saved \(path)") else { return "download an attachment: \(attached.stdout) \(attached.stderr)" }
        return readFileText(path) == "a,b\n1,2\n" ? nil : "report.csv holds '\(readFileText(path))'"
    }())

    // MARK: Focus and quit.
    sample("before-quit")
    check("input-no-secure-input", secureLeaks.isEmpty ? nil : secureLeaks.joined(separator: "; "))
    let quit = cli.run("quit")
    let left: [pid_t] = {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if matchingPIDs(pattern: appPath).isEmpty { return [] }
            usleep(100_000)
        }
        return matchingPIDs(pattern: appPath)
    }()
    check("input-quit-clean", {
        guard quit.status == 0 else { return "quit: \(quit.status) \(quit.stderr)" }
        if !left.isEmpty { return "Autoweb processes still running after quit: \(left)" }
        let last = readFileText(stderrLog).split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        return last == "autoweb: shutdown" ? nil : "stderr did not end with 'autoweb: shutdown' (last line: '\(last)')"
    }())
    check("input-no-lingering-processes", matchingPIDs(pattern: appPath).isEmpty ? nil : "still running: \(matchingPIDs(pattern: appPath))")

    reportWindowNeverRaised(tracker)
    reportNeverFrontmost(sampler: sampler, appID: appID, asns: asns)
}

/// Runs the CLI with its own AUTOWEB_ROOT and nothing from the caller's autoweb environment.
private struct InputCLI {
    let path: String
    let env: [String: String]

    init(path: String, root: String) {
        self.path = path
        var env = ProcessInfo.processInfo.environment
        env["AUTOWEB_WORKSPACE"] = nil
        env["AUTOWEB_APP"] = nil
        env["AUTOWEB_INSTANT"] = nil
        env["AUTOWEB_ROOT"] = root
        self.env = env
    }

    func run(_ args: String...) -> ProcessResult {
        runProcess(path, args, env: env)
    }
}

// The input pages.
//   /input          every control the suite drives, and `log`, each input event with its target id and isTrusted
//   /page?b=<id>    titled "page <id>", for the popup
//   /slow           an image that takes 1 s to load, for wait --load
//   /report.csv     a CSV sent as an attachment
private func makeInputServer() throws -> TestHTTPServer {
    let input = """
        <!doctype html><title>input</title>
        <style>body{font:16px sans-serif;margin:20px} .box{width:120px;height:60px;border:1px solid #999;display:inline-block;margin:6px}
        #spacer{height:1600px}</style>
        <h1>Input</h1>
        <button id="btn" onclick="this.textContent = 'Clicked ' + (++window.clicks)">Press me</button>
        <div id="hov" class="box" onmouseenter="this.textContent = 'hovered'">hover zone</div>
        <label><input type="checkbox" id="cb"> Agree</label>
        <label><input type="radio" name="r" id="r1" checked> One</label>
        <form id="form" onsubmit="event.preventDefault(); document.querySelector('#out').textContent = 'submitted ' + document.querySelector('#name').value">
          <input id="name" placeholder="Name"> <input id="pw" type="password" placeholder="Password"> <button id="save">Save</button>
        </form>
        <textarea id="note" placeholder="Note"></textarea>
        <select id="color"><option value="r">Red</option><option value="g">Green</option><option value="b">Blue</option></select>
        <input id="day" type="date">
        <div style="position:relative;display:inline-block"><button id="covered">Under</button>
          <div id="overlay" style="position:absolute;inset:0;background:rgba(0,0,0,.3)"></div></div>
        <div id="src" class="box" draggable="true">drag me</div><div id="dst" class="box">drop here</div>
        <div id="psrc" class="box">pointer source</div><div id="pdst" class="box">pointer target</div>
        <button id="later" onclick="this.textContent = 'Later done'">Later</button>
        <button id="conf" onclick="document.querySelector('#out').textContent = 'confirm ' + confirm('Sure?')">Confirm</button>
        <button id="prm" onclick="document.querySelector('#out').textContent = 'prompt ' + prompt('Name?', 'def')">Prompt</button>
        <p id="out">none</p>
        <input type="file" id="file">
        <input type="file" id="hidden-file" style="display:none"><button id="pick" onclick="document.querySelector('#hidden-file').click()">Pick a file</button>
        <a id="dl" href="data:text/plain;base64,aGVsbG8gZG93bmxvYWQ=" download="hello.txt">Download</a>
        <a id="attach" href="/report.csv">Report</a>
        <a id="pop" href="/page?b=popped" target="_blank">Open popup</a>
        <div id="spacer"></div><button id="far">Far button</button>
        <script>
        window.clicks = 0; window.log = [];
        for (const t of ['click', 'mousemove', 'mouseover', 'mousedown', 'mouseup', 'keydown', 'input', 'change', 'drop'])
          document.addEventListener(t, e => log.push({ t, id: e.target.id, trusted: e.isTrusted, key: e.key, shift: e.shiftKey }), true);
        const dst = document.querySelector('#dst');
        dst.addEventListener('dragover', e => e.preventDefault());
        dst.addEventListener('drop', e => { e.preventDefault(); dst.textContent = 'dropped'; });
        let pressed = false;
        document.querySelector('#psrc').addEventListener('mousedown', () => pressed = true);
        document.querySelector('#pdst').addEventListener('mouseup', () => { if (pressed) document.querySelector('#pdst').textContent = 'pointer dropped'; pressed = false; });
        </script>
        """
    var server: TestHTTPServer?
    server = try TestHTTPServer(name: "input-pages", delay: { $0.contains("/slow.png") ? 1.0 : 0 }, respondWithHeaders: { line, _ in
        let parts = line.split(separator: " ")
        let target = parts.count == 3 ? URLComponents(string: String(parts[1])) : nil
        let id = target?.queryItems?.first { $0.name == "b" }?.value ?? ""
        switch target?.path {
        case "/input":
            return ("200 OK", input, htmlType)
        case "/slow":
            return ("200 OK", "<!doctype html><title>slow</title><img src=\"/slow.png\" alt=\"slow\">", htmlType)
        case "/slow.png":
            return ("200 OK", "", "image/png")
        case "/report.csv":
            return ("200 OK", "a,b\n1,2\n", "text/csv")
        default:
            return ("200 OK", "<!doctype html><title>page \(id)</title><p>page \(id)</p>", htmlType)
        }
    })
    server!.extraHeaders = { line in
        line.contains("/report.csv") ? ["Content-Disposition: attachment; filename=\"report.csv\""] : []
    }
    try server!.start()
    return server!
}
