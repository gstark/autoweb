import AutowebCore
import Foundation

let env = ProcessInfo.processInfo.environment
let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let paths = Autoweb.paths

func emit(_ rendered: Output.Rendered) -> Never {
    if !rendered.stderr.isEmpty { FileHandle.standardError.write(Data(rendered.stderr.utf8)) }
    if !rendered.stdout.isEmpty { FileHandle.standardOutput.write(Data(rendered.stdout.utf8)) }
    exit(rendered.exitCode)
}

func fail(_ message: String) -> Never { emit(.failure(message)) }

var invocation: Invocation
do {
    switch try CLIParser.parse(Array(CommandLine.arguments.dropFirst())) {
    case .help(let topic): emit(CLIRunner.help(topic))
    case .run(let run): invocation = run
    }
} catch { fail("\(error)") }
// For a session of runs that should all skip human pacing, without --instant on each.
if env["AUTOWEB_INSTANT"] == "1" { invocation.instant = true }

/// Prints the sections of a command the CLI answers itself, in the shape the caller asked for.
func finish(_ sections: [Section]) -> Never {
    emit(Output.render(sections, ok: true, error: nil, mode: invocation.outputMode))
}

// `install` works without the app: it only links this CLI and writes the skill files.
if invocation.command.hasPrefix("install ") {
    do { finish(try LinkInstall.run(invocation, helper: AppLauncher.cliBinary(environment: env), cwd: cwd)) } catch { fail("\(error)") }
}

// A test build must never drive the person's browser through the default root.
if Autoweb.isDefaultRoot, let app = AppLauncher.appBundle(environment: env), let id = AppLauncher.bundleIdentifier(app), Autoweb.isTestBuild(id) {
    fail("\(app) is a test build; set AUTOWEB_ROOT to a folder of its own")
}
if let problem = Autoweb.validateRoot(Autoweb.root, isDefault: Autoweb.isDefaultRoot) { fail(problem) }

// `update` asks GitHub directly; it never launches or talks to the app.
if invocation.command.hasPrefix("update ") {
    do {
        finish(try Updater.run(install: invocation.command == "update install", updatesFolder: paths.root.appendingPathComponent("updates")))
    } catch { fail("\(error)") }
}

let host = CLIHost(
    isRunning: { SocketClient.isServing(paths.socket) },
    launch: { AppLauncher.ensureRunning(paths: paths, appBundle: AppLauncher.appBundle(environment: env)) },
    send: { request, timeout in SocketClient.send(request, path: paths.socket, timeout: timeout) }
)

// `serve` exposes the local Unix socket to remote Tailscale nodes through a loopback HTTP bridge + `tailscale serve`.
if invocation.command.hasPrefix("serve ") {
    do {
        let options = try ServeManager.Options(invocation, environment: env)
        switch invocation.command {
        case "serve start":
            let server = try RemoteBridgeServer(config: ServeManager.serverConfig(options, paths: paths, host: host))
            server.start()
            FileHandle.standardError.write(Data("autoweb: listening on http://127.0.0.1:\(server.port) (tailscale serve target)\n".utf8))
            dispatchMain()
        case "serve install":
            guard let helper = AppLauncher.cliBinary(environment: env) else { fail("cannot find the autoweb CLI binary for the LaunchAgent") }
            finish(try ServeManager.install(options, helper: helper, paths: paths))
        case "serve uninstall":
            finish(ServeManager.uninstall(options))
        default:
            finish(ServeManager.status(options))
        }
    } catch { fail("\(error)") }
}

let workspace = env["AUTOWEB_WORKSPACE"].flatMap { $0.isEmpty ? nil : $0 } ?? "default"
emit(CLIRunner.run(invocation, defaultWorkspace: workspace, host: host, files: LocalFileBridge(cwd: cwd, paths: paths)))
