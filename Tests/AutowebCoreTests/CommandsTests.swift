import Foundation
import Testing
import AutowebCore

private func run(_ argv: String...) throws -> Invocation {
    guard case .run(let invocation) = try CLIParser.parse(argv) else {
        Issue.record("expected a command for \(argv)")
        return Invocation(command: "")
    }
    return invocation
}

private func error(_ argv: [String]) -> String? {
    do {
        _ = try CLIParser.parse(argv)
        return nil
    } catch {
        return "\(error)"
    }
}

private func error(_ argv: String...) -> String? { error(argv) }

private func expectError(_ argv: String..., contains needles: [String], sourceLocation: SourceLocation = #_sourceLocation) {
    guard let message = error(argv) else {
        Issue.record("expected error for \(argv)", sourceLocation: sourceLocation)
        return
    }
    for needle in needles {
        #expect(message.contains(needle), "expected \(argv) error '\(message)' to contain '\(needle)'", sourceLocation: sourceLocation)
    }
}

@Test func flatVerbWithArgs() throws {
    let invocation = try run("goto", "https://example.com")
    #expect(invocation.command == "goto")
    #expect(invocation.args == ["https://example.com"])
    #expect(invocation.workspace == nil)
    #expect(!invocation.raw && !invocation.json && !invocation.instant)
}

@Test func globalOptionsAnywhere() throws {
    let invocation = try run("-w", "task1", "click", "e3", "--instant", "-p", "work", "--timeout=30", "--json", "-o", "out.md")
    #expect(invocation.command == "click")
    #expect(invocation.args == ["e3"])
    #expect(invocation.workspace == "task1")
    #expect(invocation.profile == "work")
    #expect(invocation.timeout == 30)
    #expect(invocation.json)
    #expect(invocation.instant)
    #expect(invocation.out == "out.md")
    #expect(try run("--workspace=a", "--profile", "b", "--out=x", "back").workspace == "a")
}

@Test func nounVerbCommandsJoinWithOneSpace() throws {
    #expect(try run("tab", "new", "https://a.example").command == "tab new")
    #expect(try run("tab", "new", "https://a.example").args == ["https://a.example"])
    #expect(try run("ws", "close-all").command == "ws close-all")
    #expect(try run("mouse", "wheel", "0", "-300").args == ["0", "-300"])
    #expect(try run("cookie", "set", "sid", "v", "--domain", "x.com", "--secure").options == ["domain": "x.com", "secure": ""])
}

@Test func profileProxyHasItsOwnVerbs() throws {
    let set = try run("profile", "proxy", "set", "work", "socks5://h:1080")
    #expect(set.command == "profile proxy set")
    #expect(set.args == ["work", "socks5://h:1080"])
    #expect(try run("profile", "proxy", "unset", "work").command == "profile proxy unset")
    #expect(error("profile", "proxy") == "profile proxy needs a command: set, unset; run autoweb help profile proxy")
    #expect(error("profile", "proxy", "clear", "w") == "unknown profile proxy command 'clear'; profile proxy takes set, unset")
}

@Test func jsIsEval() throws {
    #expect(try run("js", "1+1").command == "eval")
}

@Test func doubleDashEndsOptions() throws {
    let invocation = try run("type", "--", "--not-an-option")
    #expect(invocation.args == ["--not-an-option"])
    #expect(try run("fill", "e3", "--", "-x").args == ["e3", "-x"])
}

@Test func negativeNumbersAreArguments() throws {
    #expect(try run("scroll", "0", "-250").args == ["0", "-250"])
    #expect(try run("mouse", "move", "-1.5", "2").args == ["-1.5", "2"])
}

@Test func unknownOptionsFailWithoutGuessing() {
    expectError("--bogus-flag", contains: ["unknown option", "--bogus-flag", "--"])
    expectError("goto", "x", "--sumbit", contains: ["unknown option", "--sumbit"])
    expectError("-z", "back", contains: ["unknown option", "-z", "help"])
}

@Test func knownOptionOnTheWrongCommandFails() {
    #expect(error("click", "e3", "--submit") == "click does not take --submit; run autoweb help click")
    #expect(error("click", "e3", "--secret-file", "f") == "click does not take --secret-file; run autoweb help click")
    #expect(error("click", "e3", "--header", "X-A: 1") == "click does not take --header; run autoweb help click")
}

@Test func unknownCommandsFailWithoutGuessing() {
    #expect(error("nonexistent-verb") == "unknown command 'nonexistent-verb'; run autoweb help")
    #expect(error("gotoo", "x") == "unknown command 'gotoo'; run autoweb help")
    #expect(error("tab") == "tab needs a command: list, new, select, close, clone; run autoweb help tab")
    #expect(error("tab", "neww") == "unknown tab command 'neww'; tab takes list, new, select, close, clone")
}

@Test func argumentCountsAreChecked() {
    #expect(error("goto") == "usage: autoweb goto <url>")
    #expect(error("back", "extra") == "usage: autoweb back")
    #expect(error("tab", "select") == "usage: autoweb tab select <index>")
    #expect(error("drag", "e1") == "usage: autoweb drag <from> <to>")
}

@Test func optionValuesAreChecked() {
    #expect(error("back", "--timeout") == "--timeout needs a value")
    #expect(error("back", "--timeout", "soon") == "--timeout must be a whole number of seconds above 0")
    #expect(error("back", "--timeout=0") == "--timeout must be a whole number of seconds above 0")
    #expect(error("back", "--raw=yes") == "--raw takes no value")
    #expect(error("back", "--raw", "--json") == "use --raw or --json, not both")
    #expect(error("-w") == "-w needs a value")
}

@Test func secretsOnlyWhereTheyAreRead() throws {
    let fill = try run("fill", "e3", "--secret-cmd", "pass show site")
    #expect(fill.secretCommand == "pass show site")
    #expect(fill.args == ["e3"])
    #expect(try run("profile", "proxy", "set", "w", "http://bob@h:8080", "--secret-file", "pw.txt").secretFile == "pw.txt")
    expectError("fill", "e3", "text", "--secret-cmd", "x", contains: ["fill", "--secret-cmd", "--secret-file"])
    expectError("fill", "e3", "--secret-cmd", "x", "--secret-file", "y", contains: ["--secret-cmd", "--secret-file", "both"])
    expectError("fill", "e3", contains: ["usage:", "fill"])
}

@Test func helpForms() throws {
    #expect(try CLIParser.parse([]) == .help([]))
    #expect(try CLIParser.parse(["help"]) == .help([]))
    #expect(try CLIParser.parse(["-h"]) == .help([]))
    #expect(try CLIParser.parse(["help", "profile"]) == .help(["profile"]))
    #expect(try CLIParser.parse(["help", "tab", "new"]) == .help(["tab", "new"]))
    #expect(try CLIParser.parse(["goto", "--help"]) == .help(["goto"]))
    #expect(try CLIParser.parse(["tab", "new", "-h"]) == .help(["tab", "new"]))
    #expect(try run("version").command == "version")
}

@Test func overviewListsGlobalsVerbsAndGroups() {
    let text = CommandRegistry.overview()
    for needle in ["-w, --workspace <name>", "-p, --profile <name>", "-o, --out <path>", "--raw", "--json", "--instant", "--timeout <seconds>",
                   "  goto <url>", "  eval <script>", "  screenshot [target]", "  mouse ", "  profile ", "  viewport ", "--` ends options"] {
        #expect(text.contains(needle), "missing \(needle)")
    }
    for verb in CommandRegistry.flatVerbs { #expect(text.contains("  \(verb)"), "missing \(verb)") }
    for noun in CommandRegistry.nouns { #expect(text.contains("  \(noun) "), "missing \(noun)") }
}

@Test func topicHelp() throws {
    let profile = try CommandRegistry.help(["profile"])
    #expect(profile.contains("profile list"))
    #expect(profile.contains("profile delete <name>"))
    #expect(profile.contains("profile proxy set <name> <url>"))
    #expect(profile.contains("profile proxy unset <name>"))
    #expect(!profile.contains("tab new"))
    let goto = try CommandRegistry.help(["goto"])
    #expect(goto.hasPrefix("usage: autoweb goto <url>"))
    let cookieSet = try CommandRegistry.help(["cookie", "set"])
    #expect(cookieSet.contains("--domain <domain>"))
    #expect(try CommandRegistry.help(["js"]).hasPrefix("usage: autoweb eval <script>"))
    #expect(throws: Failure("unknown command 'nope'; run autoweb help")) { try CommandRegistry.help(["nope"]) }
}

@Test func everyRegisteredCommandParses() throws {
    for spec in CommandRegistry.commands {
        let args = Array(repeating: "1", count: spec.minArgs)
        let argv = spec.name.split(separator: " ").map(String.init) + args
        let invocation = try CLIParser.parse(argv)
        if case .run(let parsed) = invocation {
            #expect(parsed.command == spec.name)
        } else if spec.name != "help" {
            Issue.record("\(spec.name) did not parse to a command")
        }
    }
}

@Test func requestCarriesCanonicalCommand() throws {
    let request = try run("-w", "t", "-p", "work", "tab", "new", "https://x.example", "--timeout", "9").request(defaultWorkspace: "default")
    #expect(request == Request(workspace: "t", profile: "work", command: "tab new", args: ["https://x.example"], options: [:], timeout: 9))
    let plain = try run("snapshot", "--diff", "--instant").request(defaultWorkspace: "default")
    #expect(plain.workspace == "default")
    #expect(plain.options == ["diff": "", "instant": ""])
}

@Test func repeatableHeadersAreValidatedAndEncoded() throws {
    let nav = try run("goto", "https://example.com", "--header", "X-One: 1", "--header=Authorization: Bearer tok")
    #expect(nav.command == "goto")
    #expect(CLIParser.decodeHeaders(nav.options["headers"]) == ["X-One: 1", "Authorization: Bearer tok"])

    let opened = try run("open", "https://example.com", "--header", "X-Env: staging")
    #expect(CLIParser.decodeHeaders(opened.options["headers"]) == ["X-Env: staging"])

    #expect(error("goto", "https://example.com", "--header", "NoColon") == "--header must be 'Name: Value'")
    #expect(error("goto", "https://example.com", "--header", ": value") == "--header name must be non-empty and contain no spaces")
    #expect(error("goto", "https://example.com", "--header", "Bad Name: value") == "--header name must be non-empty and contain no spaces")
    #expect(error("goto", "https://example.com", "--header", "X-A: 1\r\nX-Evil: 2") == "--header must not contain CR or LF")
    #expect(error("goto", "https://example.com", "--header", "X-A: 1\nX-Evil: 2") == "--header must not contain CR or LF")
}

@Test func basicAuthAcceptsInlineOrSecretSource() throws {
    let inline = try run("goto", "https://example.com", "--basic-auth", "alice:s3cr3t:extra")
    #expect(inline.options["basic-auth"] == nil)
    #expect(inline.options["basic-auth-user"] == "alice")
    #expect(inline.options["basic-auth-password"] == "s3cr3t:extra")

    let viaCmd = try run("open", "https://example.com", "--basic-auth", "alice", "--secret-cmd", "pass show site")
    #expect(viaCmd.options["basic-auth-user"] == "alice")
    #expect(viaCmd.options["basic-auth-password"] == nil)
    #expect(viaCmd.secretCommand == "pass show site")

    let viaFile = try run("goto", "https://example.com", "--basic-auth=bob", "--secret-file", "pw.txt")
    #expect(viaFile.options["basic-auth-user"] == "bob")
    #expect(viaFile.secretFile == "pw.txt")

    expectError("goto", "https://example.com", "--basic-auth", "alice:pw", "--secret-cmd", "x",
                contains: ["--basic-auth", "password", "--secret-cmd"])
    expectError("goto", "https://example.com", "--basic-auth", "alice",
                contains: ["--basic-auth", "password"])
    expectError("goto", "https://example.com", "--basic-auth", ":pw", contains: ["--basic-auth", "username"])
    expectError("goto", "https://example.com", "--basic-auth", "alice:", contains: ["--basic-auth", "password"])
    expectError("goto", "https://example.com", "--basic-auth", "alice:pw\r\n", contains: ["--basic-auth", "CR", "LF"])
    expectError("goto", "https://example.com", "--secret-file", "pw.txt", contains: ["goto", "--basic-auth"])
    expectError("open", "--secret-cmd", "pass", contains: ["open", "--basic-auth"])
}

@Test func markdownAllAndEvalTargetParse() throws {
    let mdAll = try run("markdown", "--all")
    #expect(mdAll.command == "markdown")
    #expect(mdAll.options["all"] == "")
    #expect(mdAll.args.isEmpty)

    let mdTarget = try run("markdown", "e12", "--all")
    #expect(mdTarget.args == ["e12"])
    #expect(mdTarget.options["all"] == "")

    let evalPlain = try run("eval", "document.title")
    #expect(evalPlain.command == "eval")
    #expect(evalPlain.args == ["document.title"])

    let evalTarget = try run("eval", "(el) => el.textContent", "e12")
    #expect(evalTarget.command == "eval")
    #expect(evalTarget.args == ["(el) => el.textContent", "e12"])

    let jsTarget = try run("js", "(el) => el.id", "role=button[name=\"Save\"]")
    #expect(jsTarget.command == "eval")
    #expect(jsTarget.args == ["(el) => el.id", "role=button[name=\"Save\"]"])

    #expect(error("eval") == "usage: autoweb eval <script> [target]")
    #expect(error("eval", "a", "b", "c") == "usage: autoweb eval <script> [target]")
}

@Test func forceGoesOnTargetedActions() throws {
    for verb in ["click", "check", "uncheck", "hover"] {
        #expect(try run(verb, "e3", "--force").options == ["force": ""])
    }
    #expect(try run("drag", "e1", "e2", "--force").options == ["force": ""])
    #expect(try run("select", "e1", "a", "b", "--force").options == ["force": ""])
    let fill = try run("fill", "e3", "x", "--force", "--submit")
    #expect(fill.options == ["force": "", "submit": ""])
    #expect(error("type", "x", "--force") == "type does not take --force; run autoweb help type")
    #expect(error("press", "Enter", "--force") == "press does not take --force; run autoweb help press")
}

@Test func enabledGoesOnWait() throws {
    let wait = try run("wait", "e3", "--enabled", "--timeout", "5")
    #expect(wait.options == ["enabled": ""])
    #expect(wait.timeout == 5)
    #expect(error("click", "e3", "--enabled") == "click does not take --enabled; run autoweb help click")
    #expect(try CommandRegistry.help(["wait"]).contains("--enabled"))
    #expect(try CommandRegistry.help(["click"]).contains("--force"))
}

@Test func instantTravelsInTheRequest() throws {
    var invocation = try run("click", "e3")
    #expect(invocation.request(defaultWorkspace: "w").options["instant"] == nil)
    invocation.instant = true
    #expect(invocation.request(defaultWorkspace: "w").options["instant"] == "")
}

@Test func consoleAndNetCommandsParse() throws {
    let consoleAll = try run("console", "list", "--clear", "--max-results", "50")
    #expect(consoleAll.command == "console list")
    #expect(consoleAll.args.isEmpty)
    #expect(consoleAll.options == ["clear": "", "max-results": "50"])

    let consoleErr = try run("console", "list", "error")
    #expect(consoleErr.command == "console list")
    #expect(consoleErr.args == ["error"])
    #expect(error("console", "list", "error", "extra") == "usage: autoweb console list [level]")

    let netList = try run("net", "list", "--filter", "/api", "--type", "fetch", "--clear", "--max-results=10")
    #expect(netList.command == "net list")
    #expect(netList.options == ["clear": "", "filter": "/api", "max-results": "10", "type": "fetch"])

    for verb in ["show", "get"] {
        let detail = try run("net", verb, "3", "--res-headers", "--res-body")
        // net get is an alias: the app only ever sees net show.
        #expect(detail.command == "net show")
        #expect(detail.args == ["3"])
        #expect(detail.options == ["res-body": "", "res-headers": ""])
    }

    let mock = try run("net", "mock", "*/api/*", "--status", "201", "--body", "{\"ok\":true}", "--content-type", "application/json",
                       "--header", "X-One: 1", "--header", "X-Two: 2",
                       "--remove-header", "X-Secret", "--remove-header=X-Other")
    #expect(mock.command == "net mock")
    #expect(mock.args == ["*/api/*"])
    #expect(mock.options["status"] == "201")
    #expect(mock.options["body"] == "{\"ok\":true}")
    #expect(mock.options["content-type"] == "application/json")
    #expect(CLIParser.decodeHeaders(mock.options["headers"]) == ["X-One: 1", "X-Two: 2"])
    #expect(CLIParser.decodeRemoveHeaders(mock.options["remove-headers"]) == ["X-Secret", "X-Other"])

    #expect(error("net", "mock", "*/api/*", "--remove-header", "Bad: Header") == "--remove-header must be a header name without spaces or colons")
    #expect(error("net", "mock", "*/api/*", "--remove-header", "X-A\r\nX-B") == "--remove-header must not contain CR or LF")
    #expect(try run("net", "mocks").command == "net mocks")
    #expect(try run("net", "unmock").args.isEmpty)
    #expect(try run("net", "unmock", "*/api/*").args == ["*/api/*"])
}

@Test func cookieScreenshotPdfViewportAndAskParse() throws {
    let cookieGet = try run("cookie", "get", "sid", "--domain", "example.com")
    #expect(cookieGet.command == "cookie get")
    #expect(cookieGet.args == ["sid"])
    #expect(cookieGet.options == ["domain": "example.com"])

    let shot = try run("screenshot", "#card", "--full-page", "--2x", "--format", "jpeg")
    #expect(shot.command == "screenshot")
    #expect(shot.args == ["#card"])
    #expect(shot.options == ["2x": "", "format": "jpeg", "full-page": ""])

    let pdf = try run("pdf", "out.pdf", "--format=A4", "--single-page")
    #expect(pdf.command == "pdf")
    #expect(pdf.args == ["out.pdf"])
    #expect(pdf.options == ["format": "A4", "single-page": ""])

    #expect(try run("viewport", "resize", "800", "600").command == "viewport resize")
    #expect(try run("viewport", "set", "800", "600").command == "viewport resize")
    #expect(try CommandRegistry.help(["net", "get"]).hasPrefix("usage: autoweb net show <id>"))
    #expect(try CommandRegistry.help(["viewport", "set"]).hasPrefix("usage: autoweb viewport resize"))
    let emu = try run("viewport", "emulate", "--color-scheme=dark", "--device=iphone")
    #expect(emu.command == "viewport emulate")
    #expect(emu.options == ["color-scheme": "dark", "device": "iphone"])

    let ask = try run("ask", "Sign in please", "#dashboard", "--text", "Welcome", "--url", "/home", "--timeout", "120")
    #expect(ask.command == "ask")
    #expect(ask.args == ["Sign in please", "#dashboard"])
    #expect(ask.options == ["text": "Welcome", "url": "/home"])
    #expect(ask.timeout == 120)
    #expect(error("ask") == "usage: autoweb ask <question> [target]")
}

@Test func cdpAndExtCommandsParse() throws {
    #expect(try run("cdp", "url").command == "cdp url")
    #expect(try run("-w", "a", "cdp", "targets").command == "cdp targets")

    let call = try run("cdp", "call", "Runtime.evaluate", #"{"expression":"1+1"}"#)
    #expect(call.command == "cdp call")
    #expect(call.args == ["Runtime.evaluate", #"{"expression":"1+1"}"#])
    #expect(try run("cdp", "call", "Page.reload").args == ["Page.reload"])
    #expect(error("cdp", "call") != nil)
    #expect(error("cdp", "call", "A.b", "{}", "extra") != nil)
    #expect(error("cdp", "url", "x") != nil)

    let load = try run("-p", "work", "ext", "load", "./my-ext")
    #expect(load.command == "ext load")
    #expect(load.args == ["./my-ext"])
    #expect(load.profile == "work")
    #expect(error("ext", "load") != nil)
    #expect(try run("ext", "list").command == "ext list")
    #expect(try run("ext", "remove", "my-ext").args == ["my-ext"])
    #expect(error("ext", "remove") != nil)
}

@Test func cdpCallParamsStayOutOfTheLog() throws {
    let request = Request(workspace: "w", command: "cdp call",
                          args: ["Runtime.evaluate", #"{"expression":"'hunter2'"}"#], options: [:])
    let line = CommandLog.line(request, ok: true, error: nil, at: Date(timeIntervalSince1970: 0), seconds: 0)
    #expect(line.contains("Runtime.evaluate"))
    #expect(!line.contains("hunter2"))
}

@Test func dashboardParses() throws {
    let open = try run("dashboard")
    #expect(open.command == "dashboard")
    #expect(open.args.isEmpty)
    #expect(open.options.isEmpty)

    #expect(try run("dashboard", "--hide").options == ["hide": ""])

    let export = try run("dashboard", "-o", "grid.png")
    #expect(export.command == "dashboard")
    #expect(export.out == "grid.png")
    #expect(export.options.isEmpty)

    #expect(error("dashboard", "extra") != nil)
    #expect(error("dashboard", "--full-page") != nil)
}

@Test func configCommandsParse() throws {
    let get = try run("-w", "ws1", "-p", "work", "config", "get", "images")
    #expect(get.command == "config get")
    #expect(get.args == ["images"])
    #expect(get.workspace == "ws1")
    #expect(get.profile == "work")

    let set = try run("config", "set", "--global", "images", "off")
    #expect(set.command == "config set")
    #expect(set.args == ["images", "off"])
    #expect(set.options == ["global": ""])

    let unset = try run("-p", "work", "config", "unset", "images")
    #expect(unset.command == "config unset")
    #expect(unset.profile == "work")
    #expect(unset.options.isEmpty)

    #expect(try run("config", "list").command == "config list")
    #expect(try run("config", "set", "proxy", "socks5://u@127.0.0.1:1080", "--secret-file", "pw").secretFile == "pw")

    #expect(error("config", "get") != nil)
    #expect(error("config", "set", "images") != nil)
    #expect(error("config", "list", "extra") != nil)
    #expect(error("config", "get", "images", "--global") != nil)
    expectError("-p", "work", "config", "set", "--global", "images", "on", contains: ["-p", "--global", "both"])
    expectError("config", "set", "images", "on", "--secret-file", "pw", contains: ["config set", "proxy"])
    #expect(error("config", "nope") != nil)
    #expect(try CommandRegistry.help(["config"]).contains("config set <key> <value>"))
}

@Test func clipboardCommandsParse() throws {
    let set = try run("-w", "ws1", "clipboard", "set", "agent-clip-123")
    #expect(set.command == "clipboard set")
    #expect(set.args == ["agent-clip-123"])
    #expect(set.workspace == "ws1")
    #expect(try run("clipboard", "get").command == "clipboard get")
    #expect(try run("clipboard", "set", "--", "--dashes").args == ["--dashes"])

    #expect(error("clipboard", "set") != nil)
    #expect(error("clipboard", "get", "extra") != nil)
    #expect(error("clipboard", "set", "a", "b") != nil)
    #expect(error("clipboard", "get", "--global") != nil)
}

@Test func clipboardTextStaysOutOfTheLog() throws {
    let request = Request(workspace: "w", command: "clipboard set", args: ["hunter2-clip"], options: [:])
    let line = CommandLog.line(request, ok: true, error: nil, at: Date(timeIntervalSince1970: 0), seconds: 0)
    #expect(line.contains("clipboard set"))
    #expect(!line.contains("hunter2-clip"))
}

@Test func adblockCommandsParse() throws {
    #expect(try run("-w", "ws1", "adblock", "status").command == "adblock status")
    #expect(try run("adblock", "update").command == "adblock update")
    #expect(error("adblock") == "adblock needs a command: status, update; run autoweb help adblock")
    #expect(error("adblock", "status", "extra") == "usage: autoweb adblock status")
    #expect(error("adblock", "on") == "unknown adblock command 'on'; adblock takes status, update")
}

@Test func geoCommandsParse() throws {
    let set = try run("geo", "set", "37.7749", "-122.4194", "--accuracy", "25")
    #expect(set.command == "geo set")
    #expect(set.args == ["37.7749", "-122.4194"])
    #expect(set.options == ["accuracy": "25"])
    #expect(try run("geo", "clear").command == "geo clear")
    #expect(try run("geo", "get").command == "geo get")
    #expect(error("geo", "set", "37.7") == "usage: autoweb geo set <lat> <lon>")
    #expect(error("geo", "clear", "--accuracy", "5") == "geo clear does not take --accuracy; run autoweb help geo clear")
}

@Test func geoCoordinatesStayOutOfTheLog() throws {
    let request = Request(workspace: "w", command: "geo set", args: ["51.50135", "-0.14189"], options: ["accuracy": "5"])
    let line = CommandLog.line(request, ok: true, error: nil, at: Date(timeIntervalSince1970: 0), seconds: 0)
    #expect(line.contains("geo set"))
    #expect(!line.contains("51.50135"))
    #expect(!line.contains("-0.14189"))
}

@Test func mediaCommandsParse() throws {
    let pattern = try run("media", "set", "pattern")
    #expect(pattern.command == "media set")
    #expect(pattern.args == ["pattern"])
    #expect(try run("media", "set", "clip.mp4", "--kind", "video").options == ["kind": "video"])
    #expect(try run("media", "clear").command == "media clear")
    #expect(try run("media", "get").command == "media get")
    expectError("media", "set", contains: ["usage:", "media set"])
    expectError("media", "set", "clip.mp4", "--kind", "screen", contains: ["--kind", "screen", "pattern", "video", "audio", "both"])
}

@Test func mediaStagedPathStaysOutOfTheLog() throws {
    let request = Request(workspace: "w", command: "media set", args: ["/tmp/clip.mp4"],
                          options: ["kind": "both", MediaFile.stagedOption: "/root/tmp/media-1/clip.mp4"])
    let line = CommandLog.line(request, ok: true, error: nil, at: Date(timeIntervalSince1970: 0), seconds: 0)
    #expect(line.contains("/tmp/clip.mp4"))
    #expect(line.contains("\"kind\":\"both\""))
    #expect(!line.contains("/root/tmp/media-1"))
}

@Test func videoCommandsParse() throws {
    let start = try run("video", "start", "demo.mp4")
    #expect(start.command == "video start")
    #expect(start.args == ["demo.mp4"])
    let out = try run("-w", "rec", "video", "start", "-o", "/tmp/x/demo.mp4")
    #expect(out.args.isEmpty)
    #expect(out.out == "/tmp/x/demo.mp4")
    let hidden = try run("video", "start", "--no-cursor", "--no-clicks")
    #expect(hidden.options == ["no-cursor": "", "no-clicks": ""])
    #expect(try run("video", "pause").command == "video pause")
    #expect(try run("video", "resume").command == "video resume")
    expectError("video", "pause", "--no-cursor", contains: ["does not take --no-cursor"])
    expectError("video", "resume", "file", contains: ["usage: autoweb video resume"])
    #expect(try run("video", "stop").command == "video stop")
    #expect(try run("video", "status").command == "video status")
    #expect(error("video", "start", "a.mp4", "b.mp4") == "usage: autoweb video start [file]")
    expectError("video", "record", contains: ["unknown video command", "start, pause, resume, stop, status"])
}

@Test func passkeyCommandsParse() throws {
    let list = try run("-p", "work", "passkey", "list", "--rp", "example.com")
    #expect(list.command == "passkey list")
    #expect(list.profile == "work")
    #expect(list.options == ["rp": "example.com"])
    let delete = try run("passkey", "delete", "AbCdEfGh12")
    #expect(delete.command == "passkey delete")
    #expect(delete.args == ["AbCdEfGh12"])
    #expect(error("passkey", "delete") == "usage: autoweb passkey delete <id>")
    #expect(error("passkey", "delete", "x", "--rp", "a.com") == "passkey delete does not take --rp; run autoweb help passkey delete")
}

@Test func installCommandsParse() throws {
    let cli = try run("install", "cli", "--dest", "/tmp/bin/autoweb", "--force")
    #expect(cli.command == "install cli")
    #expect(cli.options == ["dest": "/tmp/bin/autoweb", "force": ""])
    #expect(try run("install", "skill").args.isEmpty)
    for agent in ["claude", "codex", "antigravity", "all"] {
        #expect(try run("install", "skill", agent).args == [agent])
    }
    expectError("install", "skill", "cursor", contains: ["install skill", "cursor", "claude", "codex", "antigravity", "all"])
    expectError("install", "cli", "extra", contains: ["usage:", "install cli"])
    expectError("install", contains: ["install", "cli", "skill", "help install"])
}

@Test func updateCommandsParse() throws {
    #expect(try run("update", "check").command == "update check")
    #expect(try run("update", "install").command == "update install")
    #expect(error("update") == "update needs a command: check, install; run autoweb help update")
    #expect(error("update", "check", "--force") == "update check does not take --force; run autoweb help update check")
}

@Test func commandRegistryStructuralInvariants() throws {
    let overview = CommandRegistry.overview()
    let globalOptions = Set(CommandRegistry.globalOptions)
    let commandOptions = Set(OptionKey.allCases).subtracting(globalOptions)

    // Every registered noun appears in overview, has a non-empty summary, and lists all its commands.
    for noun in CommandRegistry.nouns {
        #expect(overview.contains("  \(noun) "), "overview missing noun \(noun)")
        let topicHelp = try CommandRegistry.help([noun])
        let firstLine = topicHelp.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
        let prefix = "autoweb \(noun): "
        #expect(firstLine.hasPrefix(prefix), "unexpected topic header for \(noun): \(firstLine)")
        let summary = firstLine.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        #expect(!summary.isEmpty, "missing group summary for \(noun)")
        for spec in CommandRegistry.commands where spec.name.hasPrefix("\(noun) ") {
            #expect(topicHelp.contains(spec.name), "topic help for \(noun) missing \(spec.name)")
        }
    }

    // Every registered command has valid metadata, help text, and only non-global command options.
    var referencedOptions: Set<OptionKey> = []
    for spec in CommandRegistry.commands {
        #expect(!spec.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "empty summary on \(spec.name)")
        #expect(spec.minArgs >= 0 && spec.minArgs <= (spec.maxArgs ?? Int.max), "invalid arg range on \(spec.name)")
        let words = spec.name.split(separator: " ").map(String.init)
        let cmdHelp = try CommandRegistry.help(words)
        #expect(cmdHelp.contains(spec.name), "command help missing name for \(spec.name)")
        for opt in spec.options {
            #expect(commandOptions.contains(opt), "command \(spec.name) references non-command option --\(opt.rawValue)")
            referencedOptions.insert(opt)
        }
    }

    // Every declared command option has a non-empty summary and is used by at least one command.
    for opt in commandOptions {
        #expect(!opt.spec.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "empty summary on --\(opt.rawValue)")
        #expect(referencedOptions.contains(opt), "OptionKey --\(opt.rawValue) is not used by any command")
    }

    // Spot checks for key command options in topic help.
    #expect(try CommandRegistry.help(["geo", "set"]).contains("--accuracy <meters>"))
    #expect(try CommandRegistry.help(["install", "skill"]).contains("--dest <path>"))
    #expect(try CommandRegistry.help(["passkey", "list"]).contains("--rp <rp-id>"))
    #expect(try CommandRegistry.help(["serve", "install"]).contains("--service <name>"))
}

@Test func serveCommandsParse() throws {
    let start = try run("serve", "start", "--port", "19415", "--token", "abc", "--allow-user", "gavin@example.com")
    #expect(start.command == "serve start")
    #expect(start.options == ["port": "19415", "token": "abc", "allow-user": "gavin@example.com"])
    let install = try run("serve", "install", "--service", "svc:autoweb", "--port", "19415")
    #expect(install.command == "serve install")
    #expect(install.options == ["service": "svc:autoweb", "port": "19415"])
    #expect(try run("serve", "uninstall").command == "serve uninstall")
    #expect(try run("serve", "status").command == "serve status")
    #expect(error("serve") == "serve needs a command: start, install, uninstall, status; run autoweb help serve")
}
