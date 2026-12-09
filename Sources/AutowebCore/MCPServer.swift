import Darwin
import Foundation

/// Native stdio Model Context Protocol (MCP) server exposing Autoweb's browser commands as structured MCP tools.
///
/// Transport: newline-delimited JSON-RPC 2.0 over stdin/stdout (stdout is strictly JSON-RPC lines; diagnostics go to
/// stderr only). Constructed with an injectable `execute` closure for host-free unit tests, or backed by `CLIHost` and
/// `LocalFileBridge` in production (`autoweb mcp`).
public final class MCPServer: Sendable {
    public typealias RequestExecutor = @Sendable (Request) -> Response

    public static let defaultProtocolVersion = "2024-11-05"
    public static let supportedProtocolVersions: Set<String> = ["2024-11-05", "2025-03-26", "2025-06-18"]
    /// Inline MCP image content blocks are attached for PNG/JPEG artifacts up to 10 MB.
    public static let maxInlineImageBytes = 10 * 1024 * 1024
    /// Upper bound on one incoming JSON-RPC line.
    public static let maxLineBytes = Autoweb.maxRequestBytes

    private static let excludedExactCommands: Set<String> = [
        "mcp", "help", "quit", "ws close-all", "profile delete", "batch",
    ]
    private static let excludedPrefixes: [String] = [
        "install ", "update ", "serve ",
    ]
    private static let imageArtifactCommands: Set<String> = [
        "screenshot", "dashboard",
    ]
    private static let globalParameterNames: Set<String> = [
        "workspace", "profile", "instant", "timeout", "out", "args",
    ]

    struct NamedArg: Sendable {
        let name: String
        let required: Bool
    }

    struct ToolEntry: Sendable {
        let toolName: String
        let spec: CommandSpec
        let namedArgs: [NamedArg]
        let allowedKeys: Set<String>
    }

    private struct ExecutionOutcome: Sendable {
        var response: Response
        var savedAnswer: Bool = false
    }

    private let defaultWorkspace: String
    private let defaultProfile: String?
    private let defaultInstant: Bool
    private let defaultTimeout: Int?
    private let tools: [ToolEntry]
    private let toolsByName: [String: ToolEntry]
    private let executeInvocation: @Sendable (Invocation, String) -> ExecutionOutcome

    /// Testable initializer using an injected `Request -> Response` executor without launching Autoweb or touching CEF.
    public init(
        defaultWorkspace: String = "default",
        defaultProfile: String? = nil,
        defaultInstant: Bool = false,
        defaultTimeout: Int? = nil,
        execute: @escaping RequestExecutor
    ) {
        self.defaultWorkspace = defaultWorkspace
        self.defaultProfile = defaultProfile
        self.defaultInstant = defaultInstant
        self.defaultTimeout = defaultTimeout
        let built = Self.buildTools()
        self.tools = built
        self.toolsByName = Dictionary(uniqueKeysWithValues: built.map { ($0.toolName, $0) })
        self.executeInvocation = { rawInvocation, workspace in
            var invocation = rawInvocation
            let secrets: Set<String>
            do {
                let secret: String?
                if let cmd = invocation.secretCommand {
                    secret = try SecretSource.read(command: cmd)
                } else if let file = invocation.secretFile {
                    secret = try SecretSource.read(file: file)
                } else {
                    secret = nil
                }
                secrets = try CLIRunner.bindSecrets(&invocation, secret: secret)
            } catch {
                return ExecutionOutcome(response: .failure("\(error)"))
            }
            let response = execute(invocation.request(defaultWorkspace: workspace))
            return ExecutionOutcome(response: Self.redact(response, secrets: secrets))
        }
    }

    /// Production initializer using the same `CLIHost` and `LocalFileBridge` transport as the local CLI.
    public init(
        defaultWorkspace: String = "default",
        defaultProfile: String? = nil,
        defaultInstant: Bool = false,
        defaultTimeout: Int? = nil,
        host: CLIHost,
        cwd: URL,
        paths: Autoweb.Paths
    ) {
        self.defaultWorkspace = defaultWorkspace
        self.defaultProfile = defaultProfile
        self.defaultInstant = defaultInstant
        self.defaultTimeout = defaultTimeout
        let built = Self.buildTools()
        self.tools = built
        self.toolsByName = Dictionary(uniqueKeysWithValues: built.map { ($0.toolName, $0) })
        self.executeInvocation = { rawInvocation, workspace in
            var invocation = rawInvocation
            let files = LocalFileBridge(cwd: cwd, paths: paths)
            defer { files.cleanUp() }

            if invocation.command == "version" {
                var sections = [Section("CLI", "autoweb \(Autoweb.version)\(files.versionSuffix)")]
                if host.isRunning(),
                   let reply = host.send(invocation.request(defaultWorkspace: workspace), 5),
                   reply.ok {
                    sections.append(Section("App", Output.raw(reply.sections)))
                }
                return ExecutionOutcome(response: Response(ok: true, sections: sections))
            }

            let secrets: Set<String>
            let savesAnswer: Bool
            do {
                secrets = try CLIRunner.bindSecrets(&invocation, secret: try files.secret(for: invocation))
                savesAnswer = try files.prepare(&invocation)
            } catch {
                return ExecutionOutcome(response: .failure("\(error)"))
            }

            if !host.isRunning() {
                if CLIRunner.offlineCommands.contains(invocation.command) {
                    return ExecutionOutcome(response: Response(ok: true, sections: [.bare("autoweb is not running")]))
                }
                if let problem = host.launch() {
                    return ExecutionOutcome(response: .failure(problem))
                }
            }

            guard let rawResponse = host.send(invocation.request(defaultWorkspace: workspace), CLIRunner.waitSeconds(invocation.request(defaultWorkspace: workspace))) else {
                return ExecutionOutcome(response: .failure("no response from Autoweb \(files.appLocation)"))
            }

            var response = Self.redact(rawResponse, secrets: secrets)
            guard response.ok else {
                return ExecutionOutcome(response: response)
            }

            do {
                if let path = response.artifactPath, let shown = try files.collect(artifact: path) {
                    for i in response.sections.indices {
                        response.sections[i].text = response.sections[i].text.replacingOccurrences(of: path, with: shown)
                    }
                }
                if savesAnswer, let answer = response.sections.firstIndex(where: { !$0.context }) {
                    let shown = try files.saveAnswer(Output.trimmed(response.sections[answer].text) + "\n")
                    response.sections[answer] = Section(response.sections[answer].title ?? "Result", shown, key: response.sections[answer].key)
                    return ExecutionOutcome(response: response, savedAnswer: true)
                }
            } catch {
                return ExecutionOutcome(response: .failure("\(error)"))
            }

            return ExecutionOutcome(response: response)
        }
    }

    /// Runs the stdio MCP server loop on `STDIN_FILENO` / `STDOUT_FILENO` until stdin reaches EOF.
    public static func runStdio(
        defaultWorkspace: String = "default",
        defaultProfile: String? = nil,
        defaultInstant: Bool = false,
        defaultTimeout: Int? = nil,
        host: CLIHost,
        cwd: URL,
        paths: Autoweb.Paths
    ) {
        Darwin.signal(SIGPIPE, SIG_IGN)
        let server = MCPServer(
            defaultWorkspace: defaultWorkspace,
            defaultProfile: defaultProfile,
            defaultInstant: defaultInstant,
            defaultTimeout: defaultTimeout,
            host: host,
            cwd: cwd,
            paths: paths
        )
        server.serve(inputFD: STDIN_FILENO, outputFD: STDOUT_FILENO)
    }

    /// Reads newline-delimited JSON-RPC 2.0 lines from `inputFD` and writes responses to `outputFD` until EOF.
    public func serve(inputFD: Int32, outputFD: Int32) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        var discardingOversized = false

        func writeResponse(_ line: String) -> Bool {
            var payload = Data(line.utf8)
            payload.append(10)
            return POSIXIO.writeAllReturningErrno(fd: outputFD, data: payload) == nil
        }

        while true {
            let n = Darwin.read(inputFD, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                return
            }
            if n == 0 {
                if discardingOversized {
                    _ = writeResponse(encodeError(id: NSNull(), code: -32600, message: "Request line exceeds \(Self.maxLineBytes) bytes"))
                    return
                }
                if !buffer.isEmpty {
                    let line = String(decoding: buffer, as: UTF8.self)
                    if let reply = handleLine(line) {
                        _ = writeResponse(reply)
                    }
                }
                return
            }

            var start = 0
            while start < n {
                if let nl = chunk[start..<n].firstIndex(of: 10) {
                    if discardingOversized {
                        discardingOversized = false
                        buffer.removeAll(keepingCapacity: true)
                        if !writeResponse(encodeError(id: NSNull(), code: -32600, message: "Request line exceeds \(Self.maxLineBytes) bytes")) {
                            return
                        }
                    } else {
                        let segmentLen = nl - start
                        if buffer.count + segmentLen > Self.maxLineBytes {
                            buffer.removeAll(keepingCapacity: true)
                            if !writeResponse(encodeError(id: NSNull(), code: -32600, message: "Request line exceeds \(Self.maxLineBytes) bytes")) {
                                return
                            }
                        } else {
                            buffer.append(contentsOf: chunk[start..<nl])
                            let line = String(decoding: buffer, as: UTF8.self)
                            buffer.removeAll(keepingCapacity: true)
                            if let reply = handleLine(line), !writeResponse(reply) {
                                return
                            }
                        }
                    }
                    start = nl + 1
                } else {
                    if !discardingOversized {
                        let remaining = n - start
                        if buffer.count + remaining > Self.maxLineBytes {
                            discardingOversized = true
                            buffer.removeAll(keepingCapacity: true)
                        } else {
                            buffer.append(contentsOf: chunk[start..<n])
                        }
                    }
                    break
                }
            }
        }
    }

    /// Processes a single JSON-RPC 2.0 line and returns the serialized JSON-RPC response line, or `nil` for
    /// notifications and blank lines.
    public func handleLine(_ rawLine: String) -> String? {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: Data(trimmed.utf8), options: [.fragmentsAllowed])
        } catch {
            return encodeError(id: NSNull(), code: -32700, message: "Parse error: \(error.localizedDescription)")
        }

        guard let message = parsed as? [String: Any] else {
            return encodeError(id: NSNull(), code: -32600, message: "Invalid Request: expected JSON object")
        }

        let hasID = message.keys.contains("id")
        let idValue: Any = message["id"] ?? NSNull()
        let responseID: Any = Self.isValidID(idValue) ? idValue : NSNull()

        if let version = message["jsonrpc"] {
            guard (version as? String) == "2.0" else {
                return hasID ? encodeError(id: responseID, code: -32600, message: "Invalid Request: jsonrpc must be \"2.0\"") : nil
            }
        } else {
            return hasID ? encodeError(id: responseID, code: -32600, message: "Invalid Request: missing jsonrpc") : nil
        }

        guard let method = message["method"] as? String, !method.isEmpty else {
            return hasID ? encodeError(id: responseID, code: -32600, message: "Invalid Request: missing method") : nil
        }

        if hasID && !Self.isValidID(idValue) {
            return encodeError(id: NSNull(), code: -32600, message: "Invalid Request: id must be a string, number, or null")
        }

        let params: [String: Any]?
        if let rawParams = message["params"], !(rawParams is NSNull) {
            guard let dict = rawParams as? [String: Any] else {
                return hasID ? encodeError(id: responseID, code: -32602, message: "Invalid params: expected object") : nil
            }
            params = dict
        } else {
            params = nil
        }

        // Notifications have no `id` and never produce a response.
        if !hasID {
            return nil
        }

        switch method {
        case "initialize":
            return encodeResult(id: responseID, result: handleInitialize(params))
        case "notifications/initialized":
            return nil
        case "ping":
            return encodeResult(id: responseID, result: [String: Any]())
        case "tools/list":
            return encodeResult(id: responseID, result: handleToolsList())
        case "tools/call":
            return handleToolsCall(id: responseID, params: params)
        default:
            return encodeError(id: responseID, code: -32601, message: "Method not found: \(method)")
        }
    }

    // MARK: - MCP method handlers

    private func handleInitialize(_ params: [String: Any]?) -> [String: Any] {
        let negotiated: String
        if let requested = params?["protocolVersion"] as? String, Self.supportedProtocolVersions.contains(requested) {
            negotiated = requested
        } else {
            negotiated = Self.defaultProtocolVersion
        }
        return [
            "protocolVersion": negotiated,
            "capabilities": [
                "tools": [String: Any](),
            ],
            "serverInfo": [
                "name": "autoweb",
                "version": Autoweb.version,
            ],
        ]
    }

    private func handleToolsList() -> [String: Any] {
        let list: [[String: Any]] = tools.map { entry in
            [
                "name": entry.toolName,
                "description": entry.spec.arguments.isEmpty
                    ? entry.spec.summary
                    : "\(entry.spec.summary) (usage: \(entry.spec.usage))",
                "inputSchema": Self.inputSchema(for: entry),
            ]
        }
        return ["tools": list]
    }

    private func handleToolsCall(id: Any, params: [String: Any]?) -> String {
        guard let params, let name = params["name"] as? String, !name.isEmpty else {
            return encodeError(id: id, code: -32602, message: "Invalid params: missing tool name")
        }
        let arguments: [String: Any]
        if let rawArgs = params["arguments"], !(rawArgs is NSNull) {
            guard let dict = rawArgs as? [String: Any] else {
                return encodeError(id: id, code: -32602, message: "Invalid params: arguments must be an object")
            }
            arguments = dict
        } else {
            arguments = [:]
        }
        guard let entry = toolsByName[name] else {
            return encodeError(id: id, code: -32602, message: "Unknown tool: \(name)")
        }

        let invocation: Invocation
        do {
            let argv = try buildArgv(for: entry, arguments: arguments)
            switch try CLIParser.parse(argv) {
            case .help:
                return encodeToolError(id: id, message: "Error: unexpected help invocation for \(entry.toolName)")
            case .run(let parsed):
                invocation = parsed
            }
        } catch {
            return encodeToolError(id: id, message: "Error: \(error)")
        }

        let outcome = executeInvocation(invocation, defaultWorkspace)
        let response = outcome.response

        guard response.ok else {
            let text = ["Error: " + (response.error ?? "failed"), Output.markdown(response.sections)]
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            return encodeResult(id: id, result: [
                "content": [["type": "text", "text": text]],
                "isError": true,
            ])
        }

        var sections = response.sections
        if !outcome.savedAnswer, let answer = sections.firstIndex(where: { !$0.context }) {
            switch invocation.command {
            case "snapshot", "find":
                sections[answer].text = Output.capSnapshot(sections[answer].text)
            default:
                sections[answer].text = Output.capMarkdown(sections[answer].text)
            }
        }

        let rendered = Output.markdown(sections)
        var content: [[String: Any]] = [
            ["type": "text", "text": rendered.isEmpty ? "ok" : rendered],
        ]

        if Self.imageArtifactCommands.contains(invocation.command),
           let artifactPath = response.artifactPath,
           let imageBlock = Self.inlineImageBlock(at: artifactPath) {
            content.append(imageBlock)
        }

        return encodeResult(id: id, result: [
            "content": content,
            "isError": false,
        ])
    }

    // MARK: - Tool derivation & schema generation

    public static func toolName(for command: String) -> String {
        let normalized = command
            .replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: "-", with: "_")
        return "autoweb_\(normalized)"
    }

    private static func isExcluded(_ command: String) -> Bool {
        if excludedExactCommands.contains(command) { return true }
        return excludedPrefixes.contains { command.hasPrefix($0) }
    }

    private static func buildTools() -> [ToolEntry] {
        CommandRegistry.commands.compactMap { spec -> ToolEntry? in
            guard !isExcluded(spec.name) else { return nil }
            let optionNames = Set(spec.options.map(\.rawValue))
            let namedArgs = parseNamedArgs(for: spec, reserved: globalParameterNames.union(optionNames))
            var allowed: Set<String> = ["workspace", "profile", "instant", "timeout", "out"]
            if spec.maxArgs != 0 {
                allowed.insert("args")
                for arg in namedArgs { allowed.insert(arg.name) }
            }
            allowed.formUnion(optionNames)
            return ToolEntry(toolName: toolName(for: spec.name), spec: spec, namedArgs: namedArgs, allowedKeys: allowed)
        }
    }

    private static func parseNamedArgs(for spec: CommandSpec, reserved: Set<String>) -> [NamedArg] {
        guard !spec.arguments.isEmpty,
              !spec.arguments.contains("|"),
              !spec.arguments.contains("..."),
              let maxArgs = spec.maxArgs, maxArgs > 0 else {
            return []
        }
        let tokens = spec.arguments.split(separator: " ").map(String.init)
        guard tokens.count == maxArgs else { return [] }
        var result: [NamedArg] = []
        var seen: Set<String> = []
        for token in tokens {
            let required: Bool
            let inner: String
            if token.hasPrefix("<") && token.hasSuffix(">") {
                required = true
                inner = String(token.dropFirst().dropLast())
            } else if token.hasPrefix("[") && token.hasSuffix("]") {
                required = false
                inner = String(token.dropFirst().dropLast())
            } else {
                return []
            }
            guard !inner.isEmpty, !reserved.contains(inner), !seen.contains(inner) else { return [] }
            seen.insert(inner)
            result.append(NamedArg(name: inner, required: required))
        }
        return result
    }

    private static func inputSchema(for entry: ToolEntry) -> [String: Any] {
        let spec = entry.spec
        var properties: [String: Any] = [
            "workspace": [
                "type": "string",
                "description": OptionKey.workspace.spec.summary,
            ],
            "profile": [
                "type": "string",
                "description": OptionKey.profile.spec.summary,
            ],
            "instant": [
                "type": "boolean",
                "description": OptionKey.instant.spec.summary,
            ],
            "timeout": [
                "type": "integer",
                "minimum": 1,
                "description": OptionKey.timeout.spec.summary,
            ],
            "out": [
                "type": "string",
                "description": OptionKey.out.spec.summary,
            ],
        ]

        if spec.maxArgs != 0 {
            properties["args"] = [
                "type": "array",
                "items": ["type": "string"],
                "description": "Positional arguments (\(spec.arguments))",
            ]
            for arg in entry.namedArgs {
                properties[arg.name] = [
                    "type": "string",
                    "description": "\(arg.required ? "Required" : "Optional") positional argument \(arg.name) for `\(spec.usage)`",
                ]
            }
        }

        for opt in spec.options {
            let optSpec = opt.spec
            if optSpec.repeatable {
                properties[opt.rawValue] = [
                    "type": "array",
                    "items": ["type": "string"],
                    "description": optSpec.summary,
                ]
            } else if optSpec.value == nil {
                properties[opt.rawValue] = [
                    "type": "boolean",
                    "description": optSpec.summary,
                ]
            } else {
                properties[opt.rawValue] = [
                    "type": "string",
                    "description": optSpec.summary,
                ]
            }
        }

        return [
            "type": "object",
            "properties": properties,
            "additionalProperties": false,
        ]
    }

    // MARK: - Argument decoding

    private func buildArgv(for entry: ToolEntry, arguments: [String: Any]) throws -> [String] {
        for key in arguments.keys.sorted() where !entry.allowedKeys.contains(key) {
            throw Failure("unknown argument '\(key)' for \(entry.toolName)")
        }

        var argv = entry.spec.name.split(separator: " ").map(String.init)

        if let raw = arguments["workspace"], !(raw is NSNull) {
            argv += ["-w", try Self.stringValue(raw, for: "workspace")]
        }
        if let raw = arguments["profile"], !(raw is NSNull) {
            argv += ["-p", try Self.stringValue(raw, for: "profile")]
        } else if let defaultProfile {
            argv += ["-p", defaultProfile]
        }
        if let raw = arguments["out"], !(raw is NSNull) {
            argv += ["-o", try Self.stringValue(raw, for: "out")]
        }
        if let raw = arguments["instant"], !(raw is NSNull) {
            if try Self.boolValue(raw, for: "instant") {
                argv.append("--instant")
            }
        } else if defaultInstant {
            argv.append("--instant")
        }
        if let raw = arguments["timeout"], !(raw is NSNull) {
            let seconds = try Self.intValue(raw, for: "timeout")
            argv += ["--timeout", String(seconds)]
        } else if let defaultTimeout {
            argv += ["--timeout", String(defaultTimeout)]
        }

        for opt in entry.spec.options {
            guard let raw = arguments[opt.rawValue], !(raw is NSNull) else { continue }
            let optSpec = opt.spec
            if optSpec.repeatable {
                if let list = raw as? [Any] {
                    for item in list {
                        argv += ["--\(opt.rawValue)", try Self.stringValue(item, for: opt.rawValue)]
                    }
                } else if let single = raw as? String {
                    argv += ["--\(opt.rawValue)", single]
                } else {
                    throw Failure("'\(opt.rawValue)' must be an array of strings")
                }
            } else if optSpec.value == nil {
                if try Self.boolValue(raw, for: opt.rawValue) {
                    argv.append("--\(opt.rawValue)")
                }
            } else {
                argv += ["--\(opt.rawValue)", try Self.stringValue(raw, for: opt.rawValue)]
            }
        }

        let hasArgsArray = arguments["args"].map { !($0 is NSNull) } ?? false
        let providedNamed = entry.namedArgs.filter { arg in
            arguments[arg.name].map { !($0 is NSNull) } ?? false
        }
        if hasArgsArray && !providedNamed.isEmpty {
            throw Failure("pass either 'args' or named arguments, not both")
        }

        var positional: [String] = []
        if hasArgsArray, let raw = arguments["args"] {
            guard let list = raw as? [Any] else {
                throw Failure("'args' must be an array of strings")
            }
            for item in list {
                positional.append(try Self.stringValue(item, for: "args"))
            }
        } else if !providedNamed.isEmpty {
            var missingEarlier: String?
            for arg in entry.namedArgs {
                if let raw = arguments[arg.name], !(raw is NSNull) {
                    if let missingEarlier {
                        throw Failure("missing '\(missingEarlier)' before '\(arg.name)'")
                    }
                    positional.append(try Self.stringValue(raw, for: arg.name))
                } else if missingEarlier == nil {
                    missingEarlier = arg.name
                }
            }
        }

        if !positional.isEmpty {
            argv.append("--")
            argv += positional
        }

        return argv
    }

    // MARK: - Helpers

    private static func redact(_ response: Response, secrets: Set<String>) -> Response {
        guard !secrets.isEmpty else { return response }
        let redactor = SecretRedactor(secrets)
        var out = response
        out.sections = redactor.hide(in: response.sections)
        out.error = response.error.map { redactor.hide(in: $0) }
        return out
    }

    private static func inlineImageBlock(at path: String) -> [String: Any]? {
        guard !path.isEmpty,
              let data = try? PrivateFile.read(path, maxBytes: maxInlineImageBytes, followLinks: false),
              let mimeType = imageMimeType(for: data) else {
            return nil
        }
        return [
            "type": "image",
            "data": data.base64EncodedString(),
            "mimeType": mimeType,
        ]
    }

    private static func imageMimeType(for data: Data) -> String? {
        let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        if data.count >= pngSignature.count && data.prefix(pngSignature.count).elementsEqual(pngSignature) {
            return "image/png"
        }
        let jpegSignature: [UInt8] = [0xFF, 0xD8, 0xFF]
        if data.count >= jpegSignature.count && data.prefix(jpegSignature.count).elementsEqual(jpegSignature) {
            return "image/jpeg"
        }
        return nil
    }

    private static func isJSONBool(_ value: Any) -> Bool {
        if let number = value as? NSNumber {
            return CFGetTypeID(number) == CFBooleanGetTypeID()
        }
        return value is Bool
    }

    private static func isValidID(_ value: Any) -> Bool {
        if value is NSNull || value is String { return true }
        if let number = value as? NSNumber {
            return CFGetTypeID(number) != CFBooleanGetTypeID()
        }
        return false
    }

    private static func boolValue(_ value: Any, for key: String) throws -> Bool {
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            return number.boolValue
        }
        if let bool = value as? Bool {
            return bool
        }
        throw Failure("'\(key)' must be a boolean")
    }

    private static func intValue(_ value: Any, for key: String) throws -> Int {
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            let asInt = number.intValue
            if Double(asInt) == number.doubleValue {
                return asInt
            }
        }
        throw Failure("'\(key)' must be an integer")
    }

    private static func stringValue(_ value: Any, for key: String) throws -> String {
        if let string = value as? String {
            return string
        }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return number.stringValue
        }
        throw Failure("'\(key)' must be a string")
    }

    private func encodeToolError(id: Any, message: String) -> String {
        encodeResult(id: id, result: [
            "content": [["type": "text", "text": message]],
            "isError": true,
        ])
    }

    private func encodeResult(id: Any, result: [String: Any]) -> String {
        encodeJSON([
            "jsonrpc": "2.0",
            "id": id,
            "result": result,
        ])
    }

    private func encodeError(id: Any, code: Int, message: String) -> String {
        encodeJSON([
            "jsonrpc": "2.0",
            "id": id,
            "error": [
                "code": code,
                "message": message,
            ],
        ])
    }

    private func encodeJSON(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}
