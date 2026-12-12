import Foundation

/// The CLI's grammar: every command, every option, and the help built from them.
///
/// Command names. A flat verb is one word (`goto`). A noun-verb command is its words joined by single spaces, and that
/// joined string is exactly what `Request.command` carries: `tab new`, `ws close-all`, `profile proxy set`. The app
/// switches on these strings, so they never change once released. An alias (`js`, `net get`) resolves to its command
/// in the CLI and never reaches the app.
///
/// Strictness. An unknown command, an unknown option, or an option passed to a command that does not read it fails with
/// a pointer to help. Nothing is guessed: a near spelling (`key` for `keyup`) misleads an agent more than an error, and
/// a dropped option (`fill e3 x --sumbit`) reports success without doing what was asked.

/// Every option the CLI knows. A command lists the keys it reads, so a misspelled option name does not compile.
public enum OptionKey: String, CaseIterable, Sendable {
    case workspace, profile, out, raw, json, instant, timeout, help
    case secretCmd = "secret-cmd", secretFile = "secret-file"
    case header, basicAuth = "basic-auth", all, submit, force, diff
    case maxResults = "max-results", fullPage = "full-page"
    case text, url, gone, enabled, load, response, fn, console
    case filter, domain, path, expires, httpOnly = "http-only", secure, sameSite = "same-site", clear, type
    case reqHeaders = "req-headers", reqBody = "req-body", resHeaders = "res-headers", resBody = "res-body"
    case status, body, contentType = "content-type", removeHeader = "remove-header"
    case twoX = "2x", format, annotate, singlePage = "single-page", colorScheme = "color-scheme", device, hide, global
    case timezone, locale, reducedMotion = "reduced-motion", userAgent = "user-agent", origin
    case accuracy, kind, rp, dest
    case port, service, token, allowUser = "allow-user"
    case baseline, diffOut = "diff-out"
    case noCursor = "no-cursor", noClicks = "no-clicks"
    case scope

    /// The switch has no default, so a new key without help text does not compile.
    public var spec: OptionSpec {
        switch self {
        case .workspace: OptionSpec(self, short: "-w", value: "name", "the agent's set of tabs (default $AUTOWEB_WORKSPACE, else \"default\")")
        case .profile: OptionSpec(self, short: "-p", value: "name", "a named profile whose logins persist (default: a fresh one that keeps nothing)")
        case .out: OptionSpec(self, short: "-o", value: "path", "write the answer to a file instead of stdout; the CLI writes it, not the app")
        case .raw: OptionSpec(self, "print only the answer; notes and events go to stderr")
        case .json: OptionSpec(self, "print the reply as one JSON object: ok, error, then each section by name")
        case .instant: OptionSpec(self, "act at once instead of at human speed")
        case .timeout: OptionSpec(self, value: "seconds", "how long to wait for the app's answer")
        case .help: OptionSpec(self, short: "-h", "show help for the command")
        case .secretCmd: OptionSpec(self, value: "cmd", "read the secret from the first line a shell command prints (\(SecretSource.commandTimeout) s limit)")
        case .secretFile: OptionSpec(self, value: "path", "read the secret from the first line of a file (\(SecretSource.maxBytes / 1024) KB limit)")
        case .header: OptionSpec(self, value: "Name: Value", repeatable: true, "send an extra HTTP header (repeatable)")
        case .basicAuth: OptionSpec(self, value: "user[:pass]", "HTTP Basic authentication credentials; --secret-cmd or --secret-file for password")
        case .all: OptionSpec(self, "include the full page instead of only the main article")
        case .submit: OptionSpec(self, "press Enter afterwards")
        case .force: OptionSpec(self, "act even when another element covers the target or it is disabled")
        case .diff: OptionSpec(self, "show only what changed since the last snapshot")
        case .maxResults: OptionSpec(self, value: "n", "show at most n matches or entries")
        case .fullPage: OptionSpec(self, "capture the whole page, not just the viewport")
        case .text: OptionSpec(self, value: "text", "wait until the page shows this text")
        case .url: OptionSpec(self, value: "text", "wait until the URL contains this text")
        case .gone: OptionSpec(self, "wait until the target disappears")
        case .enabled: OptionSpec(self, "wait until the target is visible and enabled")
        case .load: OptionSpec(self, "wait until the page finishes loading")
        case .response: OptionSpec(self, value: "pattern", "wait until a network response URL matches this pattern or substring")
        case .fn: OptionSpec(self, value: "expr", "wait until a JavaScript expression evaluates to a truthy value")
        case .console: OptionSpec(self, value: "text", "wait until a console message contains this text")
        case .filter: OptionSpec(self, value: "text", "only requests whose URL contains this text")
        case .domain: OptionSpec(self, value: "domain", "only this domain and its subdomains")
        case .path: OptionSpec(self, value: "path", "the cookie path")
        case .expires: OptionSpec(self, value: "unix-seconds", "when the cookie expires (default: end of session)")
        case .httpOnly: OptionSpec(self, "hide the cookie from page scripts")
        case .secure: OptionSpec(self, "send the cookie over HTTPS only")
        case .sameSite: OptionSpec(self, value: "Strict|Lax|None", "the cookie's SameSite policy")
        case .clear: OptionSpec(self, "clear recorded entries after listing")
        case .type: OptionSpec(self, value: "type", "only requests of this resource type (e.g. fetch, xhr, document, script)")
        case .reqHeaders: OptionSpec(self, "show only request headers")
        case .reqBody: OptionSpec(self, "show only the request body")
        case .resHeaders: OptionSpec(self, "show only response headers")
        case .resBody: OptionSpec(self, "show only the response body")
        case .status: OptionSpec(self, value: "code", "HTTP status code (for net mock or wait --response)")
        case .body: OptionSpec(self, value: "text", "response body for the mocked response")
        case .contentType: OptionSpec(self, value: "mime", "Content-Type header for the mocked response")
        case .removeHeader: OptionSpec(self, value: "name", repeatable: true, "remove a response header (repeatable)")
        case .twoX: OptionSpec(self, "capture at 2x scale")
        case .format: OptionSpec(self, value: "format", "output format (screenshot: png|jpeg; pdf: A4|Letter|Legal)")
        case .annotate: OptionSpec(self, "overlay [eN] snapshot ref badges on visible elements before capturing")
        case .singlePage: OptionSpec(self, "fit the page onto a single PDF page")
        case .colorScheme: OptionSpec(self, value: "mode", "emulate prefers-color-scheme: dark, light, or auto")
        case .device: OptionSpec(self, value: "preset", "emulate a device preset: iphone, ipad, pixel, desktop, or off")
        case .timezone: OptionSpec(self, value: "iana|auto", "emulate an IANA timezone (e.g. America/New_York), or auto to reset")
        case .locale: OptionSpec(self, value: "bcp47|auto", "emulate a BCP 47 locale (e.g. fr-FR), or auto to reset")
        case .reducedMotion: OptionSpec(self, value: "mode", "emulate prefers-reduced-motion: reduce, no-preference, or auto")
        case .userAgent: OptionSpec(self, value: "ua|auto", "override the User-Agent string, or auto to reset")
        case .origin: OptionSpec(self, value: "url", "origin URL to grant permissions to (default: current tab's origin)")
        case .hide: OptionSpec(self, "close the Dashboard")
        case .global: OptionSpec(self, "act on the global settings instead of the workspace's or profile's")
        case .accuracy: OptionSpec(self, value: "meters", "how far the reported position may be off (default 10)")
        case .kind: OptionSpec(self, value: "kind", "which fake tracks to give: pattern, video, audio or both")
        case .rp: OptionSpec(self, value: "rp-id", "only passkeys for this site, such as example.com")
        case .dest: OptionSpec(self, value: "path", "install to this path instead of the usual place")
        case .port: OptionSpec(self, value: "port", "loopback TCP port for the remote bridge (default \(RemoteBridge.defaultPort))")
        case .service: OptionSpec(self, value: "name", "Tailscale service name to advertise (default \(RemoteBridge.defaultService))")
        case .token: OptionSpec(self, value: "token", "optional bearer token required for remote execution")
        case .allowUser: OptionSpec(self, value: "logins", "comma-separated Tailscale-User-Login values allowed to execute commands")
        case .baseline: OptionSpec(self, value: "path", "compare the screenshot against this baseline PNG/JPEG and report pixel diff")
        case .diffOut: OptionSpec(self, value: "path", "write a highlighted diff PNG when --baseline is given")
        case .noCursor: OptionSpec(self, "hide the moving cursor in the video")
        case .noClicks: OptionSpec(self, "hide click rings in the video")
        case .scope: OptionSpec(self, value: "local|session", "which Web Storage area to use: local (default) or session")
        }
    }
}

public struct OptionSpec: Sendable {
    public let key: OptionKey
    public let short: String?
    /// The value's placeholder in help; nil for a flag.
    public let value: String?
    /// Each use adds a value instead of replacing the last one.
    public let repeatable: Bool
    public let summary: String

    public var name: String { key.rawValue }

    init(_ key: OptionKey, short: String? = nil, value: String? = nil, repeatable: Bool = false, _ summary: String) {
        (self.key, self.short, self.value, self.repeatable, self.summary) = (key, short, value, repeatable, summary)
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
    public let options: [OptionKey]

    /// A command that takes no arguments.
    init(_ name: String, _ summary: String, options: [OptionKey] = []) {
        self.init(name, "", summary, options: options)
    }

    init(_ name: String, _ arguments: String, _ summary: String, args: ClosedRange<Int>? = nil, atLeast: Int? = nil, options: [OptionKey] = []) {
        self.name = name
        self.arguments = arguments
        self.summary = summary
        self.minArgs = atLeast ?? args?.lowerBound ?? 0
        self.maxArgs = atLeast == nil ? (args?.upperBound ?? 0) : nil
        self.options = options
    }

    public var usage: String { arguments.isEmpty ? name : "\(name) \(arguments)" }
    public var takesSecret: Bool { options.contains(.secretCmd) }
}

public enum CommandRegistry {
    public static let globalOptions: [OptionKey] = [.workspace, .profile, .out, .raw, .json, .instant, .timeout, .help]

    static let secretOptions: [OptionKey] = [.secretCmd, .secretFile]

    public static let commands: [CommandSpec] = [
        CommandSpec("open", "[url]", "start the workspace, with -p to reuse a named profile's logins", args: 0...1,
                    options: [.header, .basicAuth] + secretOptions),
        CommandSpec("goto", "<url>", "load a URL in the current tab", args: 1...1,
                    options: [.header, .basicAuth] + secretOptions),
        CommandSpec("back", "go back in the tab's history"),
        CommandSpec("forward", "go forward in the tab's history"),
        CommandSpec("reload", "reload the current page"),
        CommandSpec("history", "the tab's back-forward list", options: [.maxResults]),
        CommandSpec("snapshot", "[target]", "the page (or one element) as a tree with [ref=eN] handles", args: 0...1, options: [.diff]),
        CommandSpec("find", "<text>", "snapshot lines containing text, with the lines around them", args: 1...1, options: [.maxResults]),
        CommandSpec("markdown", "[target]", "the page's readable text as markdown", args: 0...1, options: [.all]),
        CommandSpec("forms", "[target]", "extract forms and fields (labels, names, values, validation state)", args: 0...1),
        CommandSpec("tables", "[target]", "extract HTML tables as markdown", args: 0...1),
        CommandSpec("links", "[target]", "extract visible links with text and resolved URLs", args: 0...1, options: [.maxResults]),
        CommandSpec("eval", "<script> [target]", "run JavaScript in the page (or on a target element) and print the result (alias: js)", args: 1...2),
        CommandSpec("click", "<target>", "click an element", args: 1...1, options: [.force]),
        CommandSpec("check", "<target>", "check a checkbox or radio button", args: 1...1, options: [.force]),
        CommandSpec("uncheck", "<target>", "uncheck a checkbox", args: 1...1, options: [.force]),
        CommandSpec("hover", "<target>", "move the pointer over an element", args: 1...1, options: [.force]),
        CommandSpec("drag", "<from> <to>", "drag one element onto another", args: 2...2, options: [.force]),
        CommandSpec("fill", "<target> <text>", "replace a field's text; --secret-cmd or --secret-file instead of text",
                    args: 2...2, options: [.submit, .force] + secretOptions),
        CommandSpec("select", "<target> <value>...", "choose options in a <select>", atLeast: 2, options: [.force]),
        CommandSpec("type", "<text>", "type text into the focused element", args: 1...1, options: [.submit]),
        CommandSpec("press", "<key>", "press a key or chord, such as Enter or Meta+a", args: 1...1),
        CommandSpec("scroll", "<target> | <dx> <dy>", "scroll an element into view, or the page by pixels", args: 1...2),
        CommandSpec("highlight", "<target>", "outline an element so a person can see it", args: 1...1),
        CommandSpec("wait", "[target | ms]", "wait for an element, a pause, or --text, --url, --gone, --enabled, --load, --response, --fn, --console", args: 0...1,
                    options: [.text, .url, .gone, .enabled, .load, .response, .status, .fn, .console]),
        CommandSpec("upload", "<target> <file>...", "set files on a file input", atLeast: 2),
        CommandSpec("download", "<target>", "click a link and save what it downloads (-o names the file)", args: 1...1),
        CommandSpec("screenshot", "[target]", "save a PNG or JPEG of the page or one element (-o names the file)", args: 0...1,
                    options: [.fullPage, .twoX, .format, .annotate, .baseline, .diffOut]),
        CommandSpec("pdf", "[file]", "save the page as PDF (-o or file names the file)", args: 0...1,
                    options: [.format, .singlePage]),
        CommandSpec("ask", "<question> [target]", "ask the person at the browser and wait for Done or a condition", args: 1...2,
                    options: [.text, .url]),
        CommandSpec("batch", "[file]", "run a sequence of commands in one round-trip (JSON array or JSONL from file or stdin)", args: 0...1),
        CommandSpec("show", "show the workspace's window without taking focus"),
        CommandSpec("dashboard", "show every tab as a thumbnail grid, --hide to close it, or -o to save the grid as a PNG",
                    options: [.hide]),
        CommandSpec("log", "recent commands run in this workspace (with timing and status)", options: [.maxResults, .clear]),
        CommandSpec("close", "close the workspace and its tabs"),
        CommandSpec("quit", "quit Autoweb"),
        CommandSpec("version", "print the CLI's and the running app's versions"),
        CommandSpec("help", "[command]", "show help", args: 0...3),
        CommandSpec("mcp", "run a stdio Model Context Protocol (MCP) server for agent harnesses"),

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
        CommandSpec("tab clone", "open a new tab at the current URL with a copy of its sessionStorage"),
        CommandSpec("ws list", "the open workspaces"),
        CommandSpec("ws status", "[name]", "health overview of one or all open workspaces (URL, errors, ask, unloaded tabs)", args: 0...1),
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
        CommandSpec("ext load", "<path>", "install an extension from a directory, .zip, or .crx; Chrome loads it into every persistent profile from the next launch", args: 1...1),
        CommandSpec("ext remove", "<id>", "uninstall an extension; gone after a restart", args: 1...1),
        CommandSpec("net list", "the tab's network requests", options: [.filter, .type, .clear, .maxResults]),
        CommandSpec("net show", "<id>", "one request with headers and body (alias: net get)", args: 1...1,
                    options: [.reqHeaders, .reqBody, .resHeaders, .resBody]),
        CommandSpec("net export", "[file]", "export recorded network requests as a HAR 1.2 file (-o or file names it)", args: 0...1,
                    options: [.filter, .type]),
        CommandSpec("net clear", "forget the recorded requests"),
        CommandSpec("net mock", "<pattern>", "intercept and mock matching network requests", args: 1...1,
                    options: [.status, .body, .contentType, .header, .removeHeader]),
        CommandSpec("net mocks", "list active network mocks"),
        CommandSpec("net unmock", "[pattern]", "remove a network mock, or all mocks", args: 0...1),
        CommandSpec("console list", "[level]", "the tab's console messages (level: log, info, warning, error, debug)", args: 0...1,
                    options: [.clear, .maxResults]),
        CommandSpec("console clear", "forget the recorded console messages"),
        CommandSpec("cookie list", "the profile's cookies", options: [.domain]),
        CommandSpec("cookie get", "<name>", "get one cookie by name", args: 1...1, options: [.domain]),
        CommandSpec("cookie set", "<name> <value>", "set a cookie", args: 2...2,
                    options: [.domain, .path, .expires, .httpOnly, .secure, .sameSite]),
        CommandSpec("cookie delete", "<name>", "delete a cookie", args: 1...1, options: [.domain, .path]),
        CommandSpec("cookie clear", "delete cookies", options: [.domain]),
        CommandSpec("storage list", "the current origin's storage items", options: [.scope]),
        CommandSpec("storage get", "<key>", "get one storage item", args: 1...1, options: [.scope]),
        CommandSpec("storage set", "<key> <value>", "set a storage item; --secret-cmd or --secret-file instead of value",
                    args: 2...2, options: [.scope] + secretOptions),
        CommandSpec("storage delete", "<key>", "delete a storage item", args: 1...1, options: [.scope]),
        CommandSpec("storage clear", "delete every storage item of the current origin", options: [.scope]),
        CommandSpec("state save", "[file]", "save cookies and localStorage as Playwright storage state", args: 0...1),
        CommandSpec("state load", "<file>", "load Playwright storage state", args: 1...1),
        CommandSpec("dialog accept", "[text]", "accept the open dialog, answering a prompt with text", args: 0...1),
        CommandSpec("dialog dismiss", "dismiss the open dialog"),
        CommandSpec("dialog status", "describe the open dialog, if any"),
        CommandSpec("viewport get", "the tab's viewport size and emulation"),
        CommandSpec("viewport resize", "<width> <height>", "resize the tab's viewport (alias: viewport set)", args: 2...2),
        CommandSpec("viewport emulate", "emulate a device, color scheme, reduced motion, timezone, locale, or user agent",
                    options: [.colorScheme, .device, .timezone, .locale, .reducedMotion, .userAgent]),
        CommandSpec("permissions grant", "<permission>...", "grant browser permissions for an origin (geolocation, notifications, clipboard-read, camera, microphone, ...)",
                    atLeast: 1, options: [.origin]),
        CommandSpec("permissions reset", "reset all granted browser permissions for the profile"),
        CommandSpec("config get", "<key>", "a setting's value and where it comes from (workspace, profile, global or default)",
                    args: 1...1),
        CommandSpec("config set", "<key> <value>", "set a setting for the workspace (-w), a profile (-p) or --global",
                    args: 2...2, options: [.global] + secretOptions),
        CommandSpec("config unset", "<key>", "remove a setting from the workspace (-w), a profile (-p) or --global",
                    args: 1...1, options: [.global]),
        CommandSpec("config list", "every setting's value and where it comes from"),
        CommandSpec("clipboard get", "the workspace's own clipboard; the Mac's clipboard is never read"),
        CommandSpec("clipboard set", "<text>", "put text on the workspace's own clipboard; the Mac's clipboard is never changed",
                    args: 1...1),
        CommandSpec("adblock status", "whether ad blocking is on for the workspace, the rule counts, and what the tab blocked"),
        CommandSpec("adblock update", "download EasyList and EasyPrivacy; the built-in list stays when offline"),
        CommandSpec("geo set", "<lat> <lon>", "report this position to the workspace's pages", args: 2...2, options: [.accuracy]),
        CommandSpec("geo clear", "stop faking the position"),
        CommandSpec("geo get", "the position the workspace's pages see"),
        CommandSpec("media set", "<pattern | file>", "give pages a fake camera and microphone: a test pattern or a video or audio file",
                    args: 1...1, options: [.kind]),
        CommandSpec("media clear", "remove the fake camera and microphone"),
        CommandSpec("media get", "the fake camera and microphone the workspace's pages see"),
        CommandSpec("video start", "[file]", "record the current tab to an MP4 with cursor and click rings by default",
                    args: 0...1, options: [.noCursor, .noClicks]),
        CommandSpec("video pause", "pause capture and omit the pause from the video"),
        CommandSpec("video resume", "continue recording the same tab to the same MP4"),
        CommandSpec("video stop", "finish the recording and print its path, length and size"),
        CommandSpec("video status", "show the recording state, tab and output file"),
        CommandSpec("passkey list", "stored passkeys (the workspace's profile, -p's, or all); never the private keys",
                    options: [.rp]),
        CommandSpec("passkey delete", "<id>", "delete a passkey by ID or a prefix of 8 or more characters", args: 1...1),
        CommandSpec("install cli", "link the autoweb command into /usr/local/bin (or --dest)", options: [.force, .dest]),
        CommandSpec("install skill", "[agent]", "write the agent skill for claude, codex, antigravity or all (default all)", args: 0...1,
                    options: [.force, .dest]),
        CommandSpec("update check", "ask GitHub whether a newer release exists"),
        CommandSpec("update install", "download the newer release's disk image and check its SHA-256"),
        CommandSpec("serve start", "run the loopback HTTP bridge for remote VMs over Tailscale", options: [.port, .token, .allowUser]),
        CommandSpec("serve install", "install the LaunchAgent and expose the bridge via Tailscale Serve (svc:autoweb)",
                    options: [.port, .service, .token, .allowUser]),
        CommandSpec("serve uninstall", "unload the LaunchAgent and clear the Tailscale Serve service", options: [.port, .service]),
        CommandSpec("serve status", "check the local bridge and Tailscale Serve service status", options: [.port, .service]),
    ]

    /// Other names for a command, one word or several. They resolve in the CLI; the app sees only the command.
    static let aliases = ["js": "eval", "net get": "net show", "viewport set": "viewport resize"]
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
        "storage": "the current origin's localStorage and sessionStorage",
        "state": "Playwright storage state",
        "dialog": "JavaScript dialogs",
        "viewport": "the tab's viewport",
        "permissions": "grant or reset browser permissions for the profile",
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
    static let optionsByName = Dictionary(uniqueKeysWithValues: OptionKey.allCases.map { ($0.rawValue, $0.spec) })
    static let optionsByShort = Dictionary(uniqueKeysWithValues: OptionKey.allCases.compactMap { key in key.spec.short.map { ($0, key.spec) } })

    /// Every option that takes a value, long and short forms: what a client must skip over to find the command words.
    public static var valueFlags: Set<String> {
        Set(OptionKey.allCases.filter { $0.spec.value != nil }.flatMap { key in ["--" + key.rawValue] + (key.spec.short.map { [$0] } ?? []) })
    }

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
        var name = first
        var used = 1
        while true {
            if let spec = byName[aliases[name] ?? name] { return (spec, used) }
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
        lines += rows(globalOptions.map { ($0.spec.usage, $0.spec.summary) })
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

    /// Help for a command (`goto`, `tab new`, an alias such as `net get`) or a group (`profile`, `profile proxy`).
    public static func help(_ topic: [String]) throws -> String {
        guard !topic.isEmpty else { return overview() }
        let words = topic.joined(separator: " ")
        let name = aliases[words] ?? words
        if let spec = byName[name] {
            var lines = ["usage: autoweb \(spec.usage)", "  \(spec.summary)"]
            if !spec.options.isEmpty {
                lines += ["", "Options:"] + spec.options.map { "  \($0.spec.usage)  \($0.spec.summary)" }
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
