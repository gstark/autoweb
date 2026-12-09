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

// A test build must never drive the person's browser through the default root.
if Autoweb.isDefaultRoot, let app = appBundle(), let id = appBundleIdentifier(app), Autoweb.isTestBuild(id) {
    fail("\(app) is a test build; set AUTOWEB_ROOT to a folder of its own")
}
if let problem = Autoweb.validateRoot(Autoweb.root, isDefault: Autoweb.isDefaultRoot) { fail(problem) }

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
default:
    break
}

func waitForSocket(seconds: Double) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while !SocketClient.isServing(socket) {
        if Date() > deadline { return false }
        usleep(100_000)
    }
    return true
}

if !SocketClient.isServing(socket) {
    if ["quit", "close", "ws close", "ws close-all", "ws list"].contains(invocation.command) {
        finish([.bare("autoweb is not running")])
    }
    // A held lock means an instance is starting up on this socket; a free one means nobody is.
    if let fd = Autoweb.lockOwnership(of: socket) {
        close(fd)
        guard let app = appBundle() else { fail("Autoweb is not running and Autoweb.app was not found; set AUTOWEB_APP") }
        // -g: LaunchServices must not activate the app, or the launch itself steals focus.
        // -n with the root in its environment: an instance for exactly this root, whatever else runs.
        let launch = Process()
        launch.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        launch.arguments = ["-g", "-n", "--env", "\(Autoweb.rootEnvironmentVariable)=\(Autoweb.root.path)", "-a", app]
        do { try launch.run() } catch { fail("cannot launch \(app): \(error.localizedDescription)") }
        launch.waitUntilExit()
        guard launch.terminationStatus == 0 else { fail("cannot launch \(app)") }
    }
    if !waitForSocket(seconds: 15) { fail("Autoweb did not start listening on \(socket)") }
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
