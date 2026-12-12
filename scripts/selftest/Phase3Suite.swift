import AVFoundation
import CoreGraphics
import Darwin
import Foundation

// Ad blocking, fake devices, demo video, passkeys and install, through the real CLI only:
// - adblock: `config set adblock on` for one workspace fails a tracker request there; another workspace still loads it.
// - geo: a page's navigator.geolocation reports the position set, after a reload too, and nothing after `geo clear`.
// - media: getUserMedia gives one live video track and one live audio track from the test pattern; no device is asked.
// - video: a recording of a click and a fill is a 0600 MP4 with an ftyp box that AVFoundation reads.
// - passkeys: a credential a page makes on a named profile shows in `passkey list` without its private key, and
//   `passkey delete <prefix>` removes it.
// - install: `install cli` links the bundled CLI and `install skill` writes a 0600 SKILL.md, both under /tmp.
// Another app keeps focus throughout: Autoweb must never come to the front or raise its window, and must quit cleanly.
func runPhase3Suite(_ args: SuiteArgs) {
    let ctx = SelftestContext(name: "phase3", appPath: args.appPath, appID: args.appID)
    defer { ctx.cleanup() }
    let root = ctx.root
    let tempBase = ctx.tempBase

    let server: TestHTTPServer
    do {
        server = try TestHTTPServer(name: "p3") { requestLine in
            if requestTarget(requestLine).path.hasPrefix("/ads") {
                return ("200 OK", """
                    <!doctype html><title>p3 ads</title><div id="out">pending</div>
                    <script>
                    fetch('http://ad.doubleclick.net/track?id=7').then((r) => r.text()).then(
                      (t) => { document.getElementById('out').textContent = 'loaded:' + t; },
                      (e) => { document.getElementById('out').textContent = 'blocked:' + e.name; });
                    </script>
                    """, htmlType)
            }
            return ("200 OK", """
                <!doctype html><title>p3 page</title>
                <button id="go" onclick="this.textContent = 'clicked'">Go</button> <input id="name">
                """, htmlType)
        }
        try server.start()
    } catch {
        fail("test-servers", "\(error)")
        return
    }
    defer { _ = server.stop() }
    let page = "http://127.0.0.1:\(server.port)/"
    let adsPage = "http://127.0.0.1:\(server.port)/ads"

    // The app is launched as the CLI would launch it, in the background, with stderr kept for the shutdown line.
    guard ctx.launchProductApp(checkName: "p3-launch") != nil else {
        ctx.finish()
        return
    }
    ctx.sample("after-launch")
    let shell = ctx.cli()
    let cliPath = shell.path
    func cli(_ args: [String]) -> ProcessResult { shell.run(args) }
    func ok(_ args: [String]) -> String? { shell.ok(args) }
    func raw(_ args: [String]) -> String { shell.raw(args) }

    // Waits in the page until #out leaves "pending".
    let outcome = "new Promise((ok) => { const t = setInterval(() => { const v = document.getElementById('out').textContent; "
        + "if (v !== 'pending') { clearInterval(t); ok(v); } }, 50); setTimeout(() => ok('timeout'), 8000); })"

    // MARK: adblock

    check("p3-adblock-per-workspace", {
        if let problem = ok(["-w", "ads1", "config", "set", "adblock", "on"]) { return problem }
        if let problem = ok(["-w", "ads1", "open", adsPage]) { return problem }
        let blocked = raw(["-w", "ads1", "eval", outcome])
        guard blocked.hasPrefix("blocked:") else { return "ads1 with adblock on: \(blocked)" }
        let status = cli(["-w", "ads1", "adblock", "status"]).stdout
        guard raw(["-w", "ads1", "adblock", "status"]) == "on",
              let line = status.split(whereSeparator: \.isNewline).first(where: { $0.contains("Blocked in tab") }),
              let count = Int(line.split(separator: ":").last?.trimmingCharacters(in: .whitespaces) ?? ""), count >= 1 else {
            return "ads1 adblock status: \(status)"
        }
        // ads2 keeps adblock off. A mock answers the tracker locally, so nothing leaves the Mac and a load proves it was
        // not blocked.
        if let problem = ok(["-w", "ads2", "open"]) ?? ok(["-w", "ads2", "net", "mock", "*doubleclick.net*", "--body", "tracked",
                                                      "--header", "Access-Control-Allow-Origin: *"])
            ?? ok(["-w", "ads2", "goto", adsPage]) { return problem }
        let loaded = raw(["-w", "ads2", "eval", outcome])
        guard loaded == "loaded:tracked" else { return "ads2 with adblock off: \(loaded)" }
        let off = cli(["-w", "ads2", "adblock", "status"]).stdout
        guard raw(["-w", "ads2", "adblock", "status"]) == "off", off.contains("Blocked in tab") && off.contains(": 0") else {
            return "ads2 adblock status: \(off)"
        }
        return ok(["ws", "close", "ads1"]) ?? ok(["ws", "close", "ads2"])
    }())
    ctx.sample("after-adblock")

    // MARK: geolocation

    let position = "new Promise((ok, no) => navigator.geolocation.getCurrentPosition("
        + "(p) => ok(p.coords.latitude + ',' + p.coords.longitude), (e) => ok('error:' + e.code), { timeout: 4000 }))"
    check("p3-geo", {
        if let problem = ok(["-w", "dev", "open", page]) { return problem }
        if let problem = ok(["-w", "dev", "geo", "set", "37.7749", "-122.4194"]) { return problem }
        let now = raw(["-w", "dev", "eval", position])
        guard now == "37.7749,-122.4194" else { return "after geo set: \(now)" }
        guard raw(["-w", "dev", "geo", "get"]).hasPrefix("37.7749, -122.4194") else { return "geo get: \(raw(["-w", "dev", "geo", "get"]))" }
        if let problem = ok(["-w", "dev", "reload"]) { return problem }
        let reloaded = raw(["-w", "dev", "eval", position])
        guard reloaded == "37.7749,-122.4194" else { return "after reload: \(reloaded)" }
        if let problem = ok(["-w", "dev", "geo", "clear"]) { return problem }
        return raw(["-w", "dev", "geo", "get"]) == "none" ? nil : "geo get after clear: \(raw(["-w", "dev", "geo", "get"]))"
    }())

    // MARK: fake media

    check("p3-fake-media", {
        if let problem = ok(["-w", "dev", "media", "set", "pattern"]) { return problem }
        let tracks = raw(["-w", "dev", "eval", """
            navigator.mediaDevices.getUserMedia({ video: true, audio: true }).then((s) =>
              s.getVideoTracks().filter((t) => t.readyState === 'live').length + ',' +
              s.getAudioTracks().filter((t) => t.readyState === 'live').length + ',' + (s instanceof MediaStream))
            """])
        guard tracks == "1,1,true" else { return "getUserMedia gave \(tracks)" }
        guard raw(["-w", "dev", "media", "get"]).hasPrefix("pattern") else { return "media get: \(raw(["-w", "dev", "media", "get"]))" }
        if let problem = ok(["-w", "dev", "media", "clear"]) { return problem }
        return raw(["-w", "dev", "media", "get"]) == "none" ? nil : "media get after clear"
    }())
    ctx.sample("after-devices")

    // MARK: video

    check("p3-video", {
        let out = "\(tempBase)/videos/demo.mp4"
        if let problem = ok(["-w", "dev", "goto", page]) { return problem }
        if let problem = ok(["-w", "dev", "video", "start", "-o", out]) { return problem }
        guard raw(["-w", "dev", "video", "status"]).contains(out) else { return "video status: \(raw(["-w", "dev", "video", "status"]))" }
        if cli(["-w", "dev", "video", "resume"]).status == 0 { return "resumed an active recording" }
        if let problem = ok(["-w", "dev", "click", "#go"]) ?? ok(["-w", "dev", "video", "pause"]) { return problem }
        let paused = raw(["-w", "dev", "video", "status"])
        guard paused.hasPrefix("paused"), paused.contains(out) else { return "paused status: \(paused)" }
        if cli(["-w", "dev", "video", "pause"]).status == 0 { return "paused twice" }
        if cli(["-w", "dev", "video", "start"]).status == 0 { return "started a second recording while paused" }
        if let problem = ok(["-w", "dev", "video", "resume"]) ?? ok(["-w", "dev", "fill", "#name", "recorded demo"])
            ?? ok(["-w", "dev", "wait", "600"]) { return problem }
        if let problem = ok(["-w", "dev", "video", "pause"]) { return problem }
        let stop = cli(["-w", "dev", "video", "stop"])
        guard stop.status == 0, stop.stdout.contains(out), stop.stdout.contains("Frames") else { return "video stop: \(stop.stdout) \(stop.stderr)" }
        guard fileMode(out) == 0o600 else { return "demo.mp4 mode is \(octal(fileMode(out)))" }
        guard let data = FileManager.default.contents(atPath: out), data.count > 1000,
              String(decoding: data[4..<8], as: UTF8.self) == "ftyp" else { return "demo.mp4 is not an MP4" }
        let asset = AVURLAsset(url: URL(fileURLWithPath: out))
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var seconds = 0.0
        Task {
            seconds = (try? await asset.load(.duration)).map(CMTimeGetSeconds) ?? 0
            done.signal()
        }
        done.wait()
        guard seconds > 0 else { return "AVFoundation reads a duration of \(seconds) s" }
        return raw(["-w", "dev", "video", "status"]) == "not recording" ? nil : "still recording after stop"
    }())
    ctx.sample("after-video")
    check("p3-dev-close", ok(["ws", "close", "dev"]))

    // MARK: passkeys

    check("p3-passkeys", {
        if let problem = ok(["-w", "pk", "-p", "pktest", "open", "http://localhost:\(server.port)/"]) { return problem }
        // A click gives the page focus emulation: WebAuthn refuses a document that is not focused.
        if let problem = ok(["-w", "pk", "click", "#go"]) { return problem }
        let id = raw(["-w", "pk", "eval", """
            navigator.credentials.create({ publicKey: {
              challenge: new Uint8Array(32), rp: { id: 'localhost', name: 'Autoweb selftest' },
              user: { id: new Uint8Array([1, 2, 3, 4]), name: 'pk-user@example.com', displayName: 'PK User' },
              pubKeyCredParams: [{ type: 'public-key', alg: -7 }],
              authenticatorSelection: { residentKey: 'required', userVerification: 'preferred' } } }).then((c) => c.id)
            """])
        guard id.count >= 16 else { return "credentials.create gave '\(id)'" }
        let list = cli(["-w", "pk", "passkey", "list"]).stdout
        guard list.contains(id), list.contains("localhost"), list.contains("pk-user@example.com"), list.contains("profile pktest") else {
            return "passkey list: \(list)"
        }
        let file = "\(root)/passkeys.json"
        guard fileMode(file) == 0o600 else { return "passkeys.json mode is \(octal(fileMode(file)))" }
        let stored = (try? JSONSerialization.jsonObject(with: Data(readFileText(file).utf8))) as? [[String: Any]] ?? []
        guard let key = stored.first?["privateKey"] as? String, key.count > 20 else { return "passkeys.json holds no private key" }
        guard !list.contains(key), !list.contains(String(key.prefix(24))) else { return "passkey list shows the private key" }
        guard cli(["passkey", "list", "--rp", "example.org"]).stdout.contains("no passkeys") else { return "--rp did not filter" }
        if let problem = ok(["-w", "pk", "passkey", "delete", String(id.prefix(10))]) { return problem }
        let after = cli(["-w", "pk", "passkey", "list"]).stdout
        return after.contains(id) ? "still listed after delete: \(after)" : nil
    }())
    ctx.sample("after-passkeys")

    // MARK: install

    check("p3-install", {
        let link = "\(tempBase)/bin/autoweb"
        let skill = "\(tempBase)/skills/autoweb/SKILL.md"
        if let problem = ok(["install", "cli", "--dest", link]) { return problem }
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link) else { return "\(link) is not a symlink" }
        guard target.hasSuffix("/Autoweb.app/Contents/Helpers/autoweb") || target == cliPath else { return "\(link) points at \(target)" }
        guard cli(["install", "cli", "--dest", link]).stdout.contains("already up to date") else { return "a second install changed the link" }
        if let problem = ok(["install", "skill", "claude", "--dest", skill]) { return problem }
        guard fileMode(skill) == 0o600, readFileText(skill).contains("name: autoweb") else {
            return "SKILL.md mode \(octal(fileMode(skill))): \(readFileText(skill).prefix(80))"
        }
        FileManager.default.createFile(atPath: "\(tempBase)/foreign", contents: Data("mine".utf8))
        let refused = cli(["install", "skill", "codex", "--dest", "\(tempBase)/foreign"])
        guard refused.status != 0, readFileText("\(tempBase)/foreign") == "mine" else { return "install skill replaced a foreign file" }
        return nil
    }())

    // MARK: quit

    ctx.quitClean(cli: shell, prefix: "p3-")
    ctx.finish()
}
