import Darwin
import Foundation

// Sign-in walls and the person's 1Password autofill, against a local test server:
// - login detection: a password form, a two-step email form and a 302 to /login?next= each add `- Login: required`
//   and a `- Note:` that names `autoweb ask` to the Page section, `page.login` to --json and both lines to --raw's
//   stderr. An article with a navbar "Sign in" link adds nothing.
// - 1Password autofill: a .test-only notification runs the same fill as the person's picker against a stand-in `op`
//   (AUTOWEB_TEST_OP_BIN). A username and password form, a two-step form, a one-time code field and a controlled input
//   (a value tracker that ignores programmatic sets) all take the login, and the password stays out of eval and
//   snapshot replies afterwards.
// Another app keeps focus throughout: Autoweb must never come to the front or raise its window, and must quit cleanly.
func runLogin1PasswordSuite(appPath: String, appID: String) {
    print("== login-1p")
    let tempBase = "/tmp/aw-selftest-l1p-\(getpid())"
    let root = "\(tempBase)/root"
    let opDir = "\(tempBase)/op"
    let exePattern = "\(appPath)/Contents/MacOS/Autoweb"
    try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(atPath: opDir, withIntermediateDirectories: true)
    let frameKey: String = {
        let resolved = realpath(root, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        } ?? root
        return "autoweb.root.\(String(resolved.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "_" })).windowFrame"
    }()
    defer {
        for pid in matchingPIDs(pattern: appPath) { kill(pid, SIGKILL) }
        _ = runProcess("/usr/bin/defaults", ["delete", appID, frameKey])
        removeTempDir(tempBase)
    }

    let server: TestHTTPServer
    do {
        server = try TestHTTPServer(name: "l1p") { requestLine in
            let parts = requestLine.split(separator: " ")
            let path = parts.count == 3 ? String(parts[1]) : "/"
            return Login1PasswordPages.reply(path)
        }
        server.extraHeaders = { line in line.hasPrefix("GET /app ") ? ["Location: /login?next=/app"] : [] }
        try server.start()
    } catch {
        fail("test-servers", "\(error)")
        return
    }
    defer { _ = server.stop() }
    let base = "http://127.0.0.1:\(server.port)"

    // The stand-in `op`: three Login items, read from files so the script holds no logic beyond picking one.
    let stdPassword = "S3cret-Std-Pass!42"
    let reactPassword = "R3act-Pass-Word"
    let otpCode = "246810"
    let op = "\(opDir)/op"
    func item(_ id: String, _ username: String, _ password: String, totp: String? = nil) -> String {
        var fields = [
            #"{"id":"username","type":"STRING","purpose":"USERNAME","label":"username","value":"\#(username)"}"#,
            #"{"id":"password","type":"CONCEALED","purpose":"PASSWORD","label":"password","value":"\#(password)"}"#,
        ]
        if let totp {
            fields.append(#"{"id":"totp","type":"OTP","label":"one-time password","value":"otpauth://totp/x?secret=JBSWY3DPEHPK3PXP","totp":"\#(totp)"}"#)
        }
        return #"{"id":"\#(id)","fields":[\#(fields.joined(separator: ","))]}"#
    }
    let list = """
        [{"id":"std1","title":"Example Std","vault":{"name":"Private"},"additional_information":"alice@example.com","urls":[{"href":"\(base)/login","primary":true}]},
         {"id":"otp1","title":"Example OTP","vault":{"name":"Private"},"additional_information":"alice@example.com","urls":[{"href":"\(base)/otp"}]},
         {"id":"rct1","title":"Example React","vault":{"name":"Private"},"additional_information":"react-user","urls":[{"href":"\(base)/react"}]}]
        """
    let files = [
        "list.json": list,
        "std1.json": item("std1", "alice@example.com", stdPassword),
        "otp1.json": item("otp1", "alice@example.com", stdPassword, totp: otpCode),
        "rct1.json": item("rct1", "react-user", reactPassword),
    ]
    for (name, text) in files {
        FileManager.default.createFile(atPath: "\(opDir)/\(name)", contents: Data(text.utf8), attributes: [.posixPermissions: 0o600])
    }
    let script = """
        #!/bin/sh
        dir='\(opDir)'
        case "$1 $2" in
        "item list") exec /bin/cat "$dir/list.json" ;;
        "item get") case "$3" in std1|otp1|rct1) exec /bin/cat "$dir/$3.json" ;; esac ;;
        esac
        echo "[ERROR] 2024/01/01 00:00:00 unknown op call: $*" >&2
        exit 1
        """
    FileManager.default.createFile(atPath: op, contents: Data(script.utf8), attributes: [.posixPermissions: 0o700])

    let sampler = FrontmostSampler()
    sampler.record(frontmostASN())
    let tracker = WindowTracker()
    sampler.start()
    var asns: [String?] = []
    func sample(_ stage: String) { tracker.sample(stage: stage, appPIDs: Set(matchingPIDs(pattern: appPath))) }

    var env = ProcessInfo.processInfo.environment
    env["AUTOWEB_WORKSPACE"] = nil
    env["AUTOWEB_APP"] = nil
    env["AUTOWEB_ROOT"] = root
    let cliPath = "\(appPath)/Contents/Helpers/autoweb"
    func cli(_ args: [String]) -> ProcessResult { runProcess(cliPath, args, env: env) }
    func ok(_ args: [String]) -> String? {
        let res = cli(args)
        return res.status == 0 ? nil : "\(args.joined(separator: " ")): \(res.stdout) \(res.stderr)"
    }
    func raw(_ args: [String]) -> String {
        cli(args + ["--raw"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    let log = "\(tempBase)/app.log"
    let opened = runProcess("/usr/bin/open", ["-g", "-n", "--env", "AUTOWEB_ROOT=\(root)", "--env", "AUTOWEB_TEST_OP_BIN=\(op)",
                                              "--stderr", log, appPath])
    let socketDeadline = Date().addingTimeInterval(15)
    while Date() < socketDeadline, !FileManager.default.fileExists(atPath: "\(root)/autoweb.sock") { usleep(100_000) }
    let pidDeadline = Date().addingTimeInterval(5)
    var launched = false
    while Date() < pidDeadline {
        if let pid = matchingPIDs(pattern: exePattern).first, let asn = runningASN(pid: pid) {
            asns.append(asn)
            launched = true
            break
        }
        usleep(50_000)
    }
    guard opened.status == 0, launched, FileManager.default.fileExists(atPath: "\(root)/autoweb.sock") else {
        fail("l1p-launch", "open exited \(opened.status): \(opened.stderr) \(readFileText(log))")
        reportWindowNeverRaised(tracker)
        reportNeverFrontmost(sampler: sampler, appID: appID, asns: asns)
        return
    }
    pass("l1p-launch")
    sample("after-launch")

    /// Runs the person's fill through the test notification and returns the app's answer ("ok ..." or "error=...").
    func fill(_ workspace: String, _ item: String) -> String {
        let prefix = "autoweb: onepassword-fill \(workspace) \(item) "
        let count = { (text: String) in text.components(separatedBy: "\n").filter { $0.hasPrefix(prefix) }.count }
        let before = count(readFileText(log))
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name("\(appID).onepassword-fill"), object: nil,
            userInfo: ["workspace": workspace, "item": item], deliverImmediately: true)
        let deadline = Date().addingTimeInterval(25)
        while Date() < deadline {
            let text = readFileText(log)
            if count(text) > before, let line = text.components(separatedBy: "\n").last(where: { $0.hasPrefix(prefix) }) {
                return String(line.dropFirst(prefix.count))
            }
            usleep(100_000)
        }
        return "no answer within 25 s"
    }
    func base64(_ text: String) -> String { Data(text.utf8).base64EncodedString() }

    // MARK: login detection

    check("l1p-detect-password-form", {
        let res = cli(["-w", "ld", "open", "\(base)/login"])
        guard res.status == 0, res.stdout.contains("- Login: required ("),
              let note = res.stdout.split(separator: "\n").first(where: { $0.hasPrefix("- Note: ") }),
              note.contains("autoweb ask") else { return "open /login: \(res.stdout) \(res.stderr)" }
        let json = cli(["-w", "ld", "snapshot", "--json"])
        let object = (try? JSONSerialization.jsonObject(with: Data(json.stdout.utf8))) as? [String: Any]
        let page = object?["page"] as? [String: Any]
        guard let login = page?["login"] as? String, login.hasPrefix("required"),
              (page?["note"] as? String)?.contains("autoweb ask") == true else { return "--json page: \(json.stdout)" }
        let rawRes = cli(["-w", "ld", "reload", "--raw"])
        guard rawRes.stderr.contains("autoweb: Login: required ("), rawRes.stderr.contains("autoweb ask"),
              !rawRes.stdout.contains("Login:") else { return "--raw: stdout \(rawRes.stdout) stderr \(rawRes.stderr)" }
        return nil
    }())
    check("l1p-detect-two-step", {
        let res = cli(["-w", "ld", "goto", "\(base)/two-step"])
        return res.status == 0 && res.stdout.contains("- Login: required (") ? nil : "goto /two-step: \(res.stdout) \(res.stderr)"
    }())
    check("l1p-detect-redirect", {
        let res = cli(["-w", "ld", "goto", "\(base)/app"])
        guard res.status == 0, res.stdout.contains("/login?next="),
              res.stdout.contains("- Login: required (redirected to /login") else { return "goto /app: \(res.stdout) \(res.stderr)" }
        return nil
    }())
    check("l1p-no-false-positive-article", {
        let res = cli(["-w", "ld", "goto", "\(base)/article"])
        guard res.status == 0, res.stdout.contains("Field notes") else { return "goto /article: \(res.stdout) \(res.stderr)" }
        if res.stdout.contains("- Login:") || res.stdout.contains("require sign-in") { return "article flagged: \(res.stdout)" }
        let snap = cli(["-w", "ld", "snapshot"])
        return snap.stdout.contains("- Login:") ? "article snapshot flagged: \(snap.stdout)" : nil
    }())
    check("l1p-detect-close", ok(["ws", "close", "ld"]))
    sample("after-detection")

    // MARK: 1Password autofill

    check("l1p-fill-standard", {
        if let problem = ok(["-w", "fill", "open", "\(base)/login"]) { return problem }
        let answer = fill("fill", "Example Std")
        guard answer.hasPrefix("ok "), answer.contains("username"), answer.contains("password") else { return "fill: \(answer)" }
        let user = raw(["-w", "fill", "eval", "document.getElementById('username').value"])
        guard user == "alice@example.com" else { return "username field holds '\(user)'" }
        let same = raw(["-w", "fill", "eval", "document.getElementById('password').value === atob('\(base64(stdPassword))')"])
        guard same == "true" else { return "password field does not hold the item's password (\(same))" }
        return nil
    }())
    check("l1p-redact-eval-snapshot", {
        let value = cli(["-w", "fill", "eval", "document.getElementById('password').value"])
        guard value.status == 0, !value.stdout.contains(stdPassword), value.stdout.contains("<hidden>") else {
            return "eval of the password: \(value.stdout)"
        }
        let echo = raw(["-w", "fill", "eval", "document.getElementById('echo').textContent"])
        guard echo == "typed:<hidden>" else { return "eval of the page's echo: \(echo)" }
        let snap = cli(["-w", "fill", "snapshot"])
        guard snap.status == 0, !snap.stdout.contains(stdPassword), snap.stdout.contains("typed:<hidden>") else {
            return "snapshot: \(snap.stdout)"
        }
        let json = cli(["-w", "fill", "eval", "document.getElementById('echo').textContent", "--json"])
        return json.stdout.contains(stdPassword) ? "--json shows the password" : nil
    }())
    check("l1p-fill-two-step", {
        if let problem = ok(["-w", "fill", "goto", "\(base)/two-step"]) { return problem }
        let answer = fill("fill", "Example Std")
        guard answer.hasPrefix("ok "), answer.contains("username"), answer.contains("password") else { return "fill: \(answer)" }
        let email = raw(["-w", "fill", "eval", "document.getElementById('email').value"])
        guard email == "alice@example.com" else { return "email field holds '\(email)'" }
        let shown = raw(["-w", "fill", "eval", "document.getElementById('step2').style.display"])
        guard shown == "block" else { return "the password step never showed (\(shown))" }
        let same = raw(["-w", "fill", "eval", "document.getElementById('pw').value === atob('\(base64(stdPassword))')"])
        return same == "true" ? nil : "password field does not hold the item's password (\(same))"
    }())
    check("l1p-fill-otp", {
        if let problem = ok(["-w", "fill", "goto", "\(base)/otp"]) { return problem }
        let answer = fill("fill", "Example OTP")
        guard answer.hasPrefix("ok "), answer.contains("one-time code") else { return "fill: \(answer)" }
        let same = raw(["-w", "fill", "eval", "document.getElementById('code').value === atob('\(base64(otpCode))')"])
        return same == "true" ? nil : "code field does not hold the code (\(same))"
    }())
    check("l1p-fill-controlled-input", {
        if let problem = ok(["-w", "fill", "goto", "\(base)/react"]) { return problem }
        let answer = fill("fill", "Example React")
        guard answer.hasPrefix("ok "), answer.contains("username"), answer.contains("password") else { return "fill: \(answer)" }
        let state = raw(["-w", "fill", "eval", "document.getElementById('state').textContent"])
        let want = #"{"username":"react-user","passwordLength":\#(reactPassword.count),"events":true}"#
        return state == want ? nil : "the component's state is \(state), not \(want)"
    }())
    sample("after-autofill")
    check("l1p-fill-close", ok(["ws", "close", "fill"]))

    // MARK: quit

    check("l1p-quit-clean", {
        let res = cli(["quit"])
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline, !matchingPIDs(pattern: appPath).isEmpty { usleep(100_000) }
        guard res.status == 0, res.stdout.contains("Autoweb is quitting") else { return "quit: \(res.status) \(res.stdout) \(res.stderr)" }
        let last = readFileText(log).split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        return last == "autoweb: shutdown" ? nil : "stderr did not end with 'autoweb: shutdown' (last line: '\(last)')"
    }())
    check("l1p-no-lingering-processes", matchingPIDs(pattern: appPath).isEmpty ? nil : "still running: \(matchingPIDs(pattern: appPath))")
    let opLeft = runProcess("/usr/bin/pgrep", ["-f", op]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    check("l1p-no-lingering-op", opLeft.isEmpty ? nil : "op stand-in still running: \(opLeft)")
    reportWindowNeverRaised(tracker)
    reportNeverFrontmost(sampler: sampler, appID: appID, asns: asns)
}

/// The test server's pages.
enum Login1PasswordPages {
    static func reply(_ path: String) -> TestHTTPServer.Reply {
        if path.hasPrefix("/app") { return ("302 Found", "redirecting", htmlType) }
        if path.hasPrefix("/login") { return ("200 OK", login, htmlType) }
        if path.hasPrefix("/two-step") { return ("200 OK", twoStep, htmlType) }
        if path.hasPrefix("/otp") { return ("200 OK", otp, htmlType) }
        if path.hasPrefix("/react") { return ("200 OK", react, htmlType) }
        if path.hasPrefix("/article") { return ("200 OK", article, htmlType) }
        return ("404 Not Found", "not found", htmlType)
    }

    /// A username and password form. The page echoes what is typed into the password field, as a careless page
    /// might, so the reply redaction has something to hide.
    static let login = """
        <!doctype html><title>Sign in</title>
        <h1>Sign in to Example</h1>
        <form id="f" onsubmit="event.preventDefault()">
          <input id="username" name="username" type="text" autocomplete="username" placeholder="Username">
          <input id="password" name="password" type="password" autocomplete="current-password" placeholder="Password">
          <button type="submit">Sign in</button>
        </form>
        <div id="echo"></div>
        <script>
        document.getElementById('password').addEventListener('input',
          (e) => { document.getElementById('echo').textContent = 'typed:' + e.target.value; });
        </script>
        """

    /// The email first; Return shows the password step a moment later.
    static let twoStep = """
        <!doctype html><title>Sign in</title>
        <h1>Sign in</h1>
        <form id="f">
          <div id="step1"><input id="email" type="email" name="email" autocomplete="username" placeholder="Email">
            <button type="submit">Next</button></div>
          <div id="step2" style="display:none"><input id="pw" type="password" name="password" autocomplete="current-password">
            <button type="submit">Sign in</button></div>
        </form>
        <script>
        document.getElementById('f').addEventListener('submit', (e) => {
          e.preventDefault();
          if (document.getElementById('step2').style.display !== 'none') return;
          setTimeout(() => {
            document.getElementById('step1').style.display = 'none';
            document.getElementById('step2').style.display = 'block';
          }, 300);
        });
        </script>
        """

    static let otp = """
        <!doctype html><title>Verify</title>
        <h1>Two-factor authentication</h1>
        <form onsubmit="event.preventDefault()">
          <input id="code" name="code" autocomplete="one-time-code" inputmode="numeric" maxlength="6" placeholder="6-digit code">
          <button type="submit">Verify</button>
        </form>
        """

    /// Controlled inputs as React makes them: the component's state changes only on an input event whose value differs
    /// from the last value the component set, so a script that only assigns `.value` never reaches the state.
    static let react = """
        <!doctype html><title>Log in</title>
        <h1>Log in</h1>
        <form id="f" onsubmit="event.preventDefault()">
          <input id="u" name="username" autocomplete="username" placeholder="Username">
          <input id="p" type="password" name="password" autocomplete="current-password" placeholder="Password">
          <button type="submit">Log in</button>
        </form>
        <pre id="state"></pre>
        <script>
        const native = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value');
        const state = { username: '', password: '', events: false };
        const fields = { username: document.getElementById('u'), password: document.getElementById('p') };
        const tracked = new Map();
        const render = () => {
          for (const [key, el] of Object.entries(fields)) { tracked.set(el, state[key]); native.set.call(el, state[key]); }
          document.getElementById('state').textContent = JSON.stringify(
            { username: state.username, passwordLength: state.password.length, events: state.events });
        };
        for (const [key, el] of Object.entries(fields)) {
          Object.defineProperty(el, 'value', {
            configurable: true,
            get() { return native.get.call(el); },
            set(v) { tracked.set(el, String(v)); native.set.call(el, v); },
          });
          el.addEventListener('input', () => {
            const v = native.get.call(el);
            if (v === tracked.get(el)) return;
            state[key] = v;
            state.events = true;
            render();
          });
        }
        render();
        </script>
        """

    /// An article with a navbar sign-in link and a search box: not a sign-in wall.
    static let article: String = {
        let paragraph = "The river runs past the old mill, where the wheel still turns on spring mornings. "
            + "Visitors walk the towpath to the lock keeper's cottage and watch the narrowboats rise and fall. "
            + "In the afternoon the light comes low across the water and the herons stand still in the reeds."
        let body = (1...8).map { "<p>\($0). \(paragraph)</p>" }.joined(separator: "\n")
        return """
            <!doctype html><title>Field notes</title>
            <header><nav><a href="/">Home</a> <a href="/article">Articles</a> <a href="/login">Sign in</a>
              <form role="search"><input type="search" name="q" placeholder="Search"><button>Search</button></form></nav></header>
            <main><article><h1>Field notes</h1>
            \(body)
            </article></main>
            <footer><a href="/login">Log in</a> · <a href="/about">About</a></footer>
            """
    }()
}
