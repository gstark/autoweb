import Foundation

/// Wire types for `autoweb serve`: the loopback HTTP bridge that Tailscale Serve exposes to remote VMs.
public struct RemoteFile: Codable, Sendable, Equatable {
    public var name: String
    public var data: String
    /// Stands in for the file's path in the reply when the client gave no `-o`; the client swaps in where it saved it.
    public var placeholder: String?

    public init(name: String, data: String, placeholder: String? = nil) {
        self.name = name
        self.data = data
        self.placeholder = placeholder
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

    init(_ rendered: Output.Rendered, file: RemoteFile? = nil, outputText: String? = nil) {
        self.init(ok: rendered.exitCode == 0, stdout: rendered.stdout, stderr: rendered.stderr, exitCode: Int(rendered.exitCode),
                  file: file, outputText: outputText)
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
        "video pause",
        "video resume",
        "video stop",
        "video status",
    ]

    public static func validate(_ invocation: Invocation) throws {
        if blockedCommands.contains(invocation.command) {
            throw Failure("'\(invocation.command)' is not available to remote clients")
        }
        if invocation.command == "config set" || invocation.command == "config unset", invocation.options["global"] != nil {
            throw Failure("remote clients cannot change --global settings; omit --global to configure a workspace")
        }
        // The client reads the secret and sends its value; the host never runs a client's command or reads its path.
        if invocation.secretCommand != nil || invocation.secretFile != nil {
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

    /// `host`, `host:port`, `[v6]:port`, or a bare IPv6 address, which has more than one colon and no port.
    static func stripPort(from host: String) -> String {
        if host.hasPrefix("[") {
            if let end = host.firstIndex(of: "]") { return String(host[host.index(after: host.startIndex)..<end]) }
            return host
        }
        if host.filter({ $0 == ":" }).count > 1 { return host }
        if let colon = host.lastIndex(of: ":") { return String(host[..<colon]) }
        return host
    }
}

/// Runs remote CLI requests through `CLIRunner`, with a `RemoteFileBridge` in place of the caller's disk.
public enum RemoteBridge {
    public static let defaultPort: UInt16 = 19415
    public static let defaultService = "svc:autoweb"
    public static let launchAgentLabel = "com.gstark.autoweb.serve"
    /// Large enough for a 25 MB `media set` upload (base64 expands ~33%) plus JSON framing.
    public static let maxHTTPBodyBytes = 36 << 20
    public static let maxHeaderBytes = 64 << 10
    /// The largest file sent back to a client (a screenshot, a PDF, a download). A bigger download stays on the host.
    public static let maxFileBytes = 64 << 20

    public typealias Backend = @Sendable (_ request: Request, _ timeout: Int) -> Response?
    public typealias Availability = @Sendable () -> Bool

    /// Runs one remote CLI invocation, returning the exact formatted stdout/stderr/exitCode and any file.
    public static func execute(
        _ exec: RemoteExecRequest,
        downloadsRoot: URL = Autoweb.paths.downloadsFolder,
        stagingFolder: URL = Autoweb.paths.stagingFolder,
        isRunning: @escaping Availability = { true },
        launch: @escaping @Sendable () -> String? = { nil },
        backend: @escaping Backend
    ) -> RemoteExecResponse {
        execute(exec, downloadsRoot: downloadsRoot, stagingFolder: stagingFolder,
                host: CLIHost(isRunning: isRunning, launch: launch, send: backend))
    }

    static func execute(_ exec: RemoteExecRequest, downloadsRoot: URL, stagingFolder: URL, host: CLIHost) -> RemoteExecResponse {
        var invocation: Invocation
        do {
            switch try CLIParser.parse(exec.argv, externalSecretPresent: exec.secret != nil) {
            case .help(let topic): return RemoteExecResponse(CLIRunner.help(topic))
            case .run(let run): invocation = run
            }
            try RemotePolicy.validate(invocation)
        } catch {
            return RemoteExecResponse(.failure("\(error)"))
        }
        if exec.instant == true { invocation.instant = true }

        let files = RemoteFileBridge(exec, downloadsRoot: downloadsRoot, stagingFolder: stagingFolder)
        let defaultWorkspace = exec.defaultWorkspace.flatMap { $0.isEmpty ? nil : $0 } ?? "default"
        let rendered = CLIRunner.run(invocation, defaultWorkspace: defaultWorkspace, host: host, files: files)
        return RemoteExecResponse(rendered, file: rendered.exitCode == 0 ? files.file : nil,
                                  outputText: rendered.exitCode == 0 ? files.outputText : nil)
    }
}

/// A remote client's files: its uploads are staged in a private folder under the root, the app writes output files
/// there too, and what it wrote goes back in the reply. A remote caller never names a host path.
final class RemoteFileBridge: CLIFileBridge {
    let exec: RemoteExecRequest
    let downloadsRoot: URL
    let stagingFolder: URL
    let versionSuffix = " (remote)"
    let appLocation = "on the host"
    private(set) var file: RemoteFile?
    private(set) var outputText: String?
    private var stagingDir: URL?
    /// Output paths this bridge chose for the app; only these, or a managed download, go back to the client.
    private var stagedOutputs: Set<String> = []

    init(_ exec: RemoteExecRequest, downloadsRoot: URL, stagingFolder: URL) {
        self.exec = exec
        self.downloadsRoot = downloadsRoot
        self.stagingFolder = stagingFolder
    }

    func secret(for invocation: Invocation) throws -> String? { exec.secret }

    private func makeStagingDir() throws -> URL {
        if let stagingDir { return stagingDir }
        let dir = stagingFolder.appendingPathComponent("remote-\(UUID().uuidString)")
        try PrivateFile.createDirectory(dir)
        stagingDir = dir
        return dir
    }

    /// A fresh subfolder per file, so two uploads with one name cannot collide.
    private func stage(_ data: Data?, name: String) throws -> String {
        let slot = try makeStagingDir().appendingPathComponent(UUID().uuidString)
        try PrivateFile.createDirectory(slot)
        let path = slot.appendingPathComponent(name).path
        if let data { try PrivateFile.write(data, toPath: path) } else { stagedOutputs.insert(path) }
        return path
    }

    private func outName(fallback: String) -> String {
        exec.outLabel.map { RemotePolicy.safeFileName($0, fallback: fallback) } ?? fallback
    }

    private func upload(_ index: Int, for what: String) throws -> (name: String, data: Data) {
        guard let uploads = exec.uploads, uploads.indices.contains(index), let data = Data(base64Encoded: uploads[index].data) else {
            throw Failure("remote \(what) requires file contents from the client")
        }
        return (uploads[index].name, data)
    }

    func prepare(_ invocation: inout Invocation) throws -> Bool {
        // Never allow remote callers to pick arbitrary host output paths.
        invocation.out = nil
        invocation.options.removeValue(forKey: "out")
        switch invocation.command {
        case "screenshot":
            let ext = Self.screenshotExtension(formatOption: invocation.options["format"], outLabel: exec.outLabel)
            invocation.options["out"] = try stage(nil, name: outName(fallback: "screenshot.\(ext)"))
        case "pdf":
            invocation.options["out"] = try stage(nil, name: outName(fallback: "page.pdf"))
            invocation.args = []
        case "net export":
            invocation.options["out"] = try stage(nil, name: outName(fallback: "network.har"))
            invocation.args = []
        case "dashboard" where invocation.options["hide"] == nil && exec.wantFile == true:
            invocation.options["out"] = try stage(nil, name: outName(fallback: "dashboard.png"))
        case "download" where exec.outLabel?.isEmpty == false:
            invocation.options["out"] = try stage(nil, name: outName(fallback: "download"))
        case "state save":
            invocation.args = []
        case "state load":
            invocation.args = [String(decoding: try upload(0, for: "state load").data, as: UTF8.self)]
        case "upload":
            let expected = invocation.args.count - 1
            guard exec.uploads?.count == expected else { throw Failure("remote upload requires file contents from the client") }
            var staged: [String] = []
            for index in 0..<expected {
                let item = try upload(index, for: "upload")
                staged.append(try stage(item.data, name: RemotePolicy.safeFileName(item.name, fallback: "upload-\(index)")))
            }
            invocation.args = [invocation.args[0]] + staged
        case "media set" where invocation.args.first != "pattern":
            let item = try upload(0, for: "media set")
            let name = RemotePolicy.safeFileName(item.name, fallback: "media")
            let mime = try MediaFile.mimeType(of: name)
            try MediaFile.checkSize(item.data.count, name: name)
            try MediaFile.applyKind(mime: mime, to: &invocation.options)
            invocation.args = [name]
            invocation.options[MediaFile.stagedOption] = try stage(item.data, name: name)
        default:
            break
        }
        return exec.wantOutputText == true && invocation.options["out"] == nil && invocation.command != "download"
    }

    func saveAnswer(_ text: String) throws -> String {
        outputText = text
        return exec.outLabel ?? "output"
    }

    func collect(artifact path: String) throws -> String? {
        let managed = !stagedOutputs.contains(path)
        guard !managed || Self.isInside(path: path, folder: downloadsRoot) else { return nil }
        let name = (path as NSString).lastPathComponent
        let data: Data
        do {
            data = try PrivateFile.read(path, maxBytes: RemoteBridge.maxFileBytes)
        } catch {
            throw Failure("could not send \(name) to the client: \(error)" + (managed ? "; it stays in the host's downloads folder" : ""))
        }
        if managed { try? FileManager.default.removeItem(atPath: path) }
        let placeholder = exec.outLabel == nil ? "autoweb-file-\(UUID().uuidString)" : nil
        file = RemoteFile(name: name, data: data.base64EncodedString(), placeholder: placeholder)
        return exec.outLabel ?? placeholder
    }

    func cleanUp() {
        if let stagingDir { try? FileManager.default.removeItem(at: stagingDir) }
        stagingDir = nil
    }

    private static func screenshotExtension(formatOption: String?, outLabel: String?) -> String {
        if let fmt = formatOption?.lowercased() {
            return (fmt == "jpeg" || fmt == "jpg") ? "jpg" : "png"
        }
        let ext = ((outLabel ?? "") as NSString).pathExtension.lowercased()
        return ext == "jpg" || ext == "jpeg" ? "jpg" : "png"
    }

    private static func isInside(path: String, folder: URL) -> Bool {
        let base = folder.standardizedFileURL.resolvingSymlinksInPath().path
        let target = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        return target.hasPrefix(base.hasSuffix("/") ? base : base + "/")
    }
}
