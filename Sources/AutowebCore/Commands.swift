import Foundation

/// The CLI's grammar: every command, every option, and the help built from them.
///
/// Command names. A flat verb is one word (`goto`). A noun-verb command is its words joined by single spaces, and that
/// joined string is exactly what `Request.command` carries: `tab new`, `ws close-all`, `profile proxy set`. The app
/// switches on these strings, so they never change once released.
///
/// Strictness. An unknown command, an unknown option, or an option passed to a command that does not read it fails with
/// a pointer to help. Nothing is guessed: a near spelling (`key` for `keyup`) misleads an agent more than an error, and
/// a dropped option (`fill e3 x --sumbit`) reports success without doing what was asked.

public struct OptionSpec: Sendable {
    public let name: String
    public let short: String?
    /// The value's placeholder in help; nil for a flag.
    public let value: String?
    public let summary: String

    init(_ name: String, short: String? = nil, value: String? = nil, _ summary: String) {
        (self.name, self.short, self.value, self.summary) = (name, short, value, summary)
    }

    var usage: String {
        let long = "--\(name)" + (value.map { " <\($0)>" } ?? "")
        return short.map { "\($0), \(long)" } ?? long
    }
}

public struct CommandSpec: Sendable {
    /// The canonical name, as sent in `Request.command`.
    public let name: String
    public let arguments: String
    public let summary: String
    public let minArgs: Int
    /// nil for any number.
    public let maxArgs: Int?
    /// Options beyond the global ones.
    public let options: [String]

    /// A command that takes no arguments.
    init(_ name: String, _ summary: String, options: [String] = []) {
        self.init(name, "", summary, options: options)
    }

    init(_ name: String, _ arguments: String, _ summary: String, args: ClosedRange<Int>? = nil, atLeast: Int? = nil, options: [String] = []) {
        self.name = name
        self.arguments = arguments
        self.summary = summary
        self.minArgs = atLeast ?? args?.lowerBound ?? 0
        self.maxArgs = atLeast == nil ? (args?.upperBound ?? 0) : nil
        self.options = options
    }

    public var usage: String { arguments.isEmpty ? name : "\(name) \(arguments)" }
}

public enum CommandRegistry {
    public static let globalOptions: [OptionSpec] = [
        OptionSpec("workspace", short: "-w", value: "name", "the agent's set of tabs (default $AUTOWEB_WORKSPACE, else \"default\")"),
        OptionSpec("profile", short: "-p", value: "name", "a named profile whose logins persist (default: a fresh one that keeps nothing)"),
        OptionSpec("out", short: "-o", value: "path", "write the answer to a file instead of stdout; the CLI writes it, not the app"),
        OptionSpec("raw", "print only the answer; notes and events go to stderr"),
        OptionSpec("json", "print the reply as one JSON object: ok, error, then each section by name"),
        OptionSpec("instant", "act at once instead of at human speed"),
        OptionSpec("timeout", value: "seconds", "how long to wait for the app's answer"),
        OptionSpec("help", short: "-h", "show help for the command"),
    ]

    public static let commandOptions: [OptionSpec] = [
        OptionSpec("secret-cmd", value: "cmd", "read the secret from the first line a shell command prints (60 s limit)"),
        OptionSpec("secret-file", value: "path", "read the secret from the first line of a file (4 KB limit)"),
        OptionSpec("header", value: "Name: Value", "send an extra HTTP header (repeatable)"),
        OptionSpec("basic-auth", value: "user[:pass]", "HTTP Basic authentication credentials; --secret-cmd or --secret-file for password"),
        OptionSpec("all", "include the full page instead of only the main article"),
        OptionSpec("submit", "press Enter afterwards"),
        OptionSpec("force", "act even when another element covers the target or it is disabled"),
        OptionSpec("diff", "show only what changed since the last snapshot"),
        OptionSpec("max-results", value: "n", "show at most n matches or entries"),
        OptionSpec("full-page", "capture the whole page, not just the viewport"),
        OptionSpec("text", value: "text", "wait until the page shows this text"),
        OptionSpec("url", value: "text", "wait until the URL contains this text"),
        OptionSpec("gone", "wait until the target disappears"),
        OptionSpec("enabled", "wait until the target is visible and enabled"),
        OptionSpec("load", "wait until the page finishes loading"),
        OptionSpec("filter", value: "text", "only requests whose URL contains this text"),
        OptionSpec("domain", value: "domain", "only this domain and its subdomains"),
        OptionSpec("path", value: "path", "the cookie path"),
        OptionSpec("expires", value: "unix-seconds", "when the cookie expires (default: end of session)"),
        OptionSpec("http-only", "hide the cookie from page scripts"),
        OptionSpec("secure", "send the cookie over HTTPS only"),
        OptionSpec("same-site", value: "Strict|Lax|None", "the cookie's SameSite policy"),
        OptionSpec("clear", "clear recorded entries after listing"),
        OptionSpec("type", value: "type", "only requests of this resource type (e.g. fetch, xhr, document, script)"),
        OptionSpec("req-headers", "show only request headers"),
        OptionSpec("req-body", "show only the request body"),
        OptionSpec("res-headers", "show only response headers"),
        OptionSpec("res-body", "show only the response body"),
        OptionSpec("status", value: "code", "HTTP status code for the mocked response"),
        OptionSpec("body", value: "text", "response body for the mocked response"),
        OptionSpec("content-type", value: "mime", "Content-Type header for the mocked response"),
        OptionSpec("remove-header", value: "name", "remove a response header (repeatable)"),
        OptionSpec("2x", "capture at 2x scale"),
        OptionSpec("format", value: "format", "output format (screenshot: png|jpeg; pdf: A4|Letter|Legal)"),
        OptionSpec("single-page", "fit the page onto a single PDF page"),
        OptionSpec("color-scheme", value: "mode", "emulate prefers-color-scheme: dark, light, or auto"),
        OptionSpec("device", value: "preset", "emulate a device preset: iphone or off"),
        OptionSpec("hide", "close the Dashboard"),
        OptionSpec("global", "act on the global settings instead of the workspace's or profile's"),
        OptionSpec("accuracy", value: "meters", "how far the reported position may be off (default 10)"),
        OptionSpec("kind", value: "kind", "which fake tracks to give: pattern, video, audio or both"),
        OptionSpec("rp", value: "rp-id", "only passkeys for this site, such as example.com"),
        OptionSpec("dest", value: "path", "install to this path instead of the usual place"),
        OptionSpec("port", value: "port", "loopback TCP port for the remote bridge (default \(RemoteBridge.defaultPort))"),
        OptionSpec("service", value: "name", "Tailscale service name to advertise (default \(RemoteBridge.defaultService))"),
        OptionSpec("token", value: "token", "optional bearer token required for remote execution"),
        OptionSpec("allow-user", value: "logins", "comma-separated Tailscale-User-Login values allowed to execute commands"),
    ]

    static let secretOptions = ["secret-cmd", "secret-file"]

    public static let commands: [CommandSpec] = [
        CommandSpec("open", "[url]", "start the workspace, with -p to reuse a named profile's logins", args: 0...1,
                    options: ["header", "basic-auth"] + secretOptions),
        CommandSpec("goto", "<url>", "load a URL in the current tab", args: 1...1,
                    options: ["header", "basic-auth"] + secretOptions),
        CommandSpec("back", "go back in the tab's history"),
        CommandSpec("forward", "go forward in the tab's history"),
        CommandSpec("reload", "reload the current page"),
        CommandSpec("history", "the tab's back-forward list", options: ["max-results"]),
        CommandSpec("snapshot", "[target]", "the page (or one element) as a tree with [ref=eN] handles", args: 0...1, options: ["diff"]),
        CommandSpec("find", "<text>", "snapshot lines containing text, with the lines around them", args: 1...1, options: ["max-results"]),
        CommandSpec("markdown", "[target]", "the page's readable text as markdown", args: 0...1, options: ["all"]),
        CommandSpec("eval", "<script> [target]", "run JavaScript in the page (or on a target element) and print the result (alias: js)", args: 1...2),
        CommandSpec("click", "<target>", "click an element", args: 1...1, options: ["force"]),
        CommandSpec("check", "<target>", "check a checkbox or radio button", args: 1...1, options: ["force"]),
        CommandSpec("uncheck", "<target>", "uncheck a checkbox", args: 1...1, options: ["force"]),
        CommandSpec("hover", "<target>", "move the pointer over an element", args: 1...1, options: ["force"]),
        CommandSpec("drag", "<from> <to>", "drag one element onto another", args: 2...2, options: ["force"]),
        CommandSpec("fill", "<target> <text>", "replace a field's text; --secret-cmd or --secret-file instead of text",
                    args: 2...2, options: ["submit", "force"] + secretOptions),
        CommandSpec("select", "<target> <value>...", "choose options in a <select>", atLeast: 2, options: ["force"]),
        CommandSpec("type", "<text>", "type text into the focused element", args: 1...1, options: ["submit"]),
        CommandSpec("press", "<key>", "press a key or chord, such as Enter or Meta+a", args: 1...1),
        CommandSpec("scroll", "<target> | <dx> <dy>", "scroll an element into view, or the page by pixels", args: 1...2),
        CommandSpec("highlight", "<target>", "outline an element so a person can see it", args: 1...1),
        CommandSpec("wait", "[target | ms]", "wait for an element, a pause, or --text, --url, --gone, --enabled, --load", args: 0...1,
                    options: ["text", "url", "gone", "enabled", "load"]),
        CommandSpec("upload", "<target> <file>...", "set files on a file input", atLeast: 2),
        CommandSpec("download", "<target>", "click a link and save what it downloads (-o names the file)", args: 1...1),
        CommandSpec("screenshot", "[target]", "save a PNG or JPEG of the page or one element (-o names the file)", args: 0...1,
                    options: ["full-page", "2x", "format"]),
        CommandSpec("pdf", "[file]", "save the page as PDF (-o or file names the file)", args: 0...1,
                    options: ["format", "single-page"]),
        CommandSpec("ask", "<question> [target]", "ask the person at the browser and wait for Done or a condition", args: 1...2,
                    options: ["text", "url"]),
        CommandSpec("show", "show the workspace's window without taking focus"),
        CommandSpec("dashboard", "show every tab as a thumbnail grid, --hide to close it, or -o to save the grid as a PNG",
                    options: ["hide"]),
        CommandSpec("close", "close the workspace and its tabs"),
        CommandSpec("quit", "quit Autoweb"),
        CommandSpec("version", "print the CLI's and the running app's versions"),
        CommandSpec("help", "[command]", "show help", args: 0...3),

        CommandSpec("mouse move", "<x> <y>", "move the pointer to viewport coordinates", args: 2...2),
        CommandSpec("mouse down", "[button]", "press a mouse button (left, right, middle)", args: 0...1),
        CommandSpec("mouse up", "[button]", "release a mouse button", args: 0...1),
        CommandSpec("mouse click", "<x> <y>", "click at viewport coordinates", args: 2...2),
        CommandSpec("mouse wheel", "<dx> <dy>", "scroll the wheel by pixels", args: 2...2),
        CommandSpec("key down", "<key>", "hold a key down", args: 1...1),
        CommandSpec("key up", "<key>", "release a key", args: 1...1),
        CommandSpec("key press", "<key>", "press and release a key", args: 1...1),
        CommandSpec("tab list", "the workspace's tabs"),
        CommandSpec("tab new", "[url]", "open a tab", args: 0...1),
        CommandSpec("tab select", "<index>", "switch to a tab", args: 1...1),
        CommandSpec("tab close", "[index]", "close a tab (default: the current one)", args: 0...1),
        CommandSpec("ws list", "the open workspaces"),
        CommandSpec("ws close", "<name>", "close a workspace", args: 1...1),
        CommandSpec("ws close-all", "close every workspace"),
        CommandSpec("profile list", "the named profiles"),
        CommandSpec("profile delete", "<name>", "delete a named profile and its data", args: 1...1),
        CommandSpec("profile proxy set", "<name> <url>", "route a profile through socks5://, http:// or https://host:port",
                    args: 2...2, options: secretOptions),
        CommandSpec("profile proxy unset", "<name>", "remove a profile's proxy", args: 1...1),
        CommandSpec("cdp url", "the local DevTools endpoint for Playwright's connectOverCDP"),
        CommandSpec("cdp targets", "the DevTools targets of the workspace's tabs (every workspace's when it is not open)"),
        CommandSpec("cdp call", "<method> [params-json]", "send one DevTools method to the current tab and print its result", args: 1...2),
        CommandSpec("ext list", "the installed unpacked extensions"),
        CommandSpec("ext load", "<path>", "install an unpacked extension; Chrome loads it into every persistent profile from the next launch", args: 1...1),
        CommandSpec("ext remove", "<id>", "uninstall an extension; gone after a restart", args: 1...1),
        CommandSpec("net list", "the tab's network requests", options: ["filter", "type", "clear", "max-results"]),
        CommandSpec("net show", "<id>", "one request with headers and body", args: 1...1,
                    options: ["req-headers", "req-body", "res-headers", "res-body"]),
        CommandSpec("net get", "<id>", "one request with headers and body (alias for net show)", args: 1...1,
                    options: ["req-headers", "req-body", "res-headers", "res-body"]),
        CommandSpec("net clear", "forget the recorded requests"),
        CommandSpec("net mock", "<pattern>", "intercept and mock matching network requests", args: 1...1,
                    options: ["status", "body", "content-type", "header", "remove-header"]),
        CommandSpec("net mocks", "list active network mocks"),
        CommandSpec("net unmock", "[pattern]", "remove a network mock, or all mocks", args: 0...1),
        CommandSpec("console list", "[level]", "the tab's console messages (level: log, info, warning, error, debug)", args: 0...1,
                    options: ["clear", "max-results"]),
        CommandSpec("console clear", "forget the recorded console messages"),
        CommandSpec("cookie list", "the profile's cookies", options: ["domain"]),
        CommandSpec("cookie get", "<name>", "get one cookie by name", args: 1...1, options: ["domain"]),
        CommandSpec("cookie set", "<name> <value>", "set a cookie", args: 2...2,
                    options: ["domain", "path", "expires", "http-only", "secure", "same-site"]),
        CommandSpec("cookie delete", "<name>", "delete a cookie", args: 1...1, options: ["domain", "path"]),
        CommandSpec("cookie clear", "delete cookies", options: ["domain"]),
        CommandSpec("state save", "[file]", "save cookies and localStorage as Playwright storage state", args: 0...1),
        CommandSpec("state load", "<file>", "load Playwright storage state", args: 1...1),
        CommandSpec("dialog accept", "[text]", "accept the open dialog, answering a prompt with text", args: 0...1),
        CommandSpec("dialog dismiss", "dismiss the open dialog"),
        CommandSpec("dialog status", "describe the open dialog, if any"),
        CommandSpec("viewport get", "the tab's viewport size and emulation"),
        CommandSpec("viewport resize", "<width> <height>", "resize the tab's viewport", args: 2...2),
        CommandSpec("viewport set", "<width> <height>", "resize the tab's viewport (alias for viewport resize)", args: 2...2),
        CommandSpec("viewport emulate", "emulate a color scheme or device", options: ["color-scheme", "device"]),
        CommandSpec("config get", "<key>", "a setting's value and where it comes from (workspace, profile, global or default)",
                    args: 1...1),
        CommandSpec("config set", "<key> <value>", "set a setting for the workspace (-w), a profile (-p) or --global",
                    args: 2...2, options: ["global"] + secretOptions),
        CommandSpec("config unset", "<key>", "remove a setting from the workspace (-w), a profile (-p) or --global",
                    args: 1...1, options: ["global"]),
        CommandSpec("config list", "every setting's value and where it comes from"),
        CommandSpec("clipboard get", "the workspace's own clipboard; the Mac's clipboard is never read"),
        CommandSpec("clipboard set", "<text>", "put text on the workspace's own clipboard; the Mac's clipboard is never changed",
                    args: 1...1),
        CommandSpec("adblock status", "whether ad blocking is on for the workspace, the rule counts, and what the tab blocked"),
        CommandSpec("adblock update", "download EasyList and EasyPrivacy; the built-in list stays when offline"),
        CommandSpec("geo set", "<lat> <lon>", "report this position to the workspace's pages", args: 2...2, options: ["accuracy"]),
        CommandSpec("geo clear", "stop faking the position"),
        CommandSpec("geo get", "the position the workspace's pages see"),
        CommandSpec("media set", "<pattern | file>", "give pages a fake camera and microphone: a test pattern or a video or audio file",
                    args: 1...1, options: ["kind"]),
        CommandSpec("media clear", "remove the fake camera and microphone"),
        CommandSpec("media get", "the fake camera and microphone the workspace's pages see"),
        CommandSpec("video start", "[file]", "record the current tab to an MP4 (-o or file names it)", args: 0...1),
        CommandSpec("video stop", "finish the recording and print its path, length and size"),
        CommandSpec("video status", "whether the workspace records, and to which file"),
        CommandSpec("passkey list", "stored passkeys (the workspace's profile, -p's, or all); never the private keys",
                    options: ["rp"]),
        CommandSpec("passkey delete", "<id>", "delete a passkey by ID or a prefix of 8 or more characters", args: 1...1),
        CommandSpec("install cli", "link the autoweb command into /usr/local/bin (or --dest)", options: ["force", "dest"]),
        CommandSpec("install skill", "[agent]", "write the agent skill for claude, codex, antigravity or all (default all)", args: 0...1,
                    options: ["force", "dest"]),
        CommandSpec("update check", "ask GitHub whether a newer release exists"),
        CommandSpec("update install", "download the newer release's disk image and check its SHA-256"),
        CommandSpec("serve start", "run the loopback HTTP bridge for remote VMs over Tailscale", options: ["port", "token", "allow-user"]),
        CommandSpec("serve install", "install the LaunchAgent and expose the bridge via Tailscale Serve (svc:autoweb)", options: ["port", "service", "token", "allow-user"]),
        CommandSpec("serve uninstall", "unload the LaunchAgent and clear the Tailscale Serve service", options: ["port", "service"]),
        CommandSpec("serve status", "check the local bridge and Tailscale Serve service status", options: ["port", "service"]),
    ]

    static let aliases = ["js": "eval"]
    static let groupSummaries: [String: String] = [
        "mouse": "pointer actions at viewport coordinates",
        "key": "low-level keyboard actions",
        "tab": "the workspace's tabs",
        "ws": "workspaces",
        "profile": "named profiles: logins and storage that persist",
        "profile proxy": "a named profile's proxy",
        "cdp": "Chrome DevTools Protocol access",
        "ext": "Chrome extensions",
        "net": "recorded network requests",
        "console": "recorded console messages",
        "cookie": "the profile's cookies",
        "state": "Playwright storage state",
        "dialog": "JavaScript dialogs",
        "viewport": "the tab's viewport",
        "config": "settings: workspace > profile > global > default",
        "clipboard": "the workspace's own clipboard, apart from the Mac's",
        "adblock": "per-workspace ad and tracker blocking (config set adblock on)",
        "geo": "a fake geolocation for the workspace",
        "media": "a fake camera and microphone for the workspace",
        "video": "demo video recording of a tab",
        "passkey": "passkeys of named profiles",
        "install": "the CLI on PATH and the agent skill files",
        "update": "new releases from GitHub",
        "serve": "expose Autoweb to remote VMs over Tailscale",
    ]

    static let byName = Dictionary(uniqueKeysWithValues: commands.map { ($0.name, $0) })
    static let optionsByName = Dictionary(uniqueKeysWithValues: (globalOptions + commandOptions).map { ($0.name, $0) })
    static let optionsByShort = Dictionary(uniqueKeysWithValues: globalOptions.compactMap { o in o.short.map { ($0, o) } })

    public static var flatVerbs: [String] { commands.map(\.name).filter { !$0.contains(" ") } }
    /// Top-level nouns, in registry order.
    public static var nouns: [String] {
        var seen: [String] = []
        for spec in commands where spec.name.contains(" ") {
            let noun = String(spec.name.prefix { $0 != " " })
            if !seen.contains(noun) { seen.append(noun) }
        }
        return seen
    }

    /// The words after `group` that continue a command name: `tab` gives list, new, select, close.
    static func verbs(of group: String) -> [String] {
        var seen: [String] = []
        for spec in commands where spec.name.hasPrefix(group + " ") {
            let verb = String(spec.name.dropFirst(group.count + 1).prefix { $0 != " " })
            if !seen.contains(verb) { seen.append(verb) }
        }
        return seen
    }

    static func isGroup(_ words: String) -> Bool { !verbs(of: words).isEmpty }

    /// The command named by the leading words, and how many words it used.
    static func resolve(_ words: [String]) throws -> (spec: CommandSpec, used: Int) {
        guard let first = words.first else { throw Failure("missing command; run autoweb help") }
        var name = aliases[first] ?? first
        var used = 1
        while true {
            if let spec = byName[name] { return (spec, used) }
            guard isGroup(name) else {
                if used == 1 { throw unknownCommand(first) }
                let group = words.prefix(used - 1).joined(separator: " ")
                throw Failure("unknown \(group) command '\(words[used - 1])'; \(group) takes \(verbs(of: group).joined(separator: ", "))")
            }
            guard used < words.count else {
                throw Failure("\(name) needs a command: \(verbs(of: name).joined(separator: ", ")); run autoweb help \(name)")
            }
            name += " " + words[used]
            used += 1
        }
    }

    public static func unknownCommand(_ name: String) -> Failure { Failure("unknown command '\(name)'; run autoweb help") }

    /// The whole usage: global options, flat verbs and noun groups.
    public static func overview() -> String {
        func rows(_ pairs: [(String, String)]) -> [String] {
            let width = (pairs.map(\.0.count).max() ?? 0) + 2
            return pairs.map { "  " + $0.0.padding(toLength: width, withPad: " ", startingAt: 0) + $0.1 }
        }
        var lines = [
            "autoweb \(Autoweb.version): drive Autoweb's Chromium browser from the shell. The app never takes focus.",
            "",
            "usage: autoweb [options] <command> [args]",
            "       autoweb [options] <noun> <verb> [args]",
            "",
            "Targets: a snapshot ref (e12), role=button[name=\"Save\"], text=Save, or CSS.",
            "",
            "Options:",
        ]
        lines += rows(globalOptions.map { ($0.usage, $0.summary) })
        lines += ["", "Commands:"]
        lines += rows(commands.filter { !$0.name.contains(" ") }.map { ($0.usage, $0.summary) })
        lines += ["", "Groups (autoweb help <noun> lists the verbs):"]
        lines += rows(nouns.map { ("\($0) " + verbs(of: $0).joined(separator: "|"), groupSummaries[$0] ?? "") })
        lines += [
            "",
            "`--` ends options, so text that starts with dashes can follow: autoweb type -- --verbose",
            "Environment: AUTOWEB_ROOT=DIR runs a separate instance that keeps everything in DIR; AUTOWEB_APP points at Autoweb.app; AUTOWEB_INSTANT=1 acts as --instant",
        ]
        return lines.joined(separator: "\n")
    }

    /// Help for a command (`goto`, `tab new`) or a group (`profile`, `profile proxy`).
    public static func help(_ topic: [String]) throws -> String {
        guard !topic.isEmpty else { return overview() }
        let name = ([aliases[topic[0]] ?? topic[0]] + topic.dropFirst()).joined(separator: " ")
        if let spec = byName[name] {
            var lines = ["usage: autoweb \(spec.usage)", "  \(spec.summary)"]
            if !spec.options.isEmpty {
                lines += ["", "Options:"] + spec.options.compactMap { optionsByName[$0] }.map { "  \($0.usage)  \($0.summary)" }
            }
            lines += ["", "Global options (-w, -p, -o, --raw, --json, --instant, --timeout): autoweb help"]
            return lines.joined(separator: "\n")
        }
        if isGroup(name) {
            let specs = commands.filter { $0.name.hasPrefix(name + " ") }
            let width = (specs.map(\.usage.count).max() ?? 0) + 2
            return (["autoweb \(name): \(groupSummaries[name] ?? "")", ""]
                + specs.map { "  " + $0.usage.padding(toLength: width, withPad: " ", startingAt: 0) + $0.summary }
                + ["", "autoweb help \(name) <verb> shows one command's options."]).joined(separator: "\n")
        }
        _ = try resolve(topic)  // throws the same error a mistyped command would
        throw unknownCommand(topic[0])
    }
}

/// A parsed command line, ready to become a `Request`.
public struct Invocation: Equatable, Sendable {
    public var command: String
    public var args: [String]
    /// Command-specific options, flags as "".
    public var options: [String: String]
    public var workspace: String?
    public var profile: String?
    public var out: String?
    public var raw = false
    public var json = false
    public var instant = false
    public var timeout: Int?
    public var secretCommand: String?
    public var secretFile: String?

    public init(command: String, args: [String] = [], options: [String: String] = [:]) {
        (self.command, self.args, self.options) = (command, args, options)
    }

    /// The request the app receives. Output shape (`--raw`, `--json`, `-o`) stays in the CLI; `--instant` changes how
    /// the app acts, so it travels.
    public func request(defaultWorkspace: String) -> Request {
        var options = self.options
        if instant { options["instant"] = "" }
        return Request(workspace: workspace ?? defaultWorkspace, profile: profile, command: command, args: args, options: options, timeout: timeout)
    }
}

public enum ParsedInvocation: Equatable, Sendable {
    /// Help on these topic words; empty for the overview.
    case help([String])
    case run(Invocation)
}

public enum CLIParser {
    /// Decodes `Request.options["headers"]` (a JSON array of `"Name: Value"` strings).
    public static func decodeHeaders(_ raw: String?) -> [String] {
        decodeStringList(raw)
    }

    /// Decodes `Request.options["remove-headers"]` (a JSON array of header names).
    public static func decodeRemoveHeaders(_ raw: String?) -> [String] {
        decodeStringList(raw)
    }

    private static func decodeStringList(_ raw: String?) -> [String] {
        guard let raw, !raw.isEmpty, let data = raw.data(using: .utf8),
              let values = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return values
    }

    static func validateHeader(_ raw: String) throws -> String {
        // Inspect UTF-8 bytes so Swift's combined CRLF grapheme cluster ("\r\n") cannot slip past a Character check.
        guard !raw.utf8.contains(UInt8(ascii: "\r")), !raw.utf8.contains(UInt8(ascii: "\n")) else {
            throw Failure("--header must not contain CR or LF")
        }
        guard let colon = raw.firstIndex(of: ":") else {
            throw Failure("--header must be 'Name: Value'")
        }
        let name = raw[..<colon].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !name.contains(where: \.isWhitespace) else {
            throw Failure("--header name must be non-empty and contain no spaces")
        }
        return raw
    }

    static func validateRemoveHeader(_ raw: String) throws -> String {
        guard !raw.utf8.contains(UInt8(ascii: "\r")), !raw.utf8.contains(UInt8(ascii: "\n")) else {
            throw Failure("--remove-header must not contain CR or LF")
        }
        let name = raw.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !name.contains(where: \.isWhitespace), !name.contains(":") else {
            throw Failure("--remove-header must be a header name without spaces or colons")
        }
        return name
    }

    public static func parse(_ argv: [String]) throws -> ParsedInvocation {
        var positional: [String] = []
        var given: [String: String] = [:]
        var headers: [String] = []
        var removeHeaders: [String] = []
        var input = argv[...]
        while let arg = input.popFirst() {
            if arg == "--" {
                positional += input
                break
            }
            if let option = CommandRegistry.optionsByShort[arg] {
                if option.value == nil {
                    given[option.name] = ""
                } else {
                    guard let value = input.popFirst() else { throw Failure("\(arg) needs a value") }
                    given[option.name] = value
                }
            } else if arg.hasPrefix("--") {
                let parts = arg.dropFirst(2).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                guard let option = CommandRegistry.optionsByName[parts[0]] else {
                    throw Failure("unknown option --\(parts[0]); run autoweb help. Text that starts with dashes goes after --: autoweb type -- --\(parts[0])")
                }
                if option.value == nil {
                    guard parts.count == 1 else { throw Failure("--\(option.name) takes no value") }
                    given[option.name] = ""
                } else {
                    let value: String
                    if parts.count == 2 {
                        value = parts[1]
                    } else {
                        guard let next = input.popFirst() else { throw Failure("--\(option.name) needs a value") }
                        value = next
                    }
                    if option.name == "header" {
                        headers.append(value)
                        given["header"] = ""
                    } else if option.name == "remove-header" {
                        removeHeaders.append(value)
                        given["remove-header"] = ""
                    } else {
                        given[option.name] = value
                    }
                }
            } else if arg.count > 1, arg.hasPrefix("-"), Double(arg) == nil {
                throw Failure("unknown option \(arg); run autoweb help")
            } else {
                positional.append(arg)
            }
        }

        if positional.first == "help" { return .help(Array(positional.dropFirst())) }
        guard !positional.isEmpty else { return .help([]) }
        if given["help"] != nil {
            let words = (try? CommandRegistry.resolve(positional)).map { $0.spec.name.split(separator: " ").map(String.init) } ?? positional
            return .help(words)
        }

        let (spec, used) = try CommandRegistry.resolve(positional)
        var invocation = Invocation(command: spec.name, args: Array(positional.dropFirst(used)))
        let globals = Set(CommandRegistry.globalOptions.map(\.name))
        for (name, value) in given.sorted(by: { $0.key < $1.key }) {
            switch name {
            case "workspace": invocation.workspace = value
            case "profile": invocation.profile = value
            case "out": invocation.out = value
            case "raw": invocation.raw = true
            case "json": invocation.json = true
            case "instant": invocation.instant = true
            case "timeout":
                guard let seconds = Int(value), seconds > 0 else { throw Failure("--timeout must be a whole number of seconds above 0") }
                invocation.timeout = seconds
            default:
                guard !globals.contains(name), spec.options.contains(name) else {
                    throw Failure("\(spec.name) does not take --\(name); run autoweb help \(spec.name)")
                }
                switch name {
                case "secret-cmd": invocation.secretCommand = value
                case "secret-file": invocation.secretFile = value
                case "header":
                    let validated = try headers.map(validateHeader)
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = .withoutEscapingSlashes
                    if let data = try? encoder.encode(validated) {
                        invocation.options["headers"] = String(decoding: data, as: UTF8.self)
                    }
                case "remove-header":
                    let validated = try removeHeaders.map(validateRemoveHeader)
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = .withoutEscapingSlashes
                    if let data = try? encoder.encode(validated) {
                        invocation.options["remove-headers"] = String(decoding: data, as: UTF8.self)
                    }
                default: invocation.options[name] = value
                }
            }
        }
        if invocation.raw && invocation.json { throw Failure("use --raw or --json, not both") }
        if invocation.secretCommand != nil && invocation.secretFile != nil { throw Failure("use --secret-cmd or --secret-file, not both") }

        let hasSecret = invocation.secretCommand != nil || invocation.secretFile != nil
        if spec.name == "open" || spec.name == "goto" {
            if let rawAuth = invocation.options.removeValue(forKey: "basic-auth") {
                guard !rawAuth.utf8.contains(UInt8(ascii: "\r")), !rawAuth.utf8.contains(UInt8(ascii: "\n")) else {
                    throw Failure("--basic-auth cannot contain CR or LF")
                }
                if let colon = rawAuth.firstIndex(of: ":") {
                    let user = String(rawAuth[..<colon])
                    let password = String(rawAuth[rawAuth.index(after: colon)...])
                    guard !user.isEmpty else { throw Failure("--basic-auth username cannot be empty") }
                    guard !hasSecret else {
                        throw Failure("--basic-auth has a password and --secret-cmd/--secret-file gives another; use one")
                    }
                    guard !password.isEmpty else { throw Failure("--basic-auth password cannot be empty") }
                    invocation.options["basic-auth-user"] = user
                    invocation.options["basic-auth-password"] = password
                } else {
                    guard !rawAuth.isEmpty else { throw Failure("--basic-auth username cannot be empty") }
                    guard hasSecret else {
                        throw Failure("--basic-auth needs a password: user:pass, or --basic-auth user with --secret-cmd/--secret-file")
                    }
                    invocation.options["basic-auth-user"] = rawAuth
                }
            } else if hasSecret {
                throw Failure("--secret-cmd/--secret-file on \(spec.name) requires --basic-auth <user>")
            }
        }

        if spec.name == "media set", let kind = invocation.options["kind"],
           MediaKind(rawValue: kind) == nil {
            throw Failure("--kind must be pattern, video, audio or both, not '\(kind)'")
        }
        if spec.name == "install skill", let agent = invocation.args.first, !["claude", "codex", "antigravity", "all"].contains(agent) {
            throw Failure("install skill takes claude, codex, antigravity or all, not '\(agent)'")
        }

        if spec.name == "config set" || spec.name == "config unset" {
            if invocation.options["global"] != nil, invocation.profile != nil {
                throw Failure("use -p or --global, not both")
            }
            if hasSecret, invocation.args.first != "proxy" {
                throw Failure("--secret-cmd/--secret-file on config set is only for the proxy password")
            }
        }

        var minArgs = spec.minArgs, maxArgs = spec.maxArgs
        // The secret takes the place of fill's text.
        if spec.name == "fill", hasSecret {
            guard invocation.args.count == 1 else { throw Failure("use: autoweb fill <target> --secret-cmd CMD | --secret-file PATH (no text)") }
            (minArgs, maxArgs) = (1, 1)
        }
        guard invocation.args.count >= minArgs, maxArgs.map({ invocation.args.count <= $0 }) ?? true else {
            throw Failure("usage: autoweb \(spec.usage)")
        }
        return .run(invocation)
    }
}
