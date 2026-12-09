import Foundation

/// How the runner reaches the app: whether it serves, how to start it, and how to send one request.
public struct CLIHost: Sendable {
    public var isRunning: @Sendable () -> Bool
    /// Starts the app when it is not running. nil once it listens, else why it could not start.
    public var launch: @Sendable () -> String?
    public var send: @Sendable (_ request: Request, _ timeout: Int) -> Response?

    public init(isRunning: @escaping @Sendable () -> Bool,
                launch: @escaping @Sendable () -> String? = { nil },
                send: @escaping @Sendable (_ request: Request, _ timeout: Int) -> Response?) {
        (self.isRunning, self.launch, self.send) = (isRunning, launch, send)
    }
}

/// Where a command's files come from and go to. The local CLI reads and writes the caller's disk; the remote bridge
/// stages a client's bytes in private folders and sends files back in the reply. The app only ever sees paths the
/// bridge chose.
public protocol CLIFileBridge: AnyObject {
    /// Added to the CLI's line in `version`.
    var versionSuffix: String { get }
    /// Where the app was asked, for "no response from Autoweb <here>".
    var appLocation: String { get }
    /// The secret from `--secret-cmd` / `--secret-file`, or the one a remote client read.
    func secret(for invocation: Invocation) throws -> String?
    /// Rewrites file arguments and output paths for the app. True when the answer's text goes to `saveAnswer`.
    func prepare(_ invocation: inout Invocation) throws -> Bool
    /// Keeps the answer's text; returns what the reply shows in its place.
    func saveAnswer(_ text: String) throws -> String
    /// Takes the file the app wrote; returns what the reply shows in place of its path, or nil to keep the path.
    func collect(artifact path: String) throws -> String?
    /// Removes whatever `prepare` staged.
    func cleanUp()
    /// The text of `batch`'s steps: its file argument, or stdin.
    func batchInput(_ invocation: Invocation) throws -> String
}

extension CLIFileBridge {
    public func batchInput(_ invocation: Invocation) throws -> String {
        throw Failure("batch reads its steps from a file or stdin on this Mac; remote clients send one command at a time")
    }
}

/// The one pipeline from a parsed command line to printed output, shared by the local CLI and the remote bridge:
/// secret binding, proxy password handling, file staging, the offline answer, the wait, redaction, caps and output.
public enum CLIRunner {
    /// Commands that have nothing to do when the app is not running, so they never launch it.
    static let offlineCommands: Set<String> = ["quit", "close", "ws close", "ws close-all", "ws list", "ws status", "log"]

    public static func help(_ topic: [String]) -> Output.Rendered {
        do { return Output.Rendered(stdout: try CommandRegistry.help(topic) + "\n") } catch { return .failure("\(error)") }
    }

    /// The app times out its own work; this only catches a wedged app. `ask` waits on a person.
    static func waitSeconds(_ request: Request) -> Int {
        (request.timeout ?? (request.command == "ask" ? 600 : 120)) + 10
    }

    public static func run(_ invocation: Invocation, defaultWorkspace: String, host: CLIHost, files: CLIFileBridge) -> Output.Rendered {
        var invocation = invocation
        defer { files.cleanUp() }
        let mode = invocation.outputMode

        if invocation.command == "mcp" {
            guard let localFiles = files as? LocalFileBridge else {
                return .failure("'mcp' is only available locally over stdio")
            }
            MCPServer.runStdio(
                defaultWorkspace: invocation.workspace ?? defaultWorkspace,
                defaultProfile: invocation.profile,
                defaultInstant: invocation.instant,
                defaultTimeout: invocation.timeout,
                host: host,
                cwd: localFiles.cwd,
                paths: localFiles.paths
            )
            return Output.Rendered()
        }

        if invocation.command == "version" {
            var sections = [Section("CLI", "autoweb \(Autoweb.version)\(files.versionSuffix)")]
            // Only an app that already runs is asked; `version` never launches one.
            if host.isRunning(), let reply = host.send(invocation.request(defaultWorkspace: defaultWorkspace), 5), reply.ok {
                sections.append(Section("App", Output.raw(reply.sections)))
            }
            return Output.render(sections, ok: true, error: nil, mode: mode)
        }

        let secrets: Set<String>
        let savesAnswer: Bool
        var request: Request
        do {
            var steps: [Request] = []
            if invocation.command == "batch" {
                (steps, secrets) = try batchSteps(invocation, defaultWorkspace: defaultWorkspace, files: files)
            } else {
                secrets = try bindSecrets(&invocation, secret: try files.secret(for: invocation))
            }
            savesAnswer = try files.prepare(&invocation)
            request = invocation.request(defaultWorkspace: defaultWorkspace)
            if !steps.isEmpty {
                request.args = []
                request.options["steps"] = try Batch.encode(steps)
                request.timeout = Batch.timeout(of: steps)
            }
        } catch { return .failure("\(error)") }

        if !host.isRunning() {
            if offlineCommands.contains(invocation.command) {
                return Output.render([.bare("autoweb is not running")], ok: true, error: nil, mode: mode)
            }
            if let problem = host.launch() { return .failure(problem) }
        }

        guard let response = host.send(request, waitSeconds(request)) else {
            return .failure("no response from Autoweb \(files.appLocation)")
        }

        // Defense in depth: a page can echo a secret back (an error message, a field's value in a snapshot).
        let redactor = SecretRedactor(secrets)
        var sections = redactor.hide(in: response.sections)
        guard response.ok else {
            return Output.render(sections, ok: false, error: response.error.map { redactor.hide(in: $0) }, mode: mode)
        }

        do {
            if let path = response.artifactPath, let shown = try files.collect(artifact: path) {
                for i in sections.indices { sections[i].text = sections[i].text.replacingOccurrences(of: path, with: shown) }
            }
            if savesAnswer, let answer = sections.firstIndex(where: { !$0.context }) {
                let shown = try files.saveAnswer(Output.trimmed(sections[answer].text) + "\n")
                sections[answer] = Section(sections[answer].title ?? "Result", shown, key: sections[answer].key)
                // -o saves everything; the caps below are for what an agent reads.
                return Output.render(sections, ok: true, error: nil, mode: mode)
            }
        } catch { return .failure("\(error)") }

        // A batch's answers are its summary and its last step's answer; each gets the cap.
        let answers = invocation.command == "batch" ? Array(sections.indices.filter { !sections[$0].context })
            : Array(sections.indices.first { !sections[$0].context }.map { [$0] } ?? [])
        for answer in answers {
            switch invocation.command {
            case "snapshot", "find": sections[answer].text = Output.capSnapshot(sections[answer].text)
            default: if mode != .json { sections[answer].text = Output.capMarkdown(sections[answer].text) }
            }
        }
        return Output.render(sections, ok: true, error: nil, mode: mode)
    }

    /// Reads, parses and checks every step, reads each step's secret and stages its files, so nothing reaches the app
    /// unless the whole batch can run. Returns the steps' requests, and every secret to hide.
    static func batchSteps(_ invocation: Invocation, defaultWorkspace: String, files: CLIFileBridge) throws -> ([Request], Set<String>) {
        var steps = try Batch.invocations(Batch.parse(files.batchInput(invocation)), batch: invocation)
        var secrets: Set<String> = []
        for index in steps.indices {
            do {
                secrets.formUnion(try bindSecrets(&steps[index], secret: try files.secret(for: steps[index])))
                if try files.prepare(&steps[index]) {
                    throw Failure("-o on \(steps[index].command) saves its answer to a file; run that command on its own")
                }
            } catch {
                throw Failure("batch step \(index + 1): \(error)")
            }
        }
        return (steps.map { $0.request(defaultWorkspace: defaultWorkspace) }, secrets)
    }

    /// Puts the secret where its command reads it and returns every value to hide from the reply: the secret, an
    /// inline password, and the Basic `Authorization` value a password becomes. A proxy URL's password moves to an
    /// option, because the app's command log keeps arguments.
    static func bindSecrets(_ invocation: inout Invocation, secret: String?) throws -> Set<String> {
        var secrets: Set<String> = []
        func addBasic(user: String?, password: String) {
            secrets.insert(password)
            if let user { secrets.insert(Data("\(user):\(password)".utf8).base64EncodedString()) }
        }
        if let secret {
            secrets.insert(secret)
            switch invocation.command {
            case "fill", "storage set":
                invocation.args.append(secret)
                invocation.options["secret"] = ""
            case "open", "goto": invocation.options["basic-auth-password"] = secret
            default: invocation.options["proxy-password"] = secret
            }
        }
        if let password = invocation.options["basic-auth-password"] {
            addBasic(user: invocation.options["basic-auth-user"], password: password)
        }

        let isConfigProxy = invocation.command == "config set" && invocation.args.count >= 2 && invocation.args[0] == "proxy"
            && invocation.args[1].lowercased() != "direct"
        guard invocation.command == "profile proxy set" || isConfigProxy else { return secrets }
        var spec = try ProxySpec.parse(invocation.args[1])
        if let inline = spec.password {
            guard invocation.options["proxy-password"] == nil else {
                throw Failure("the proxy URL has a password and --secret-cmd/--secret-file gives another; use one")
            }
            invocation.options["proxy-password"] = inline
        }
        spec.password = invocation.options["proxy-password"]
        try spec.validate()
        if let password = spec.password { addBasic(user: spec.username, password: password) }
        invocation.args[1] = ProxySpec(kind: spec.kind, host: spec.host, port: spec.port, username: spec.username).description
        return secrets
    }

    /// Copies media bytes into a fresh 0600 file in `folder`, named so its extension still gives the type.
    static func stageMedia(_ data: Data, name: String, in folder: URL) throws -> (dir: URL, path: String) {
        let dir = folder.appendingPathComponent("media-\(UUID().uuidString)")
        try PrivateFile.createDirectory(dir)
        let path = dir.appendingPathComponent(RemotePolicy.safeFileName(name, fallback: "media")).path
        try PrivateFile.write(data, toPath: path)
        return (dir, path)
    }
}

/// The local CLI's files: paths resolve against the caller's working directory, `-o` text is written here, and
/// `media set` copies the file into the root's staging folder for the app.
public final class LocalFileBridge: CLIFileBridge {
    let cwd: URL
    let paths: Autoweb.Paths
    let stagingFolder: URL
    public let appLocation: String
    public let versionSuffix = ""
    private var answerPath: String?
    private var staged: [URL] = []

    public init(cwd: URL, paths: Autoweb.Paths) {
        self.cwd = cwd
        self.paths = paths
        self.stagingFolder = paths.stagingFolder
        self.appLocation = "on \(paths.socket)"
    }

    func absolute(_ path: String) -> String { PrivateFile.resolve(path, relativeTo: cwd) }

    // Secrets are read here so the app never needs the caller's environment (a password manager's agent or session).
    public func secret(for invocation: Invocation) throws -> String? {
        if let command = invocation.secretCommand { return try SecretSource.read(command: command) }
        if let file = invocation.secretFile { return try SecretSource.read(file: absolute(file)) }
        return nil
    }

    // The CLI writes text answers itself, so the app never needs access to the caller's folders (each new folder would
    // otherwise raise a macOS privacy prompt for Autoweb.app). Binary output goes to a path the app is given.
    public func prepare(_ invocation: inout Invocation) throws -> Bool {
        var answer = invocation.out.map(absolute)
        switch invocation.command {
        case "screenshot", "download", "dashboard":
            if let path = answer { invocation.options["out"] = path }
            answer = nil
        case "pdf", "net export":
            if let path = answer ?? invocation.args.first.map(absolute) { invocation.options["out"] = path }
            invocation.args = []
            answer = nil
        case "video start":
            if let path = answer ?? invocation.args.first.map(absolute) { invocation.options["out"] = path }
            invocation.args = []
            answer = nil
        case "state save":
            if answer == nil, let file = invocation.args.first { answer = absolute(file) }
            invocation.args = []
        case "state load":
            let file = absolute(invocation.args[0])
            guard let data = FileManager.default.contents(atPath: file) else { throw Failure("cannot read \(file)") }
            invocation.args = [String(decoding: data, as: UTF8.self)]
        case "upload":
            let files = invocation.args.dropFirst().map(absolute)
            for file in files where !FileManager.default.isReadableFile(atPath: file) { throw Failure("no such file: \(file)") }
            invocation.args = [invocation.args[0]] + files
        case "ext load":
            invocation.args = [absolute(invocation.args[0])]
        case "media set" where invocation.args[0] != "pattern":
            let file = absolute(invocation.args[0])
            let mime = try MediaFile.mimeType(of: file)
            try MediaFile.applyKind(mime: mime, to: &invocation.options)
            let data = try PrivateFile.read(file, maxBytes: MediaFile.maxBytes, followLinks: true)
            let copy = try CLIRunner.stageMedia(data, name: (file as NSString).lastPathComponent, in: stagingFolder)
            staged.append(copy.dir)
            invocation.args = [file]
            invocation.options[MediaFile.stagedOption] = copy.path
        default:
            break
        }
        answerPath = answer
        return answer != nil
    }

    public func saveAnswer(_ text: String) throws -> String {
        guard let path = answerPath else { throw Failure("no file for the answer") }
        do { try PrivateFile.write(Data(text.utf8), toPath: path) } catch { throw Failure("cannot write \(path): \(error)") }
        return path
    }

    /// The app wrote it where the caller asked, or in the root; the reply already names it.
    public func collect(artifact path: String) throws -> String? { nil }

    public func cleanUp() {
        for dir in staged { try? FileManager.default.removeItem(at: dir) }
        staged = []
    }

    public func batchInput(_ invocation: Invocation) throws -> String {
        let data: Data
        if let file = invocation.args.first, file != "-" {
            data = try PrivateFile.read(absolute(file), maxBytes: Batch.maxBytes, followLinks: true)
        } else {
            data = (try? FileHandle.standardInput.read(upToCount: Batch.maxBytes + 1)) ?? Data()
        }
        guard data.count <= Batch.maxBytes else { throw Failure("batch input is larger than \(Batch.maxBytes / 1024) KB") }
        return String(decoding: data, as: UTF8.self)
    }
}
