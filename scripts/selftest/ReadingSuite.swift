import Darwin
import Foundation

// Navigation and reading through the real autoweb CLI: open, goto, back, forward, reload, history, snapshot, find,
// markdown, eval, forms, tables and links. Two local servers give two origins. The page server is 127.0.0.1:A; the
// frame server is reached as 127.0.0.1:B (another origin, same site, so Chrome keeps it in the page's process) and as
// localhost:B (another site, so Chrome puts it in a process of its own: an out-of-process iframe).
func runReadingSuite(_ args: SuiteArgs) {
    let ctx = SelftestContext(name: "reading", appPath: args.appPath, appID: args.appID)
    defer { ctx.cleanup() }
    let root = ctx.root

    let frames: TestHTTPServer
    let pages: TestHTTPServer
    do {
        frames = try makeFrameServer()
        pages = try makePageServer(framePort: frames.port)
    } catch {
        fail("reading-servers", "\(error)")
        return
    }
    defer {
        _ = pages.stop()
        _ = frames.stop()
    }
    func at(_ path: String) -> String { "http://127.0.0.1:\(pages.port)\(path)" }

    guard ctx.launchProductApp(checkName: "reading-launch") != nil else {
        ctx.finish()
        return
    }
    let cli = ctx.cli()
    ctx.sample("after-launch")

    // MARK: open and goto: headers, Basic auth, redirects.
    check("open-headers", {
        let res = cli.run("-w", "r", "open", at("/headers?b=h1"), "--header", "X-One: 1", "--header", "X-Two: two")
        guard res.status == 0, res.stdout.contains("- Title: headers h1") else { return "open: \(res.status) \(res.stdout) \(res.stderr)" }
        let seen = pages.entry("headers h1")
        return seen == "headers h1 x-one=1 x-two=two" ? nil : "the server saw '\(seen ?? "<no request>")'"
    }())
    check("goto-headers-not-kept", {
        let res = cli.run("-w", "r", "goto", at("/headers?b=h2"))
        guard res.status == 0 else { return "goto: \(res.stderr)" }
        let seen = pages.entry("headers h2")
        return seen == "headers h2 x-one= x-two=" ? nil : "the next load still sent headers: '\(seen ?? "<no request>")'"
    }())
    // A 401 the app has no login for brings up Chrome's own "Sign in" window, which window-never-raised would
    // catch; every load here sends the login first.
    check("goto-basic-auth", {
        let res = cli.run("-w", "r", "goto", at("/secret?b=a1"), "--basic-auth", "agent:s3cret-pw")
        guard res.status == 0, res.stdout.contains("- Title: secret ok") else { return "with a login: \(res.status) \(res.stdout) \(res.stderr)" }
        if res.stdout.contains("s3cret-pw") || res.stderr.contains("s3cret-pw") { return "the password shows in the reply" }
        if readFileText("\(root)/logs/commands.log").contains("s3cret-pw") { return "the password shows in the command log" }
        // The login goes to its own origin alone: the frame server is another origin.
        _ = cli.run("-w", "r", "eval", "fetch('http://127.0.0.1:\(frames.port)/inner?label=probe').then(r => r.status)")
        let leaked = frames.requests.filter { $0.hasPrefix("auth-header") && $0.contains("Basic") }
        return leaked.isEmpty ? nil : "another origin got the login: \(leaked)"
    }())
    check("open-basic-auth-new-tab", {
        let res = cli.run("-w", "r2", "open", at("/secret?b=a2"), "--basic-auth", "agent:s3cret-pw")
        return res.status == 0 && res.stdout.contains("- Title: secret ok") ? nil : "open: \(res.status) \(res.stdout) \(res.stderr)"
    }())
    check("goto-redirect-event", {
        let res = cli.run("-w", "r", "goto", at("/redirect?b=r1"))
        guard res.status == 0, res.stdout.contains("- Title: page redirected") else { return "goto: \(res.stdout) \(res.stderr)" }
        return res.stdout.contains("### Events\n- redirected from \(at("/redirect?b=r1")) to \(at("/page?b=redirected"))")
            ? nil : "no redirect event: \(res.stdout)"
    }())
    ctx.sample("after-goto")

    // MARK: back, forward, reload, history.
    check("back-forward", {
        let back = cli.run("-w", "r", "back")
        guard back.status == 0, back.stdout.contains("- Title: secret ok") else { return "back: \(back.stdout) \(back.stderr)" }
        let forward = cli.run("-w", "r", "forward")
        guard forward.status == 0, forward.stdout.contains("- Title: page redirected") else { return "forward: \(forward.stdout) \(forward.stderr)" }
        let more = cli.run("-w", "r", "forward")
        return more.status != 0 && more.stderr.contains("no later page") ? nil : "forward at the end: \(more.status) \(more.stdout) \(more.stderr)"
    }())
    check("reload", {
        let before = pages.count("get redirected")
        let res = cli.run("-w", "r", "reload")
        guard res.status == 0, res.stdout.contains("- Title: page redirected") else { return "reload: \(res.stdout) \(res.stderr)" }
        return pages.count("get redirected") == before + 1 ? nil : "the server saw no second request"
    }())
    check("history", {
        let res = cli.run("-w", "r", "history")
        guard res.status == 0 else { return "history: \(res.stderr)" }
        guard res.stdout.contains("* 0: page redirected <\(at("/page?b=redirected"))>"),
              res.stdout.contains("  -1: secret ok <\(at("/secret?b=a1"))>"),
              res.stdout.contains("  -3: headers h1 <\(at("/headers?b=h1"))>") else { return "history: \(res.stdout)" }
        let short = cli.run("-w", "r", "history", "--max-results", "2")
        let section = short.stdout.components(separatedBy: "### Page").first ?? ""
        let entries = section.components(separatedBy: "\n").filter { $0.hasPrefix("  -") || $0.hasPrefix("* ") }
        return entries.count == 2 && short.stdout.contains(" earlier not shown") ? nil : "history --max-results 2: \(short.stdout)"
    }())
    check("tab-moved-event", {
        let res = cli.run("-w", "r", "goto", at("/later"))
        guard res.status == 0, res.stdout.contains("- Title: later") else { return "goto: \(res.stdout) \(res.stderr)" }
        // The page moves itself 800 ms after it loads; the move must happen between two commands.
        guard waitUntil(timeout: 5, { pages.count("get moved") > 0 }) else { return "the page never moved itself" }
        let next = cli.run("-w", "r", "history")
        return next.stdout.contains("- tab moved from \(at("/later")) to \(at("/page?b=moved")) since the last command")
            ? nil : "no move event: \(next.stdout)"
    }())
    ctx.sample("after-history")

    // MARK: snapshot across shadow DOM, a same-process cross-origin frame and an out-of-process one.
    var mainRef = "", oopifRef = "", processRef = ""
    check("snapshot-frames", {
        let res = cli.run("-w", "r", "goto", at("/frames"))
        guard res.status == 0 else { return "goto: \(res.stderr)" }
        let snap = cli.run("-w", "r", "snapshot")
        guard snap.status == 0 else { return "snapshot: \(snap.stderr)" }
        let out = snap.stdout
        guard let main = ref(of: "button \"Main button\"", in: out),
              let shadow = ref(of: "button \"Shadow button\"", in: out),
              let process = ref(of: "button \"Inner button process\"", in: out),
              let oopif = ref(of: "button \"Inner button oopif\"", in: out) else { return "missing elements: \(out)" }
        let all = refs(in: out)
        if Set(all).count != all.count { return "refs repeat: \(all)" }
        if Set([main, shadow, process, oopif]).count != 4 { return "refs collide: \(main) \(shadow) \(process) \(oopif)" }
        (mainRef, processRef, oopifRef) = (main, process, oopif)
        return nil
    }())
    check("snapshot-refs-persist", {
        let again = cli.run("-w", "r", "snapshot").stdout
        let now = [ref(of: "button \"Main button\"", in: again), ref(of: "button \"Inner button process\"", in: again),
                   ref(of: "button \"Inner button oopif\"", in: again)]
        return now == [mainRef, processRef, oopifRef] ? nil : "refs changed: \(now) vs \([mainRef, processRef, oopifRef])"
    }())
    check("snapshot-target-in-frame", {
        let res = cli.run("-w", "r", "snapshot", oopifRef)
        return res.status == 0 && res.stdout.contains("button \"Inner button oopif\" [ref=\(oopifRef)]")
            ? nil : "snapshot \(oopifRef): \(res.stdout) \(res.stderr)"
    }())

    // MARK: find.
    check("find", {
        let res = cli.run("-w", "r", "find", "inner button")
        guard res.status == 0, res.stdout.contains("Inner button process"), res.stdout.contains("Inner button oopif") else {
            return "find: \(res.stdout) \(res.stderr)"
        }
        // Each match comes under the lines that enclose it: the iframe it lives in.
        guard res.stdout.contains("- iframe") else { return "find left out the enclosing iframe: \(res.stdout)" }
        let one = cli.run("-w", "r", "find", "inner button", "--max-results", "1")
        guard one.stdout.contains("(1 more; --max-results to see them)") else { return "find --max-results 1: \(one.stdout)" }
        let none = cli.run("-w", "r", "find", "no such words")
        return none.status != 0 && none.stderr.contains("nothing on the page matches") ? nil : "find nothing: \(none.stdout) \(none.stderr)"
    }())
    ctx.sample("after-snapshot")

    // MARK: eval and js.
    check("eval-sync-async", {
        let sum = cli.run("-w", "r", "eval", "1 + 2")
        guard sum.status == 0, sum.stdout.hasPrefix("### Result\n3\n") else { return "eval 1 + 2: \(sum.stdout) \(sum.stderr)" }
        let later = cli.run("-w", "r", "js", "new Promise(r => setTimeout(() => r('later'), 100))")
        guard later.status == 0, later.stdout.hasPrefix("### Result\n\"later\"\n") else { return "js promise: \(later.stdout) \(later.stderr)" }
        let raw = cli.run("-w", "r", "--raw", "eval", "({a: [1, 2]})")
        return raw.stdout == "{\"a\":[1,2]}\n" ? nil : "eval --raw: '\(raw.stdout)'"
    }())
    check("eval-target-main", {
        let res = cli.run("-w", "r", "eval", "(el) => el.textContent", mainRef)
        return res.status == 0 && res.stdout.hasPrefix("### Result\n\"Main button\"") ? nil : "eval on \(mainRef): \(res.stdout) \(res.stderr)"
    }())
    check("eval-target-frames", {
        let oopif = cli.run("-w", "r", "eval", "(el) => el.textContent + ' ' + location.host", oopifRef)
        guard oopif.status == 0, oopif.stdout.hasPrefix("### Result\n\"Inner button oopif localhost:\(frames.port)\"") else {
            return "eval on the out-of-process frame's \(oopifRef): \(oopif.stdout) \(oopif.stderr)"
        }
        let process = cli.run("-w", "r", "eval", "(el) => el.textContent + ' ' + location.host", processRef)
        guard process.status == 0, process.stdout.hasPrefix("### Result\n\"Inner button process 127.0.0.1:\(frames.port)\"") else {
            return "eval on the cross-origin frame's \(processRef): \(process.stdout) \(process.stderr)"
        }
        // CSS that only the out-of-process frame matches, found without a ref.
        let css = cli.run("-w", "r", "eval", "(el) => el.textContent", "#inner-oopif")
        return css.status == 0 && css.stdout.hasPrefix("### Result\n\"Inner button oopif\"") ? nil : "eval on #inner-oopif: \(css.stdout) \(css.stderr)"
    }())
    check("eval-errors", {
        let thrown = cli.run("-w", "r", "eval", "(() => { throw new Error('boom') })()")
        guard thrown.status != 0, thrown.stderr.contains("Error: boom") else { return "a throw: \(thrown.status) \(thrown.stdout) \(thrown.stderr)" }
        let syntax = cli.run("-w", "r", "eval", "let x = 1; x")
        guard syntax.status != 0, syntax.stderr.contains("SyntaxError"), syntax.stderr.contains("eval takes one expression") else {
            return "a statement: \(syntax.status) \(syntax.stderr)"
        }
        let ambiguous = cli.run("-w", "r", "eval", "(el) => el.id", "role=button[name=\"Inner button\"]")
        guard ambiguous.status != 0, ambiguous.stderr.contains("matches 2 elements in different frames"),
              ambiguous.stderr.contains("[ref=\(processRef)]"), ambiguous.stderr.contains("[ref=\(oopifRef)]") else {
            return "an ambiguous target: \(ambiguous.status) \(ambiguous.stderr)"
        }
        let samePage = cli.run("-w", "r", "eval", "(el) => el.id", "button")
        return samePage.status != 0 && samePage.stderr.contains("matches") && samePage.stderr.contains("[ref=e")
            ? nil : "an ambiguous CSS target: \(samePage.status) \(samePage.stderr)"
    }())
    check("eval-navigation", {
        let res = cli.run("-w", "r", "eval", "location.href = '/page?b=evalnav'")
        return res.status == 0 && res.stdout.contains("- Title: page evalnav") ? nil : "eval that navigates: \(res.stdout) \(res.stderr)"
    }())
    ctx.sample("after-eval")

    // MARK: snapshot --diff.
    check("snapshot-diff", {
        _ = cli.run("-w", "r", "goto", at("/diff"))
        let first = cli.run("-w", "r", "snapshot", "--diff")
        guard first.status == 0, first.stdout.contains("no earlier snapshot of this page") else { return "first --diff: \(first.stdout) \(first.stderr)" }
        _ = cli.run("-w", "r", "eval", "document.querySelector('input').focus()")
        let focus = cli.run("-w", "r", "snapshot", "--diff")
        guard focus.stdout.hasPrefix("### Snapshot\nno changes since the last snapshot") else { return "focus only: \(focus.stdout)" }
        _ = cli.run("-w", "r", "eval", "document.querySelector('ul').append(Object.assign(document.createElement('li'), {textContent: 'Added item'}))")
        let added = cli.run("-w", "r", "snapshot", "--diff")
        guard added.stdout.contains("+ ") && added.stdout.contains("Added item") else { return "a DOM change: \(added.stdout)" }
        return added.stdout.contains("First item") ? "the diff repeats unchanged siblings: \(added.stdout)" : nil
    }())

    // MARK: markdown.
    check("markdown-article", {
        let res = cli.run("-w", "r", "goto", at("/article"))
        guard res.status == 0 else { return "goto: \(res.stderr)" }
        let md = cli.run("-w", "r", "markdown")
        guard md.status == 0, md.stdout.contains("### Markdown\n"), md.stdout.contains("Reading the quiet river") else { return "markdown: \(md.stdout) \(md.stderr)" }
        if md.stdout.contains("Site navigation link") { return "the article kept the navigation: \(md.stdout)" }
        if md.stdout.contains("base64") { return "a data: image came through: \(md.stdout)" }
        return md.stdout.contains("[image]") ? nil : "no [image] placeholder: \(md.stdout)"
    }())
    check("markdown-all-and-target", {
        let all = cli.run("-w", "r", "markdown", "--all")
        guard all.status == 0, all.stdout.contains("Site navigation link"), !all.stdout.contains("base64") else { return "markdown --all: \(all.stdout) \(all.stderr)" }
        let part = cli.run("-w", "r", "--raw", "markdown", "#second")
        guard part.status == 0, part.stdout.contains("The second part"), !part.stdout.contains("Reading the quiet river") else {
            return "markdown #second: \(part.stdout) \(part.stderr)"
        }
        return nil
    }())
    ctx.sample("after-markdown")

    // MARK: forms, tables and links.
    check("extract-forms", {
        guard cli.run("-w", "r", "goto", at("/extract")).status == 0 else { return "goto /extract failed" }
        let res = cli.run("-w", "r", "forms")
        guard res.status == 0, res.stdout.contains("### Forms\n") else { return "forms: \(res.stdout) \(res.stderr)" }
        let expected = [
            #"- form "login" [method=post] [action=\#(at("/login"))]"#,
            #"input[email] "Email" name="email" value="a@b.test" [required]"#,
            #"input[password] "Password" name="pw" value=<hidden>"#,
            #"input[checkbox] "Remember me" name="remember" value="on" [checked]"#,
            #"button[submit] "Sign in""#,
            "- (fields outside any form)",
            #"input[text] "Search" name="q" [required] [invalid: "#,
        ]
        if let missing = expected.first(where: { !res.stdout.contains($0) }) { return "no '\(missing)' in \(res.stdout)" }
        if res.stdout.contains("hunter2-pw") { return "the password value shows: \(res.stdout)" }
        if res.stdout.contains("csrf") { return "a hidden input shows: \(res.stdout)" }
        if res.stdout.contains("[ref=") { return "refs show before any snapshot gave them: \(res.stdout)" }
        _ = cli.run("-w", "r", "snapshot")
        let again = cli.run("-w", "r", "forms")
        guard again.stdout.contains(#"name="email" value="a@b.test" [required] [ref=e"#) else { return "no snapshot ref after a snapshot: \(again.stdout)" }
        let json = cli.run("-w", "r", "--json", "forms")
        guard json.status == 0, json.stdout.contains(#""forms":"#), !json.stdout.contains("hunter2-pw") else { return "forms --json: \(json.stdout)" }
        return nil
    }())
    check("extract-tables", {
        let res = cli.run("-w", "r", "--raw", "tables")
        let table = """
            Table 1: Prices
            | Plan | Cost |
            | --- | --- |
            | Free | $0 |
            | Pro \\| Team | $9 |
            """
        guard res.status == 0, res.stdout.contains(table) else { return "tables: \(res.stdout) \(res.stderr)" }
        if res.stdout.contains("Hidden table") { return "a hidden table shows: \(res.stdout)" }
        let none = cli.run("-w", "r", "--raw", "tables", "#box")
        return none.status == 0 && none.stdout.contains("(no tables)") ? nil : "tables #box: \(none.stdout) \(none.stderr)"
    }())
    check("extract-links", {
        let res = cli.run("-w", "r", "--raw", "links")
        guard res.status == 0 else { return "links: \(res.stderr)" }
        let lines = res.stdout.split(separator: "\n").map(String.init)
        let expected = [#"- "Docs" \#(at("/docs?b=x"))"#, #"- "Example" https://example.com/"#, #"- "Shadow link" \#(at("/shadow"))"#]
        guard lines.prefix(3).map({ $0.replacingOccurrences(of: #" \[ref=e\d+\]"#, with: "", options: .regularExpression) }) == expected else {
            return "links: \(res.stdout)"
        }
        if lines.count != 3 { return "the duplicate Docs link or the hidden link shows: \(res.stdout)" }
        let capped = cli.run("-w", "r", "--raw", "links", "--max-results", "1")
        guard capped.stdout.contains("- (2 more not shown; --max-results 3 shows all)") else { return "links --max-results 1: \(capped.stdout)" }
        let scoped = cli.run("-w", "r", "--raw", "links", "#box")
        let scopedLines = scoped.stdout.split(separator: "\n")
        return scopedLines.count == 1 && scopedLines[0].contains("\"Docs\"") ? nil : "links #box: \(scoped.stdout) \(scoped.stderr)"
    }())
    ctx.sample("after-extract")

    // MARK: quit.
    ctx.quitClean(cli: cli, prefix: "reading-")
    ctx.finish()
}

/// The ref on the first snapshot line containing `label`.
private func ref(of label: String, in text: String) -> String? {
    guard let line = text.split(separator: "\n").first(where: { $0.contains(label) }),
          let range = line.range(of: #"\[ref=(e\d+)\]"#, options: .regularExpression) else { return nil }
    return String(line[range].dropFirst(5).dropLast())
}

private func refs(in text: String) -> [String] {
    text.split(separator: "\n").compactMap { line in
        line.range(of: #"\[ref=(e\d+)\]"#, options: .regularExpression).map { String(line[$0].dropFirst(5).dropLast()) }
    }
}

extension TestHTTPServer {
    /// The last recorded entry that starts with `prefix`.
    func entry(_ prefix: String) -> String? {
        requests.last { $0 == prefix || $0.hasPrefix(prefix + " ") }
    }

    func count(_ entry: String) -> Int {
        requests.filter { $0 == entry }.count
    }
}

// The frame server. /inner?label=<l> is a small page whose heading, button and button id carry the label. Records
// "auth-header <label> <Authorization>".
private func makeFrameServer() throws -> TestHTTPServer {
    // Weak, because the server holds this handler.
    weak var server: TestHTTPServer?
    let made = try TestHTTPServer(name: "reading-frames", delay: { _ in 0 }, respondWithHeaders: { line, headers in
        let label = requestTarget(line).query["label"] ?? ""
        server?.record("auth-header \(label) \(headers["authorization"] ?? "")")
        return ("200 OK", """
            <!doctype html><title>inner \(label)</title>
            <h2>Inner \(label)</h2><button id="inner-\(label)">Inner button \(label)</button>
            """, htmlType)
    })
    server = made
    try made.start()
    return made
}

// The page server. Records "get <b>", "headers <b> x-one=… x-two=…" and "auth <b> <Authorization>".
//   /page?b=<id>       titled "page <id>"
//   /headers?b=<id>    records the X-One and X-Two headers it was sent
//   /secret?b=<id>     401 with a Basic challenge unless sent agent:s3cret-pw; titled "secret ok" or "denied"
//   /redirect?b=<id>   302 to /page?b=redirected
//   /later             moves itself to /page?b=moved 800 ms after it loads
//   /frames            shadow DOM plus the frame server as another origin and as another site
//   /diff              a list and a text field for snapshot --diff
//   /article           an article with navigation around it and a data: image
private func makePageServer(framePort: Int) throws -> TestHTTPServer {
    let good = "Basic " + Data("agent:s3cret-pw".utf8).base64EncodedString()
    let pixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
    let story = (1...6).map { "Sentence \($0) of a story about a river that runs quietly through a small town at the edge of the hills." }
        .joined(separator: " ")
    weak var server: TestHTTPServer?
    let made = try TestHTTPServer(name: "reading-pages", delay: { _ in 0 }, respondWithHeaders: { line, headers in
        let (path, items) = requestTarget(line)
        let id = items["b"] ?? ""
        switch path {
        case "/headers":
            server?.record("headers \(id) x-one=\(headers["x-one"] ?? "") x-two=\(headers["x-two"] ?? "")")
            return ("200 OK", "<!doctype html><title>headers \(id)</title><p>headers</p>", htmlType)
        case "/secret":
            server?.record("auth \(id) \(headers["authorization"] ?? "")")
            if headers["authorization"] == good {
                return ("200 OK", "<!doctype html><title>secret ok</title><p>welcome</p>", htmlType)
            }
            return ("401 Unauthorized", "<!doctype html><title>denied</title><p>denied</p>", htmlType)
        case "/redirect":
            return ("302 Found", "", htmlType)
        case "/later":
            return ("200 OK", """
                <!doctype html><title>later</title><p>moving soon</p>
                <script>addEventListener('load', () => setTimeout(() => location.href = '/page?b=moved', 800))</script>
                """, htmlType)
        case "/frames":
            return ("200 OK", """
                <!doctype html><title>frames</title>
                <h1>Main</h1><button id="main">Main button</button>
                <div id="host"></div>
                <script>
                  const root = document.getElementById('host').attachShadow({ mode: 'open' });
                  root.innerHTML = '<button>Shadow button</button>';
                </script>
                <iframe title="process" src="http://127.0.0.1:\(framePort)/inner?label=process" width="400" height="120"></iframe>
                <iframe title="oopif" src="http://localhost:\(framePort)/inner?label=oopif" width="400" height="120"></iframe>
                """, htmlType)
        case "/diff":
            return ("200 OK", """
                <!doctype html><title>diff</title>
                <h1>Diff</h1><ul><li>First item</li><li>Second item</li></ul><input placeholder="Name">
                """, htmlType)
        case "/extract":
            return ("200 OK", """
                <!doctype html><title>extract</title>
                <form name="login" method="post" action="/login">
                <label>Email <input type="email" name="email" value="a@b.test" required></label>
                <label>Password <input type="password" name="pw" value="hunter2-pw"></label>
                <label><input type="checkbox" name="remember" checked> Remember me</label>
                <input type="hidden" name="csrf" value="csrf-token">
                <button type="submit">Sign in</button>
                </form>
                <label>Search <input name="q" required></label>
                <table><caption>Prices</caption><thead><tr><th>Plan</th><th>Cost</th></tr></thead>
                <tbody><tr><td>Free</td><td>$0</td></tr><tr><td>Pro | Team</td><td>$9</td></tr></tbody></table>
                <table style="display:none"><caption>Hidden table</caption><tr><td>x</td></tr></table>
                <div id="box"><a href="/docs?b=x">Docs</a></div>
                <a href="https://example.com/">Example</a> <a href="/docs?b=x">Docs</a>
                <a href="/hidden" style="display:none">Hidden link</a>
                <div id="host"></div>
                <script>document.getElementById('host').attachShadow({ mode: 'open' }).innerHTML = '<a href="/shadow">Shadow link</a>';</script>
                """, htmlType)
        case "/article":
            return ("200 OK", """
                <!doctype html><html><head><title>Reading the quiet river</title>
                <meta property="og:type" content="article"></head><body>
                <nav><a href="/page?b=nav">Site navigation link</a> <a href="/page?b=nav2">Another navigation link</a></nav>
                <main><article><h1>Reading the quiet river</h1>
                <p>\(story)</p>
                <p><img alt="river chart" src="data:image/png;base64,\(pixel)" srcset="/chart.png 1x"></p>
                <p><a href="data:image/png;base64,\(pixel)">the chart as a file</a></p>
                <section id="second"><h2>Second part</h2><p>The second part of the story is short.</p></section>
                </article></main>
                <footer>Footer text</footer></body></html>
                """, htmlType)
        default:
            server?.record("get \(id)")
            return ("200 OK", "<!doctype html><title>page \(id)</title><p>page \(id)</p>", htmlType)
        }
    })
    server = made
    made.extraHeaders = { line in
        let (path, _) = requestTarget(line)
        switch path {
        case "/secret": return ["WWW-Authenticate: Basic realm=\"reading\""]
        case "/redirect": return ["Location: /page?b=redirected"]
        default: return []
        }
    }
    try made.start()
    return made
}
