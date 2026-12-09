import Darwin
import Foundation

/// `autoweb serve install|uninstall|status|start`: the loopback bridge's LaunchAgent and its Tailscale Serve setup.
public enum ServeManager {
    public struct Options: Equatable, Sendable {
        public var port: UInt16
        /// Always with the `svc:` prefix.
        public var service: String
        public var token: String?
        public var allowedUsers: [String]

        /// From the command's options, falling back to `AUTOWEB_BRIDGE_TOKEN` and `AUTOWEB_ALLOW_USER`.
        public init(_ invocation: Invocation, environment: [String: String]) throws {
            if let raw = invocation.options["port"] {
                guard let port = UInt16(raw), port > 0 else { throw Failure("invalid --port '\(raw)'; expected 1..65535") }
                self.port = port
            } else {
                port = RemoteBridge.defaultPort
            }
            let name = invocation.options["service"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let service = name.flatMap { $0.isEmpty ? nil : $0 } ?? RemoteBridge.defaultService
            self.service = service.hasPrefix("svc:") ? service : "svc:\(service)"
            token = (invocation.options["token"] ?? environment["AUTOWEB_BRIDGE_TOKEN"]).flatMap { $0.isEmpty ? nil : $0 }
            allowedUsers = (invocation.options["allow-user"] ?? environment["AUTOWEB_ALLOW_USER"] ?? "")
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                .filter { !$0.isEmpty }
        }

        var shortService: String { String(service.dropFirst(4)) }
    }

    public static let launchAgentURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents/\(RemoteBridge.launchAgentLabel).plist")

    public static func serverConfig(_ options: Options, paths: Autoweb.Paths, host: CLIHost) -> RemoteBridgeServer.Config {
        RemoteBridgeServer.Config(port: options.port, token: options.token, allowedUsers: Set(options.allowedUsers),
                                  downloadsRoot: paths.downloadsFolder, stagingFolder: paths.stagingFolder, host: host)
    }

    /// The LaunchAgent's property list. The token goes in its environment, not its arguments, so `ps` never shows it.
    static func launchAgent(_ options: Options, helper: String, paths: Autoweb.Paths, isDefaultRoot: Bool) -> [String: Any] {
        var arguments = [helper, "serve", "start", "--port", "\(options.port)"]
        if !options.allowedUsers.isEmpty { arguments += ["--allow-user", options.allowedUsers.joined(separator: ",")] }
        var environment = ["PATH": "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin"]
        if !isDefaultRoot { environment[Autoweb.rootEnvironmentVariable] = paths.root.path }
        if let token = options.token { environment["AUTOWEB_BRIDGE_TOKEN"] = token }
        let log = paths.logsFolder.appendingPathComponent("serve.log").path
        return [
            "Label": RemoteBridge.launchAgentLabel,
            "ProgramArguments": arguments,
            "EnvironmentVariables": environment,
            "RunAtLoad": true,
            "KeepAlive": true,
            "StandardOutPath": log,
            "StandardErrorPath": log,
        ]
    }

    public static func install(_ options: Options, helper: String, paths: Autoweb.Paths) throws -> [Section] {
        do {
            try PrivateFile.createDirectory(paths.logsFolder)
            try FileManager.default.createDirectory(at: launchAgentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let plist = launchAgent(options, helper: helper, paths: paths, isDefaultRoot: Autoweb.isDefaultRoot)
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try PrivateFile.write(data, toPath: launchAgentURL.path)
        } catch {
            throw Failure("could not write LaunchAgent: \(error)")
        }

        let domain = "gui/\(getuid())"
        _ = ProcessRunner.run("/bin/launchctl", ["bootout", domain, launchAgentURL.path])
        let boot = ProcessRunner.run("/bin/launchctl", ["bootstrap", domain, launchAgentURL.path])
        guard boot.status == 0 else { throw Failure("launchctl bootstrap failed: \(boot.err.trimmingCharacters(in: .whitespacesAndNewlines))") }
        guard (0..<25).contains(where: { attempt in
            if attempt > 0 { usleep(200_000) }
            return probeHealth(port: options.port) != nil
        }) else {
            throw Failure("bridge LaunchAgent started but http://127.0.0.1:\(options.port)/v1/health did not respond")
        }

        var fields = ["- Bridge: http://127.0.0.1:\(options.port) (running)", "- LaunchAgent: \(launchAgentURL.path)"]
        fields += exposeOverTailscale(options)
        return [.result("installed autoweb remote bridge on 127.0.0.1:\(options.port)"),
                Section("Serve", fields.joined(separator: "\n"), format: .fields, context: true)]
    }

    /// Advertises the bridge as a Tailscale service, or as node-scoped HTTPS on its port when the Mac cannot advertise
    /// services (an untagged personal Mac). The remote CLI finds either through `tailscale status --json`.
    private static func exposeOverTailscale(_ options: Options) -> [String] {
        let port = options.port
        guard let ts = findTailscale() else {
            return ["- Tailscale: CLI not found; run `tailscale serve --bg --https=\(port) http://127.0.0.1:\(port)`"]
        }
        let info = tailscaleInfo(ts)
        let serve = ProcessRunner.run(ts, ["serve", "--bg", "--service=\(options.service)", "--https=443", "http://127.0.0.1:\(port)"])
        func installLine(_ url: String) -> String {
            "- Linux VM install: curl -fsSL \(url)/v1/cli -o ~/.local/bin/autoweb && chmod +x ~/.local/bin/autoweb"
        }
        if serve.status == 0 {
            var fields = ["- Tailscale mode: service (\(options.service) -> http://127.0.0.1:\(port))"]
            if !serve.combined.isEmpty { fields.append("- Tailscale output: \(serve.combined.replacingOccurrences(of: "\n", with: " | "))") }
            if let suffix = info.suffix {
                let url = "https://\(options.shortService).\(suffix)"
                fields += ["- Endpoint: \(url)", installLine(url)]
            }
            return fields
        }
        let node = ProcessRunner.run(ts, ["serve", "--bg", "--https=\(port)", "http://127.0.0.1:\(port)"])
        guard node.status == 0 else { return ["- Tailscale warning: \(node.combined.isEmpty ? serve.combined : node.combined)"] }
        var fields = ["- Tailscale mode: node HTTPS (fell back from \(options.service): \(serve.combined.replacingOccurrences(of: "\n", with: " | ")))"]
        if let dns = info.selfDNS {
            let url = "https://\(dns):\(port)"
            fields += ["- Endpoint: \(url)", installLine(url)]
        }
        return fields
    }

    public static func uninstall(_ options: Options) -> [Section] {
        _ = ProcessRunner.run("/bin/launchctl", ["bootout", "gui/\(getuid())", launchAgentURL.path])
        try? FileManager.default.removeItem(at: launchAgentURL)
        var fields = ["- LaunchAgent: removed \(launchAgentURL.path)"]
        if let ts = findTailscale() {
            let cleared = ProcessRunner.run(ts, ["serve", "clear", options.service])
            let nodeOff = ProcessRunner.run(ts, ["serve", "--https=\(options.port)", "off"])
            fields.append(cleared.status == 0 || nodeOff.status == 0
                ? "- Tailscale serve: cleared \(options.service) / port \(options.port)"
                : "- Tailscale serve: nothing to clear")
        }
        return [.result("uninstalled autoweb remote bridge"), Section("Serve", fields.joined(separator: "\n"), format: .fields, context: true)]
    }

    public static func status(_ options: Options) -> [Section] {
        let port = options.port
        var fields: [String] = []
        if let health = probeHealth(port: port) {
            fields.append("- Bridge: running on http://127.0.0.1:\(port) (v\(health.version), host \(health.host))")
        } else {
            fields.append("- Bridge: not listening on 127.0.0.1:\(port)")
        }
        fields.append("- LaunchAgent: \(FileManager.default.fileExists(atPath: launchAgentURL.path) ? launchAgentURL.path : "not installed")")
        if let ts = findTailscale() {
            let info = tailscaleInfo(ts)
            let serve = ProcessRunner.run(ts, ["serve", "status"]).out
            if serve.contains(options.service), let suffix = info.suffix {
                fields.append("- Endpoint: https://\(options.shortService).\(suffix) (Tailscale service)")
            } else if serve.contains("127.0.0.1:\(port)"), let dns = info.selfDNS {
                fields.append("- Endpoint: https://\(dns):\(port) (Tailscale node HTTPS)")
            } else {
                fields.append("- Tailscale serve: not configured for \(options.service) or port \(port)")
            }
        } else {
            fields.append("- Tailscale: CLI not found")
        }
        return [Section("Serve", fields.joined(separator: "\n"), format: .fields)]
    }

    static func findTailscale() -> String? {
        ["/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The tailnet's MagicDNS suffix and this Mac's DNS name, without trailing dots.
    static func tailscaleInfo(_ ts: String) -> (suffix: String?, selfDNS: String?) {
        let res = ProcessRunner.run(ts, ["status", "--json"])
        guard res.status == 0, let obj = try? JSONSerialization.jsonObject(with: Data(res.out.utf8)) as? [String: Any] else { return (nil, nil) }
        func clean(_ value: Any?) -> String? {
            (value as? String).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        return (clean(obj["MagicDNSSuffix"]), clean((obj["Self"] as? [String: Any])?["DNSName"]))
    }

    /// The bridge's health on `port`, or nil within about two seconds. Each probe's session is invalidated, so a
    /// retry loop does not pile up sessions.
    static func probeHealth(port: UInt16) -> RemoteHealth? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/v1/health") else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let done = DispatchSemaphore(value: 0)
        let found = LockedBox<RemoteHealth?>(nil)
        session.dataTask(with: URLRequest(url: url, timeoutInterval: 2)) { data, response, _ in
            if (response as? HTTPURLResponse)?.statusCode == 200, let data {
                found.value = try? JSONDecoder().decode(RemoteHealth.self, from: data)
            }
            done.signal()
        }.resume()
        _ = done.wait(timeout: .now() + 3)
        return found.value
    }
}

/// A value shared between a callback thread and the thread that waits for it.
final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// Runs a short command and collects its output. Both pipes drain while the child runs, so output larger than a
/// pipe buffer (`tailscale status --json` on a big tailnet) cannot block the child before it exits.
enum ProcessRunner {
    struct Result {
        var status: Int32
        var out: String
        var err: String
        var combined: String {
            [out, err].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n")
        }
    }

    static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = 30) -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let outPipe = Pipe(), errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { return Result(status: -1, out: "", err: error.localizedDescription) }
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        let drained = DispatchGroup()
        let out = LockedBox(Data()), err = LockedBox(Data())
        for (pipe, box) in [(outPipe, out), (errPipe, err)] {
            DispatchQueue.global().async(group: drained) { box.value = pipe.fileHandleForReading.readDataToEndOfFile() }
        }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if exited.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 1)
            }
        }
        // A grandchild that inherited the pipes may keep them open; its output is not the child's.
        _ = drained.wait(timeout: .now() + 1)
        return Result(status: process.isRunning ? -1 : process.terminationStatus,
                      out: String(decoding: out.value, as: UTF8.self), err: String(decoding: err.value, as: UTF8.self))
    }
}
