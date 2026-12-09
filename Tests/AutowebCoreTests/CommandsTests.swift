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

private func error(_ argv: String...) -> String? {
    do {
        _ = try CLIParser.parse(argv)
        return nil
    } catch {
        return "\(error)"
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
    #expect(error("--bogus-flag") == "unknown option --bogus-flag; run autoweb help. Text that starts with dashes goes after --: autoweb type -- --bogus-flag")
    #expect(error("goto", "x", "--sumbit")?.hasPrefix("unknown option --sumbit;") == true)
    #expect(error("-z", "back") == "unknown option -z; run autoweb help")
}

@Test func knownOptionOnTheWrongCommandFails() {
    #expect(error("click", "e3", "--submit") == "click does not take --submit; run autoweb help click")
    #expect(error("goto", "x", "--secret-file", "f") == "goto does not take --secret-file; run autoweb help goto")
}

@Test func unknownCommandsFailWithoutGuessing() {
    #expect(error("nonexistent-verb") == "unknown command 'nonexistent-verb'; run autoweb help")
    #expect(error("gotoo", "x") == "unknown command 'gotoo'; run autoweb help")
    #expect(error("tab") == "tab needs a command: list, new, select, close; run autoweb help tab")
    #expect(error("tab", "neww") == "unknown tab command 'neww'; tab takes list, new, select, close")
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
    #expect(error("fill", "e3", "text", "--secret-cmd", "x") == "use: autoweb fill <target> --secret-cmd CMD | --secret-file PATH (no text)")
    #expect(error("fill", "e3", "--secret-cmd", "x", "--secret-file", "y") == "use --secret-cmd or --secret-file, not both")
    #expect(error("fill", "e3") == "usage: autoweb fill <target> <text>")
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
