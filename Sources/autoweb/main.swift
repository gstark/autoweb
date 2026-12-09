import AutowebCore
import Darwin
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("autoweb: \(message)\n".utf8))
    exit(1)
}

let env = ProcessInfo.processInfo.environment
let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)

let parsed: ParsedInvocation
do { parsed = try CLIParser.parse(Array(CommandLine.arguments.dropFirst())) } catch { fail("\(error)") }

var invocation: Invocation
switch parsed {
case .help(let topic):
    do { print(try CommandRegistry.help(topic)) } catch { fail("\(error)") }
    exit(0)
case .run(let run):
    invocation = run
}
// For a session of runs that should all skip human pacing, without --instant on each.
if env["AUTOWEB_INSTANT"] == "1" { invocation.instant = true }

let paths = Autoweb.paths
let socket = paths.socket

/// The app bundle this CLI ships in (found through any symlink on PATH), else the usual install places.
func appBundle() -> String? {
    if let app = env["AUTOWEB_APP"], !app.isEmpty { return app }
    if let exe = Bundle.main.executableURL?.resolvingSymlinksInPath() {
        let app = exe.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        if app.pathExtension == "app" { return app.path }
    }
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    return ["/Applications/Autoweb.app", home + "/Applications/Autoweb.app"].first { FileManager.default.fileExists(atPath: $0) }
}

func appBundleIdentifier(_ app: String) -> String? {
    NSDictionary(contentsOfFile: app + "/Contents/Info.plist")?["CFBundleIdentifier"] as? String
}

func absolute(_ path: String) -> String { PrivateFile.resolve(path, relativeTo: cwd) }

/// Prints a reply in the chosen shape and exits with its status.
func finish(_ sections: [Section], ok: Bool = true, error: String? = nil) -> Never {
    if invocation.json {
        print(Output.json(sections, ok: ok, error: error))
    } else if !ok {
        let context = Output.markdown(sections)
        FileHandle.standardError.write(Data((["Error: " + (error ?? "failed"), context].filter { !$0.isEmpty }.joined(separator: "\n") + "\n").utf8))
    } else if invocation.raw {
        for note in Output.rawNotes(sections) { FileHandle.standardError.write(Data("autoweb: \(note)\n".utf8)) }
        print(Output.raw(sections))
    } else {
        print(Output.markdown(sections))
    }
    exit(ok ? 0 : 1)
}

if invocation.command == "version" {
    var sections = [Section("CLI", "autoweb \(Autoweb.version)")]
    // Only an app that already runs is asked; `version` never launches one.
    if SocketClient.isServing(socket),
       let reply = SocketClient.send(invocation.request(defaultWorkspace: "default"), path: socket, timeout: 5), reply.ok {
        sections.append(Section("App", Output.raw(reply.sections)))
    }
    finish(sections)
}

// `install` works without the app: it only links this CLI and writes the skill files.
if invocation.command == "install cli" || invocation.command == "install skill" {
    let force = invocation.options["force"] != nil
    let dest = invocation.options["dest"].map(absolute)
    func describe(_ outcome: LinkInstall.Outcome, _ path: String) -> String {
        switch outcome {
        case .installed: return "installed \(path)"
        case .alreadyInstalled: return "\(path) was already up to date"
        case .replaced: return "replaced \(path)"
        }
    }
    do {
        if invocation.command == "install cli" {
            let helper = appBundle().map(LinkInstall.helper(inBundle:)).flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil }
                ?? Bundle.main.executableURL?.resolvingSymlinksInPath().path
            guard let helper else { fail("cannot find the autoweb CLI to link") }
            let path = dest ?? LinkInstall.systemCLIPath
            let outcome = try LinkInstall.installCLI(helper: helper, at: path, force: force)
            finish([.result(describe(outcome, path)), Section("CLI", "- Target: \(helper)", format: .fields, context: true)])
        }
        let agent = invocation.args.first ?? "all"
        let home = FileManager.default.homeDirectoryForCurrentUser
        let paths: [String]
        if let dest {
            guard agent != "all" || invocation.args.isEmpty else { fail("--dest names one file; name one agent: claude, codex or antigravity") }
            paths = [dest]
        } else {
            paths = LinkInstall.skillPaths(for: agent, home: home)
        }
        var lines: [String] = []
        for path in paths {
            lines.append("- " + describe(try LinkInstall.installSkill(at: path, force: force), path))
        }
        finish([Section("Skill", lines.joined(separator: "\n"), format: .lines)])
    } catch { fail("\(error)") }
}

// A test build must never drive the person's browser through the default root.
if Autoweb.isDefaultRoot, let app = appBundle(), let id = appBundleIdentifier(app), Autoweb.isTestBuild(id) {
    fail("\(app) is a test build; set AUTOWEB_ROOT to a folder of its own")
}
if let problem = Autoweb.validateRoot(Autoweb.root, isDefault: Autoweb.isDefaultRoot) { fail(problem) }

func waitForSocket(seconds: Double) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while !SocketClient.isServing(socket) {
        if Date() > deadline { return false }
        usleep(100_000)
    }
    return true
}

func ensureAppRunning() -> String? {
    if SocketClient.isServing(socket) { return nil }
    // A held lock means an instance is starting up on this socket; a free one means nobody is.
    if let fd = Autoweb.lockOwnership(of: socket) {
        close(fd)
        guard let app = appBundle() else { return "Autoweb is not running and Autoweb.app was not found; set AUTOWEB_APP" }
        // -g: LaunchServices must not activate the app, or the launch itself steals focus.
        // -n with the root in its environment: an instance for exactly this root, whatever else runs.
        let launch = Process()
        launch.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        launch.arguments = ["-g", "-n", "--env", "\(Autoweb.rootEnvironmentVariable)=\(Autoweb.root.path)", "-a", app]
        do { try launch.run() } catch { return "cannot launch \(app): \(error.localizedDescription)" }
        launch.waitUntilExit()
        guard launch.terminationStatus == 0 else { return "cannot launch \(app)" }
    }
    return waitForSocket(seconds: 15) ? nil : "Autoweb did not start listening on \(socket)"
}

// `serve` exposes the local Unix socket to remote Tailscale nodes through a loopback HTTP bridge + `tailscale serve`.
if invocation.command.hasPrefix("serve ") {
    func parsePort(_ raw: String?) -> UInt16 {
        guard let raw else { return RemoteBridge.defaultPort }
        guard let p = UInt16(raw), p > 0 else { fail("invalid --port '\(raw)'; expected 1..65535") }
        return p
    }
    func normalizeService(_ raw: String?) -> String {
        let name = (raw?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? RemoteBridge.defaultService
        return name.hasPrefix("svc:") ? name : "svc:\(name)"
    }
    func findTailscale() -> String? {
        ["/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }
    func runProcess(_ exe: String, _ args: [String]) -> (status: Int32, out: String, err: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: exe)
        proc.arguments = args
        let outPipe = Pipe(), errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do { try proc.run() } catch { return (-1, "", error.localizedDescription) }
        proc.waitUntilExit()
        let out = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let err = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return (proc.terminationStatus, out, err)
    }
    func tailscaleInfo(_ ts: String) -> (suffix: String?, selfDNS: String?) {
        let res = runProcess(ts, ["status", "--json"])
        guard res.status == 0,
              let obj = try? JSONSerialization.jsonObject(with: Data(res.out.utf8)) as? [String: Any] else { return (nil, nil) }
        let suffix = (obj["MagicDNSSuffix"] as? String).flatMap { $0.isEmpty ? nil : $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
        let selfDNS = ((obj["Self"] as? [String: Any])?["DNSName"] as? String).flatMap { $0.isEmpty ? nil : $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
        return (suffix, selfDNS)
    }
    func probeHealth(port: UInt16) -> RemoteHealth? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/v1/health") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 2)
        req.httpMethod = "GET"
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var found: RemoteHealth?
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        URLSession(configuration: cfg).dataTask(with: req) { data, resp, _ in
            if let http = resp as? HTTPURLResponse, http.statusCode == 200, let data {
                found = try? JSONDecoder().decode(RemoteHealth.self, from: data)
            }
            sem.signal()
        }.resume()
        sem.wait()
        return found
    }

    let port = parsePort(invocation.options["port"])
    let service = normalizeService(invocation.options["service"])
    let shortService = service.hasPrefix("svc:") ? String(service.dropFirst(4)) : service
    let launchAgentURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents/\(RemoteBridge.launchAgentLabel).plist")

    switch invocation.command {
    case "serve start":
        let token = invocation.options["token"] ?? env["AUTOWEB_BRIDGE_TOKEN"]
        let allowed = Set((invocation.options["allow-user"] ?? env["AUTOWEB_ALLOW_USER"] ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty })
        let config = RemoteBridgeServer.Config(
            port: port,
            token: token,
            allowedUsers: allowed,
            downloadsRoot: paths.root.appendingPathComponent("downloads"),
            isRunning: { SocketClient.isServing(socket) },
            backend: { request, timeout in
                if let err = ensureAppRunning() {
                    return .failure(err)
                }
                return SocketClient.send(request, path: socket, timeout: timeout)
            }
        )
        do {
            let server = try RemoteBridgeServer(config: config)
            server.start()
            FileHandle.standardError.write(Data("autoweb: listening on http://127.0.0.1:\(server.port) (tailscale serve target)\n".utf8))
            dispatchMain()
        } catch {
            fail("\(error)")
        }

    case "serve install":
        let helper = appBundle().map(LinkInstall.helper(inBundle:)).flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil }
            ?? Bundle.main.executableURL?.resolvingSymlinksInPath().path
        guard let helper else { fail("cannot find the autoweb CLI binary for the LaunchAgent") }
        do {
            try PrivateFile.createDirectory(paths.logsFolder)
            try FileManager.default.createDirectory(at: launchAgentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            var programArgs = [helper, "serve", "start", "--port", "\(port)"]
            if let allow = invocation.options["allow-user"], !allow.isEmpty {
                programArgs.append(contentsOf: ["--allow-user", allow])
            }
            var envVars: [String: String] = ["PATH": "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin"]
            if !Autoweb.isDefaultRoot { envVars[Autoweb.rootEnvironmentVariable] = Autoweb.root.path }
            if let token = invocation.options["token"] ?? env["AUTOWEB_BRIDGE_TOKEN"], !token.isEmpty {
                envVars["AUTOWEB_BRIDGE_TOKEN"] = token
            }
            let logPath = paths.logsFolder.appendingPathComponent("serve.log").path
            let plist: [String: Any] = [
                "Label": RemoteBridge.launchAgentLabel,
                "ProgramArguments": programArgs,
                "EnvironmentVariables": envVars,
                "RunAtLoad": true,
                "KeepAlive": true,
                "StandardOutPath": logPath,
                "StandardErrorPath": logPath,
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try PrivateFile.write(data, toPath: launchAgentURL.path)
        } catch {
            fail("could not write LaunchAgent: \(error)")
        }

        let uid = getuid()
        _ = runProcess("/bin/launchctl", ["bootout", "gui/\(uid)", launchAgentURL.path])
        let boot = runProcess("/bin/launchctl", ["bootstrap", "gui/\(uid)", launchAgentURL.path])
        if boot.status != 0 {
            fail("launchctl bootstrap failed: \(boot.err.trimmingCharacters(in: .whitespacesAndNewlines))")
        }

        var healthy = false
        for _ in 0..<25 {
            if probeHealth(port: port) != nil { healthy = true; break }
            usleep(200_000)
        }
        guard healthy else { fail("bridge LaunchAgent started but http://127.0.0.1:\(port)/v1/health did not respond") }

        var fields = [
            "- Bridge: http://127.0.0.1:\(port) (running)",
            "- LaunchAgent: \(launchAgentURL.path)",
        ]
        if let ts = findTailscale() {
            let info = tailscaleInfo(ts)
            let serve = runProcess(ts, ["serve", "--bg", "--service=\(service)", "--https=443", "http://127.0.0.1:\(port)"])
            let combined = [serve.out, serve.err].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n")
            if serve.status == 0 {
                fields.append("- Tailscale mode: service (\(service) -> http://127.0.0.1:\(port))")
                if !combined.isEmpty { fields.append("- Tailscale output: \(combined.replacingOccurrences(of: "\n", with: " | "))") }
                if let suffix = info.suffix {
                    let url = "https://\(shortService).\(suffix)"
                    fields.append("- Endpoint: \(url)")
                    fields.append("- Linux VM install: curl -fsSL \(url)/v1/cli -o ~/.local/bin/autoweb && chmod +x ~/.local/bin/autoweb")
                }
            } else {
                // Untagged personal Macs cannot advertise Tailscale Services; fall back to node-scoped HTTPS on <port>,
                // which the remote CLI auto-discovers via `tailscale status --json`.
                let nodeServe = runProcess(ts, ["serve", "--bg", "--https=\(port)", "http://127.0.0.1:\(port)"])
                let nodeOut = [nodeServe.out, nodeServe.err].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n")
                if nodeServe.status == 0 {
                    fields.append("- Tailscale mode: node HTTPS (fell back from \(service): \(combined.replacingOccurrences(of: "\n", with: " | ")))")
                    if let dns = info.selfDNS {
                        let url = "https://\(dns):\(port)"
                        fields.append("- Endpoint: \(url)")
                        fields.append("- Linux VM install: curl -fsSL \(url)/v1/cli -o ~/.local/bin/autoweb && chmod +x ~/.local/bin/autoweb")
                    }
                } else {
                    fields.append("- Tailscale warning: \(nodeOut.isEmpty ? combined : nodeOut)")
                }
            }
        } else {
            fields.append("- Tailscale: CLI not found; run `tailscale serve --bg --https=\(port) http://127.0.0.1:\(port)`")
        }
        finish([.result("installed autoweb remote bridge on 127.0.0.1:\(port)"), Section("Serve", fields.joined(separator: "\n"), format: .fields, context: true)])

    case "serve uninstall":
        let uid = getuid()
        _ = runProcess("/bin/launchctl", ["bootout", "gui/\(uid)", launchAgentURL.path])
        try? FileManager.default.removeItem(at: launchAgentURL)
        var fields = ["- LaunchAgent: removed \(launchAgentURL.path)"]
        if let ts = findTailscale() {
            let cleared = runProcess(ts, ["serve", "clear", service])
            let nodeOff = runProcess(ts, ["serve", "--https=\(port)", "off"])
            if cleared.status == 0 || nodeOff.status == 0 {
                fields.append("- Tailscale serve: cleared \(service) / port \(port)")
            } else {
                fields.append("- Tailscale serve: nothing to clear")
            }
        }
        finish([.result("uninstalled autoweb remote bridge"), Section("Serve", fields.joined(separator: "\n"), format: .fields, context: true)])

    case "serve status":
        var fields: [String] = []
        if let h = probeHealth(port: port) {
            fields.append("- Bridge: running on http://127.0.0.1:\(port) (v\(h.version), host \(h.host))")
        } else {
            fields.append("- Bridge: not listening on 127.0.0.1:\(port)")
        }
        fields.append("- LaunchAgent: \(FileManager.default.fileExists(atPath: launchAgentURL.path) ? launchAgentURL.path : "not installed")")
        if let ts = findTailscale() {
            let info = tailscaleInfo(ts)
            let st = runProcess(ts, ["serve", "status"])
            let hasService = st.out.contains(service)
            let hasNodePort = st.out.contains(":\(port)") && st.out.contains("127.0.0.1:\(port)")
            if hasService, let suffix = info.suffix {
                fields.append("- Endpoint: https://\(shortService).\(suffix) (Tailscale service)")
            } else if hasNodePort, let dns = info.selfDNS {
                fields.append("- Endpoint: https://\(dns):\(port) (Tailscale node HTTPS)")
            } else {
                fields.append("- Tailscale serve: not configured for \(service) or port \(port)")
            }
        } else {
            fields.append("- Tailscale: CLI not found")
        }
        finish([Section("Serve", fields.joined(separator: "\n"), format: .fields)])

    default:
        fail("unknown serve command: \(invocation.command)")
    }
}

// `update` asks GitHub directly; it never launches or talks to the app.
if invocation.command == "update check" || invocation.command == "update install" {
    func fetch(_ url: URL, timeout: TimeInterval) throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("autoweb-cli", forHTTPHeaderField: "User-Agent")
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: Result<Data, Error> = .failure(Failure("no answer from \(url.host ?? "GitHub")"))
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error {
                result = .failure(Failure("could not reach \(url.host ?? "GitHub"): \(error.localizedDescription)"))
            } else if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                result = .failure(Failure("\(url.host ?? "GitHub") answered HTTP \(http.statusCode) for \(url.path)"))
            } else if let final = response?.url, final != url, (try? UpdatePolicy.validateAssetURL(final)) == nil {
                result = .failure(Failure("refusing a redirect to \(final.host ?? "an unknown host")"))
            } else {
                result = .success(data ?? Data())
            }
            done.signal()
        }.resume()
        done.wait()
        return try result.get()
    }
    do {
        let release = try UpdatePolicy.parseRelease(try fetch(UpdatePolicy.latestReleaseURL, timeout: 20))
        let newer = UpdatePolicy.isNewer(release.tag, than: Autoweb.version)
        var fields = ["- Current: \(Autoweb.version)", "- Latest: \(release.version)", "- Disk image: \(release.dmgURL.absoluteString)"]
        guard invocation.command == "update install", newer else {
            let answer = newer ? "autoweb \(release.version) is available; run autoweb update install" : "autoweb \(Autoweb.version) is up to date"
            finish([.result(answer), Section("Update", fields.joined(separator: "\n"), format: .fields, context: true)])
        }
        let expected = try release.checksum ?? {
            guard let url = release.sha256URL, let digest = UpdatePolicy.parseChecksumFile(String(decoding: try fetch(url, timeout: 20), as: UTF8.self)) else {
                throw Failure("the release's .sha256 file holds no SHA-256 digest; not downloaded")
            }
            return digest
        }()
        let image = try fetch(release.dmgURL, timeout: 600)
        try UpdatePolicy.verifyChecksum(expectedHex: expected, actualHex: UpdatePolicy.sha256Hex(of: image))
        let folder = Autoweb.root.appendingPathComponent("updates")
        try PrivateFile.createDirectory(folder)
        let path = folder.appendingPathComponent("Autoweb-\(release.version).dmg").path
        try PrivateFile.write(image, toPath: path)
        fields.append("- SHA-256: \(expected) (verified)")
        fields.append("- Next: open the disk image and drag Autoweb.app to /Applications, then quit and reopen Autoweb")
        finish([.result(path), Section("Update", fields.joined(separator: "\n"), format: .fields, context: true)])
    } catch { fail("\(error)") }
}

// Secrets are read here so the app never needs the caller's environment (a password manager's agent or session).
var secrets: Set<String> = []
if invocation.secretCommand != nil || invocation.secretFile != nil {
    let secret: String
    do {
        if let command = invocation.secretCommand {
            secret = try SecretSource.read(command: command)
        } else {
            secret = try SecretSource.read(file: absolute(invocation.secretFile!))
        }
    } catch { fail("\(error)") }
    secrets.insert(secret)
    if invocation.command == "fill" {
        invocation.args.append(secret)
        invocation.options["secret"] = ""
    } else if invocation.command == "open" || invocation.command == "goto" {
        invocation.options["basic-auth-password"] = secret
    } else {
        invocation.options["proxy-password"] = secret
    }
}

// Inline --basic-auth passwords are also redacted from replies and errors.
if let password = invocation.options["basic-auth-password"] {
    secrets.insert(password)
}

// The password travels as an option and the URL argument keeps none, because the app's command log keeps arguments.
let isConfigProxy = invocation.command == "config set" && invocation.args[0] == "proxy"
    && invocation.args[1].lowercased() != "direct"
if invocation.command == "profile proxy set" || isConfigProxy {
    var spec: ProxySpec
    do { spec = try ProxySpec.parse(invocation.args[1]) } catch { fail("\(error)") }
    if let inline = spec.password {
        guard invocation.options["proxy-password"] == nil else {
            fail("the proxy URL has a password and --secret-cmd/--secret-file gives another; use one")
        }
        invocation.options["proxy-password"] = inline
        secrets.insert(inline)
    }
    spec.password = invocation.options["proxy-password"]
    do { try spec.validate() } catch { fail("\(error)") }
    invocation.args[1] = ProxySpec(kind: spec.kind, host: spec.host, port: spec.port, username: spec.username).description
}

// The CLI writes text answers itself, so the app never needs access to the caller's folders (each new folder would
// otherwise raise a macOS privacy prompt for Autoweb.app). Binary output goes to a path the app is given.
var writeAnswerTo = invocation.out.map(absolute)
switch invocation.command {
case "screenshot", "download", "dashboard":
    if let path = writeAnswerTo { invocation.options["out"] = path }
    writeAnswerTo = nil
case "pdf":
    if let path = writeAnswerTo {
        invocation.options["out"] = path
    } else if let file = invocation.args.first {
        invocation.options["out"] = absolute(file)
    }
    invocation.args = []
    writeAnswerTo = nil
case "state save":
    if writeAnswerTo == nil, let file = invocation.args.first { writeAnswerTo = absolute(file) }
    invocation.args = []
case "state load":
    let file = absolute(invocation.args[0])
    guard let data = FileManager.default.contents(atPath: file) else { fail("cannot read \(file)") }
    invocation.args = [String(decoding: data, as: UTF8.self)]
case "upload":
    let files = invocation.args.dropFirst().map(absolute)
    for file in files where !FileManager.default.isReadableFile(atPath: file) { fail("no such file: \(file)") }
    invocation.args = [invocation.args[0]] + files
case "ext load":
    invocation.args = [absolute(invocation.args[0])]
case "video start":
    if let path = writeAnswerTo ?? invocation.args.first.map(absolute) { invocation.options["out"] = path }
    invocation.args = []
    writeAnswerTo = nil
case "media set" where invocation.args[0] != "pattern":
    // The CLI reads the file, so the app never needs access to the caller's folders. Pages get it as a data URI.
    let file = absolute(invocation.args[0])
    let types = ["mp4": "video/mp4", "m4v": "video/mp4", "webm": "video/webm", "mov": "video/quicktime", "ogv": "video/ogg",
                 "mp3": "audio/mpeg", "m4a": "audio/mp4", "wav": "audio/wav", "ogg": "audio/ogg", "oga": "audio/ogg", "opus": "audio/ogg"]
    guard let type = types[(file as NSString).pathExtension.lowercased()] else {
        fail("media set takes pattern or a video or audio file (\(types.keys.sorted().joined(separator: ", "))), not \(file)")
    }
    guard let data = FileManager.default.contents(atPath: file) else { fail("cannot read \(file)") }
    guard data.count <= 25 << 20 else { fail("\(file) is \(data.count >> 20) MB; media set takes files up to 25 MB") }
    invocation.args = [file]
    invocation.options["data"] = "data:\(type);base64,\(data.base64EncodedString())"
    if invocation.options["kind"] == nil { invocation.options["kind"] = type.hasPrefix("audio/") ? "audio" : "both" }
    if invocation.options["kind"] == "pattern" { fail("--kind pattern is for media set pattern; a file gives video, audio or both") }
default:
    break
}

if !SocketClient.isServing(socket) {
    if ["quit", "close", "ws close", "ws close-all", "ws list"].contains(invocation.command) {
        finish([.bare("autoweb is not running")])
    }
    if let err = ensureAppRunning() { fail(err) }
}

// The app times out its own work; this only catches a wedged app. `ask` waits on a person.
let waitSeconds = (invocation.timeout ?? (invocation.command == "ask" ? 600 : 120)) + 10
let request = invocation.request(defaultWorkspace: env["AUTOWEB_WORKSPACE"].flatMap { $0.isEmpty ? nil : $0 } ?? "default")
guard let response = SocketClient.send(request, path: socket, timeout: waitSeconds) else {
    fail("no response from Autoweb on \(socket)")
}

// Defense in depth: a page can echo a secret back (an error message, a field's value in a snapshot).
let redactor = SecretRedactor(secrets)
var sections = redactor.hide(in: response.sections)
let error = response.error.map { redactor.hide(in: $0) }
guard response.ok else { finish(sections, ok: false, error: error) }

if let path = writeAnswerTo, let answer = sections.firstIndex(where: { !$0.context }) {
    do {
        try PrivateFile.write(Data((Output.trimmed(sections[answer].text) + "\n").utf8), toPath: path)
    } catch { fail("cannot write \(path): \(error)") }
    sections[answer] = Section(sections[answer].title ?? "Result", path, key: sections[answer].key)
    finish(sections)
}

// The caps are for what an agent reads; -o above saves everything.
if let answer = sections.firstIndex(where: { !$0.context }) {
    switch invocation.command {
    case "snapshot", "find": sections[answer].text = Output.capSnapshot(sections[answer].text)
    default: if !invocation.json { sections[answer].text = Output.capMarkdown(sections[answer].text) }
    }
}
finish(sections)
