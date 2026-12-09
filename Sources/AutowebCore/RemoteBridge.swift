import Darwin
import Foundation

/// Wire types for `autoweb serve` — the loopback HTTP bridge that Tailscale Serve exposes to remote VMs.
public struct RemoteFile: Codable, Sendable, Equatable {
    public var name: String
    public var data: String

    public init(name: String, data: String) {
        self.name = name
        self.data = data
    }
}

public struct RemoteExecRequest: Codable, Sendable, Equatable {
    public var argv: [String]
    public var defaultWorkspace: String?
    public var uploads: [RemoteFile]?
    public var wantFile: Bool?
    public var wantOutputText: Bool?
    public var outLabel: String?
    public var instant: Bool?
    /// A secret read on the remote client (`--secret-cmd` / `--secret-file`) so the host never runs client commands.
    public var secret: String?

    public init(
        argv: [String],
        defaultWorkspace: String? = nil,
        uploads: [RemoteFile]? = nil,
        wantFile: Bool? = nil,
        wantOutputText: Bool? = nil,
        outLabel: String? = nil,
        instant: Bool? = nil,
        secret: String? = nil
    ) {
        self.argv = argv
        self.defaultWorkspace = defaultWorkspace
        self.uploads = uploads
        self.wantFile = wantFile
        self.wantOutputText = wantOutputText
        self.outLabel = outLabel
        self.instant = instant
        self.secret = secret
    }
}

public struct RemoteExecResponse: Codable, Sendable, Equatable {
    public var ok: Bool
    public var stdout: String
    public var stderr: String
    public var exitCode: Int
    public var file: RemoteFile?
    public var outputText: String?

    public init(ok: Bool, stdout: String = "", stderr: String = "", exitCode: Int = 0, file: RemoteFile? = nil, outputText: String? = nil) {
        self.ok = ok
        self.stdout = stdout
        self.stderr = stderr
        self.exitCode = exitCode
        self.file = file
        self.outputText = outputText
    }
}

public struct RemoteHealth: Codable, Sendable, Equatable {
    public var ok: Bool
    public var service: String
    public var version: String
    public var host: String
    public var protocolVersion: Int

    public init(ok: Bool = true, service: String = "autoweb", version: String = Autoweb.version, host: String, protocolVersion: Int = 1) {
        self.ok = ok
        self.service = service
        self.version = version
        self.host = host
        self.protocolVersion = protocolVersion
    }
}

/// Security policy for remote callers reaching Autoweb over the HTTP bridge.
public enum RemotePolicy {
    /// Commands a remote client may never run on the host Mac.
    public static let blockedCommands: Set<String> = [
        "quit",
        "ws close-all",
        "profile delete",
        "install cli",
        "install skill",
        "update check",
        "update install",
        "ext load",
        "ext remove",
        "serve start",
        "serve install",
        "serve uninstall",
        "serve status",
        "video start",
        "video stop",
        "video status",
    ]

    public static func validate(_ invocation: Invocation, hasClientSecret: Bool) throws {
        if blockedCommands.contains(invocation.command) {
            throw Failure("'\(invocation.command)' is not available to remote clients")
        }
        if (invocation.command == "config set" || invocation.command == "config unset"), invocation.options["global"] != nil {
            throw Failure("remote clients cannot change --global settings; omit --global to configure a workspace")
        }
        if !hasClientSecret, (invocation.secretCommand != nil || invocation.secretFile != nil) {
            throw Failure("run --secret-cmd and --secret-file on the client, not the remote host")
        }
    }

    /// Rejects browser cross-origin requests and untrusted Host headers (DNS rebinding protection).
    public static func validateHeaders(_ headers: [String: String]) -> String? {
        if let origin = headers["origin"], !origin.isEmpty {
            return "browser Origin requests are not allowed"
        }
        guard let rawHost = headers["host"], !rawHost.isEmpty else {
            return "missing Host header"
        }
        let host = stripPort(from: rawHost.lowercased())
        let allowed = host == "127.0.0.1"
            || host == "localhost"
            || host == "::1"
            || host == "autoweb"
            || host.hasSuffix(".ts.net")
        return allowed ? nil : "untrusted Host header: \(rawHost)"
    }

    public static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8), bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }

    /// Strips any directory components and leading dots so an uploaded filename can never escape a temp directory.
    public static func safeFileName(_ raw: String, fallback: String = "file") -> String {
        var name = (raw as NSString).lastPathComponent
        name = name.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\0", with: "")
        while name.hasPrefix(".") { name.removeFirst() }
        return name.isEmpty ? fallback : name
    }

    private static func stripPort(from host: String) -> String {
        if host.hasPrefix("[") {
            if let end = host.firstIndex(of: "]") { return String(host[host.index(after: host.startIndex)..<end]) }
            return host
        }
        if let colon = host.lastIndex(of: ":") { return String(host[..<colon]) }
        return host
    }
}

/// Executes parsed remote requests against an `Autoweb` backend (usually the local Unix socket) and serves them over HTTP.
public enum RemoteBridge {
    public static let defaultPort: UInt16 = 19415
    public static let defaultService = "svc:autoweb"
    public static let launchAgentLabel = "com.gstark.autoweb.serve"
    /// Large enough for a 25 MB `media set` upload (base64 expands ~33%) plus JSON framing.
    public static let maxHTTPBodyBytes = 36 << 20
    public static let maxHeaderBytes = 64 << 10

    public typealias Backend = @Sendable (_ request: Request, _ timeout: Int) -> Response?
    public typealias Availability = @Sendable () -> Bool

    /// Runs one remote CLI invocation against `backend`, returning the exact formatted stdout/stderr/exitCode and any file.
    public static func execute(
        _ exec: RemoteExecRequest,
        downloadsRoot: URL = Autoweb.paths.root.appendingPathComponent("downloads"),
        isRunning: Availability = { true },
        backend: Backend
    ) -> RemoteExecResponse {
        var argv = exec.argv
        if exec.secret != nil {
            argv.append(contentsOf: ["--secret-cmd", "<remote-secret>"])
        }
        let parsed: ParsedInvocation
        do {
            parsed = try CLIParser.parse(argv)
        } catch {
            return RemoteExecResponse(ok: false, stderr: "autoweb: \(error)\n", exitCode: 1)
        }

        var invocation: Invocation
        switch parsed {
        case .help(let topic):
            do {
                return RemoteExecResponse(ok: true, stdout: try CommandRegistry.help(topic) + "\n", exitCode: 0)
            } catch {
                return RemoteExecResponse(ok: false, stderr: "autoweb: \(error)\n", exitCode: 1)
            }
        case .run(let run):
            invocation = run
        }

        if exec.instant == true { invocation.instant = true }

        do {
            try RemotePolicy.validate(invocation, hasClientSecret: exec.secret != nil)
        } catch {
            return RemoteExecResponse(ok: false, stderr: "autoweb: \(error)\n", exitCode: 1)
        }

        if invocation.command == "version" {
            var sections = [Section("CLI", "autoweb \(Autoweb.version) (remote)")]
            if isRunning(), let reply = backend(invocation.request(defaultWorkspace: "default"), 5), reply.ok {
                sections.append(Section("App", Output.raw(reply.sections)))
            }
            return formatResponse(sections, invocation: invocation, ok: true, error: nil)
        }

        var secrets: Set<String> = []
        if let secret = exec.secret {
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
        if let password = invocation.options["basic-auth-password"] {
            secrets.insert(password)
        }

        let isConfigProxy = invocation.command == "config set" && invocation.args.count >= 2 && invocation.args[0] == "proxy"
            && invocation.args[1].lowercased() != "direct"
        if invocation.command == "profile proxy set" || isConfigProxy {
            var spec: ProxySpec
            do { spec = try ProxySpec.parse(invocation.args[1]) } catch {
                return RemoteExecResponse(ok: false, stderr: "autoweb: \(error)\n", exitCode: 1)
            }
            if let inline = spec.password {
                guard invocation.options["proxy-password"] == nil else {
                    return RemoteExecResponse(ok: false, stderr: "autoweb: the proxy URL has a password and --secret-cmd/--secret-file gives another; use one\n", exitCode: 1)
                }
                invocation.options["proxy-password"] = inline
                secrets.insert(inline)
            }
            spec.password = invocation.options["proxy-password"]
            do { try spec.validate() } catch {
                return RemoteExecResponse(ok: false, stderr: "autoweb: \(error)\n", exitCode: 1)
            }
            invocation.args[1] = ProxySpec(kind: spec.kind, host: spec.host, port: spec.port, username: spec.username).description
        }

        // Never allow remote callers to pick arbitrary host output paths.
        invocation.out = nil
        invocation.options.removeValue(forKey: "out")

        let fm = FileManager.default
        var tempDirs: [URL] = []
        defer {
            for dir in tempDirs { try? fm.removeItem(at: dir) }
        }
        func makeStagingDir() throws -> URL {
            let dir = fm.temporaryDirectory.appendingPathComponent("autoweb-remote-\(UUID().uuidString)")
            try PrivateFile.createDirectory(dir)
            tempDirs.append(dir)
            return dir
        }

        var stagedOutPath: String?
        var stagedOutName: String?
        var captureManagedDownload = false

        do {
            switch invocation.command {
            case "screenshot":
                let dir = try makeStagingDir()
                let ext = screenshotExtension(formatOption: invocation.options["format"], outLabel: exec.outLabel)
                let name = exec.outLabel.map { RemotePolicy.safeFileName($0, fallback: "screenshot.\(ext)") } ?? "screenshot.\(ext)"
                let target = dir.appendingPathComponent(name).path
                invocation.options["out"] = target
                stagedOutPath = target
                stagedOutName = name
            case "pdf":
                let dir = try makeStagingDir()
                let name = exec.outLabel.map { RemotePolicy.safeFileName($0, fallback: "page.pdf") } ?? "page.pdf"
                let target = dir.appendingPathComponent(name).path
                invocation.options["out"] = target
                invocation.args = []
                stagedOutPath = target
                stagedOutName = name
            case "dashboard":
                if invocation.options["hide"] == nil, exec.wantFile == true {
                    let dir = try makeStagingDir()
                    let name = exec.outLabel.map { RemotePolicy.safeFileName($0, fallback: "dashboard.png") } ?? "dashboard.png"
                    let target = dir.appendingPathComponent(name).path
                    invocation.options["out"] = target
                    stagedOutPath = target
                    stagedOutName = name
                }
            case "download":
                if let label = exec.outLabel, !label.isEmpty {
                    let dir = try makeStagingDir()
                    let name = RemotePolicy.safeFileName(label, fallback: "download")
                    let target = dir.appendingPathComponent(name).path
                    invocation.options["out"] = target
                    stagedOutPath = target
                    stagedOutName = name
                } else {
                    captureManagedDownload = true
                }
            case "state save":
                invocation.args = []
            case "state load":
                guard let upload = exec.uploads?.first, let data = Data(base64Encoded: upload.data) else {
                    throw Failure("remote state load requires file contents from the client")
                }
                invocation.args = [String(decoding: data, as: UTF8.self)]
            case "upload":
                let expected = invocation.args.count - 1
                guard let uploads = exec.uploads, !uploads.isEmpty, uploads.count == expected else {
                    throw Failure("remote upload requires file contents from the client")
                }
                let dir = try makeStagingDir()
                var staged: [String] = []
                for (index, item) in uploads.enumerated() {
                    guard let data = Data(base64Encoded: item.data) else {
                        throw Failure("invalid base64 data for upload \(item.name)")
                    }
                    let slot = dir.appendingPathComponent("f\(index)")
                    try PrivateFile.createDirectory(slot)
                    let fileURL = slot.appendingPathComponent(RemotePolicy.safeFileName(item.name, fallback: "upload-\(index)"))
                    try PrivateFile.write(data, toPath: fileURL.path)
                    staged.append(fileURL.path)
                }
                invocation.args = [invocation.args[0]] + staged
            case "media set" where invocation.args.first != "pattern":
                guard let upload = exec.uploads?.first, let data = Data(base64Encoded: upload.data) else {
                    throw Failure("remote media set requires file contents from the client")
                }
                let name = RemotePolicy.safeFileName(upload.name, fallback: "media")
                let types = ["mp4": "video/mp4", "m4v": "video/mp4", "webm": "video/webm", "mov": "video/quicktime", "ogv": "video/ogg",
                             "mp3": "audio/mpeg", "m4a": "audio/mp4", "wav": "audio/wav", "ogg": "audio/ogg", "oga": "audio/ogg", "opus": "audio/ogg"]
                guard let mime = types[(name as NSString).pathExtension.lowercased()] else {
                    throw Failure("media set takes pattern or a video or audio file (\(types.keys.sorted().joined(separator: ", "))), not \(name)")
                }
                guard data.count <= 25 << 20 else {
                    throw Failure("\(name) is \(data.count >> 20) MB; media set takes files up to 25 MB")
                }
                invocation.args = [name]
                invocation.options["data"] = "data:\(mime);base64,\(data.base64EncodedString())"
                if invocation.options["kind"] == nil { invocation.options["kind"] = mime.hasPrefix("audio/") ? "audio" : "both" }
                if invocation.options["kind"] == "pattern" {
                    throw Failure("--kind pattern is for media set pattern; a file gives video, audio or both")
                }
            default:
                break
            }
        } catch {
            return RemoteExecResponse(ok: false, stderr: "autoweb: \(error)\n", exitCode: 1)
        }

        let defaultWS = exec.defaultWorkspace.flatMap { $0.isEmpty ? nil : $0 } ?? "default"
        if !isRunning(), ["close", "ws close", "ws list"].contains(invocation.command) {
            return formatResponse([.bare("autoweb is not running")], invocation: invocation, ok: true, error: nil)
        }

        let waitSeconds = (invocation.timeout ?? (invocation.command == "ask" ? 600 : 120)) + 10
        let request = invocation.request(defaultWorkspace: defaultWS)
        guard let response = backend(request, waitSeconds) else {
            return RemoteExecResponse(ok: false, stderr: "autoweb: no response from Autoweb on the host\n", exitCode: 1)
        }

        let redactor = SecretRedactor(secrets)
        var sections = redactor.hide(in: response.sections)
        let error = response.error.map { redactor.hide(in: $0) }
        guard response.ok else {
            return formatResponse(sections, invocation: invocation, ok: false, error: error)
        }

        var returnedFile: RemoteFile?
        if let path = stagedOutPath, fm.fileExists(atPath: path), let data = fm.contents(atPath: path) {
            let fileName = stagedOutName ?? (path as NSString).lastPathComponent
            returnedFile = RemoteFile(name: fileName, data: data.base64EncodedString())
            let displayPath = exec.outLabel ?? fileName
            for i in sections.indices {
                sections[i].text = sections[i].text.replacingOccurrences(of: path, with: displayPath)
            }
        } else if captureManagedDownload,
                  let answer = sections.firstIndex(where: { !$0.context }),
                  let hostPath = extractSavedPath(from: sections[answer].text),
                  isInside(path: hostPath, folder: downloadsRoot),
                  let data = fm.contents(atPath: hostPath) {
            let fileName = (hostPath as NSString).lastPathComponent
            returnedFile = RemoteFile(name: fileName, data: data.base64EncodedString())
            try? fm.removeItem(atPath: hostPath)
            let displayPath = exec.outLabel ?? fileName
            sections[answer].text = sections[answer].text.replacingOccurrences(of: hostPath, with: displayPath)
        }

        var outputText: String?
        if exec.wantOutputText == true, returnedFile == nil, let answer = sections.firstIndex(where: { !$0.context }) {
            outputText = Output.trimmed(sections[answer].text) + "\n"
            let label = exec.outLabel ?? "output"
            sections[answer] = Section(sections[answer].title ?? "Result", label, key: sections[answer].key)
            var result = formatResponse(sections, invocation: invocation, ok: true, error: nil)
            result.outputText = outputText
            return result
        }

        if let answer = sections.firstIndex(where: { !$0.context }) {
            switch invocation.command {
            case "snapshot", "find": sections[answer].text = Output.capSnapshot(sections[answer].text)
            default: if !invocation.json { sections[answer].text = Output.capMarkdown(sections[answer].text) }
            }
        }
        var result = formatResponse(sections, invocation: invocation, ok: true, error: nil)
        result.file = returnedFile
        return result
    }

    private static func formatResponse(_ sections: [Section], invocation: Invocation, ok: Bool, error: String?) -> RemoteExecResponse {
        if invocation.json {
            return RemoteExecResponse(ok: ok, stdout: Output.json(sections, ok: ok, error: error) + "\n", exitCode: ok ? 0 : 1)
        }
        if !ok {
            let context = Output.markdown(sections)
            let text = (["Error: " + (error ?? "failed"), context].filter { !$0.isEmpty }.joined(separator: "\n") + "\n")
            return RemoteExecResponse(ok: false, stderr: text, exitCode: 1)
        }
        if invocation.raw {
            let notes = Output.rawNotes(sections).map { "autoweb: \($0)\n" }.joined()
            return RemoteExecResponse(ok: true, stdout: Output.raw(sections) + "\n", stderr: notes, exitCode: 0)
        }
        return RemoteExecResponse(ok: true, stdout: Output.markdown(sections) + "\n", exitCode: 0)
    }

    private static func screenshotExtension(formatOption: String?, outLabel: String?) -> String {
        if let fmt = formatOption?.lowercased() {
            return (fmt == "jpeg" || fmt == "jpg") ? "jpg" : "png"
        }
        if let outLabel {
            let ext = (outLabel as NSString).pathExtension.lowercased()
            if ext == "jpg" || ext == "jpeg" { return "jpg" }
        }
        return "png"
    }

    /// Parses `saved <path> (<bytes> bytes)...` from `Browser.download` output.
    static func extractSavedPath(from text: String) -> String? {
        guard text.hasPrefix("saved ") else { return nil }
        let rest = text.dropFirst("saved ".count)
        guard let paren = rest.range(of: " (") else { return nil }
        return String(rest[..<paren.lowerBound])
    }

    private static func isInside(path: String, folder: URL) -> Bool {
        let base = folder.standardizedFileURL.resolvingSymlinksInPath().path
        let target = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        return target.hasPrefix(base.hasSuffix("/") ? base : base + "/")
    }
}

/// Minimal loopback-only HTTP/1.1 server for `autoweb serve`.
public final class RemoteBridgeServer: @unchecked Sendable {
    public struct Config: Sendable {
        public var port: UInt16
        public var token: String?
        public var allowedUsers: Set<String>
        public var hostName: String
        public var downloadsRoot: URL
        public var isRunning: RemoteBridge.Availability
        public var backend: RemoteBridge.Backend

        public init(
            port: UInt16 = RemoteBridge.defaultPort,
            token: String? = nil,
            allowedUsers: Set<String> = [],
            hostName: String = ProcessInfo.processInfo.hostName,
            downloadsRoot: URL = Autoweb.paths.root.appendingPathComponent("downloads"),
            isRunning: @escaping RemoteBridge.Availability = { true },
            backend: @escaping RemoteBridge.Backend
        ) {
            self.port = port
            self.token = token
            self.allowedUsers = allowedUsers
            self.hostName = hostName
            self.downloadsRoot = downloadsRoot
            self.isRunning = isRunning
            self.backend = backend
        }
    }

    public let port: UInt16
    private let listenFD: Int32
    private let config: Config
    private let lock = NSLock()
    private var stopped = false

    public init(config: Config) throws {
        self.config = config
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw Failure("cannot create TCP socket: \(String(cString: strerror(errno)))")
        }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = config.port.bigEndian

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard bound, listen(fd, 64) == 0 else {
            let code = errno
            close(fd)
            throw Failure("cannot listen on 127.0.0.1:\(config.port): \(String(cString: strerror(code)))")
        }

        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        self.port = UInt16(bigEndian: actual.sin_port)
        self.listenFD = fd
    }

    public func start() {
        Thread.detachNewThread { [weak self] in
            self?.acceptLoop()
        }
    }

    public func stop() {
        let already: Bool = lock.withLock {
            let was = stopped
            stopped = true
            return was
        }
        guard !already else { return }
        shutdown(listenFD, SHUT_RDWR)
        close(listenFD)
    }

    deinit {
        stop()
    }

    private func isStopped() -> Bool {
        lock.withLock { stopped }
    }

    private func acceptLoop() {
        while !isStopped() {
            let client = accept(listenFD, nil, nil)
            if client < 0 {
                if isStopped() { return }
                usleep(10_000)
                continue
            }
            var one: Int32 = 1
            guard setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                close(client)
                continue
            }
            DispatchQueue.global().async { [config] in
                defer { close(client) }
                Self.handleConnection(client, config: config)
            }
        }
    }

    private struct HTTPRequest {
        var method: String
        var path: String
        var headers: [String: String]
        var body: Data
    }

    private static func handleConnection(_ fd: Int32, config: Config) {
        let parsed = readHTTPRequest(fd)
        switch parsed {
        case .error(let status, let message):
            sendJSONError(fd, status: status, message: message)
            return
        case .ok(let req):
            if let problem = RemotePolicy.validateHeaders(req.headers) {
                sendJSONError(fd, status: 403, message: problem)
                return
            }

            let path = req.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? req.path

            switch (req.method, path) {
            case ("GET", "/v1/health"):
                let health = RemoteHealth(host: config.hostName)
                let data = (try? JSONEncoder().encode(health)) ?? Data()
                sendResponse(fd, status: 200, contentType: "application/json; charset=utf-8", body: data)

            case ("GET", "/v1/cli"):
                sendResponse(fd, status: 200, contentType: "text/x-python; charset=utf-8", body: Data(RemoteCLI.script.utf8))

            case ("GET", "/v1/skill"):
                sendResponse(fd, status: 200, contentType: "text/markdown; charset=utf-8", body: Data(SkillContent.markdown.utf8))

            case ("POST", "/v1/exec"):
                if let token = config.token, !token.isEmpty {
                    let expected = "Bearer \(token)"
                    let actual = req.headers["authorization"] ?? ""
                    guard RemotePolicy.constantTimeEqual(actual, expected) else {
                        sendJSONError(fd, status: 401, message: "missing or invalid bearer token")
                        return
                    }
                }
                if !config.allowedUsers.isEmpty {
                    let user = (req.headers["tailscale-user-login"] ?? "").lowercased()
                    guard !user.isEmpty, config.allowedUsers.contains(user) else {
                        sendJSONError(fd, status: 403, message: "Tailscale user is not authorized")
                        return
                    }
                }
                guard let exec = try? JSONDecoder().decode(RemoteExecRequest.self, from: req.body) else {
                    sendJSONError(fd, status: 400, message: "malformed JSON request")
                    return
                }
                let result = RemoteBridge.execute(
                    exec,
                    downloadsRoot: config.downloadsRoot,
                    isRunning: config.isRunning,
                    backend: config.backend
                )
                let data = (try? JSONEncoder().encode(result)) ?? Data()
                sendResponse(fd, status: 200, contentType: "application/json; charset=utf-8", body: data)

            default:
                sendJSONError(fd, status: 404, message: "not found")
            }
        }
    }

    private enum ReadResult {
        case ok(HTTPRequest)
        case error(Int, String)
    }

    private static func readHTTPRequest(_ fd: Int32) -> ReadResult {
        var tv = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        let separator = Data([13, 10, 13, 10]) // \r\n\r\n
        var headerEnd: Range<Data.Index>?

        while headerEnd == nil {
            let n = read(fd, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                return .error(408, "request timed out")
            }
            if n == 0 { return .error(400, "unexpected end of request") }
            buffer.append(chunk, count: n)
            if let range = buffer.range(of: separator) {
                headerEnd = range
                break
            }
            if buffer.count > RemoteBridge.maxHeaderBytes {
                return .error(431, "request headers too large")
            }
        }

        guard let range = headerEnd else { return .error(400, "malformed HTTP headers") }
        let headerText = String(decoding: buffer[..<range.lowerBound], as: UTF8.self)
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return .error(400, "missing request line") }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return .error(400, "malformed request line") }
        let method = String(parts[0])
        let path = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = val
        }

        if let te = headers["transfer-encoding"], te.lowercased().contains("chunked") {
            return .error(411, "chunked transfer encoding is not supported; send Content-Length")
        }

        let contentLength: Int
        if let rawLen = headers["content-length"] {
            guard let parsed = Int(rawLen), parsed >= 0 else { return .error(400, "invalid Content-Length") }
            guard parsed <= RemoteBridge.maxHTTPBodyBytes else { return .error(413, "request body too large") }
            contentLength = parsed
        } else {
            contentLength = 0
        }

        var body = Data(buffer[range.upperBound...])
        while body.count < contentLength {
            let remaining = contentLength - body.count
            let n = read(fd, &chunk, min(chunk.count, remaining))
            if n < 0 {
                if errno == EINTR { continue }
                return .error(408, "request body timed out")
            }
            if n == 0 { return .error(400, "truncated request body") }
            body.append(chunk, count: n)
        }
        if body.count > contentLength {
            body = body.prefix(contentLength)
        }
        return .ok(HTTPRequest(method: method, path: path, headers: headers, body: body))
    }

    private static func sendJSONError(_ fd: Int32, status: Int, message: String) {
        let body = (try? JSONSerialization.data(withJSONObject: ["ok": false, "error": message])) ?? Data()
        sendResponse(fd, status: status, contentType: "application/json; charset=utf-8", body: body)
    }

    private static func sendResponse(_ fd: Int32, status: Int, contentType: String, body: Data) {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 400: reason = "Bad Request"
        case 401: reason = "Unauthorized"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        case 408: reason = "Request Timeout"
        case 411: reason = "Length Required"
        case 413: reason = "Payload Too Large"
        case 431: reason = "Request Header Fields Too Large"
        default: reason = "Error"
        }
        let header = "HTTP/1.1 \(status) \(reason)\r\n"
            + "Content-Type: \(contentType)\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Connection: close\r\n"
            + "X-Content-Type-Options: nosniff\r\n"
            + "\r\n"
        var tv = timeval(tv_sec: 30, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        SocketClient.writeAll(fd, Data(header.utf8))
        SocketClient.writeAll(fd, body)
    }
}
