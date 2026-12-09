import Foundation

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

    public var outputMode: Output.Mode { json ? .json : raw ? .raw : .markdown }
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

    private static func encodeStringList(_ values: [String]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return (try? encoder.encode(values)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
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

    /// Splits argv into option values (every use, in order) and positional words.
    private static func scan(_ argv: [String]) throws -> (given: [OptionKey: [String]], positional: [String]) {
        var positional: [String] = []
        var given: [OptionKey: [String]] = [:]
        var input = argv[...]
        while let arg = input.popFirst() {
            if arg == "--" {
                positional += input
                break
            }
            let option: OptionSpec
            var inline: String?
            if let short = CommandRegistry.optionsByShort[arg] {
                option = short
            } else if arg.hasPrefix("--") {
                let parts = arg.dropFirst(2).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                guard let long = CommandRegistry.optionsByName[parts[0]] else {
                    throw Failure("unknown option --\(parts[0]); run autoweb help. Text that starts with dashes goes after --: autoweb type -- --\(parts[0])")
                }
                option = long
                inline = parts.count == 2 ? parts[1] : nil
            } else if arg.count > 1, arg.hasPrefix("-"), Double(arg) == nil {
                throw Failure("unknown option \(arg); run autoweb help")
            } else {
                positional.append(arg)
                continue
            }
            let value: String
            if option.value == nil {
                guard inline == nil else { throw Failure("--\(option.name) takes no value") }
                value = ""
            } else if let inline {
                value = inline
            } else {
                guard let next = input.popFirst() else { throw Failure("\(arg) needs a value") }
                value = next
            }
            given[option.key, default: []].append(value)
        }
        return (given, positional)
    }

    /// `externalSecretPresent` says a secret arrives outside argv (a remote client read `--secret-cmd` itself), so the
    /// command is checked as if it carried one, without adding a flag that `--` would turn into an argument.
    public static func parse(_ argv: [String], externalSecretPresent: Bool = false) throws -> ParsedInvocation {
        let (given, positional) = try scan(argv)

        if positional.first == "help" { return .help(Array(positional.dropFirst())) }
        guard !positional.isEmpty else { return .help([]) }
        if given[.help] != nil {
            let words = (try? CommandRegistry.resolve(positional)).map { $0.spec.name.split(separator: " ").map(String.init) } ?? positional
            return .help(words)
        }

        let (spec, used) = try CommandRegistry.resolve(positional)
        var invocation = Invocation(command: spec.name, args: Array(positional.dropFirst(used)))
        for (key, values) in given.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            // A repeated single-value option keeps its last value.
            let value = values[values.count - 1]
            switch key {
            case .workspace: invocation.workspace = value
            case .profile: invocation.profile = value
            case .out: invocation.out = value
            case .raw: invocation.raw = true
            case .json: invocation.json = true
            case .instant: invocation.instant = true
            case .help: break
            case .timeout:
                guard let seconds = Int(value), seconds > 0 else { throw Failure("--timeout must be a whole number of seconds above 0") }
                invocation.timeout = seconds
            default:
                guard spec.options.contains(key) else {
                    throw Failure("\(spec.name) does not take --\(key.rawValue); run autoweb help \(spec.name)")
                }
                switch key {
                case .secretCmd: invocation.secretCommand = value
                case .secretFile: invocation.secretFile = value
                case .header: invocation.options["headers"] = encodeStringList(try values.map(validateHeader))
                case .removeHeader: invocation.options["remove-headers"] = encodeStringList(try values.map(validateRemoveHeader))
                // The app runs in another directory, so a file path must be absolute before it leaves the CLI.
                case .baseline, .diffOut:
                    invocation.options[key.rawValue] = PrivateFile.resolve(value, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
                default: invocation.options[key.rawValue] = value
                }
            }
        }
        if invocation.raw && invocation.json { throw Failure("use --raw or --json, not both") }
        if invocation.secretCommand != nil && invocation.secretFile != nil { throw Failure("use --secret-cmd or --secret-file, not both") }
        if externalSecretPresent, !spec.takesSecret {
            throw Failure("\(spec.name) does not take --secret-cmd or --secret-file; run autoweb help \(spec.name)")
        }

        let hasSecret = invocation.secretCommand != nil || invocation.secretFile != nil || externalSecretPresent
        if spec.name == "open" || spec.name == "goto" {
            try parseBasicAuth(&invocation, hasSecret: hasSecret)
        }

        if spec.name == "media set", let kind = invocation.options["kind"],
           MediaKind(rawValue: kind) == nil {
            throw Failure("--kind must be pattern, video, audio or both, not '\(kind)'")
        }
        _ = try StorageScope.parse(invocation.options["scope"])
        if spec.name == "install skill", let agent = invocation.args.first, !LinkInstall.agents.contains(agent) {
            throw Failure("install skill takes \(LinkInstall.agents.dropLast().joined(separator: ", ")) or all, not '\(agent)'")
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
        // The secret takes the place of fill's text and of storage set's value.
        if spec.name == "fill", hasSecret {
            guard invocation.args.count == 1 else { throw Failure("use: autoweb fill <target> --secret-cmd CMD | --secret-file PATH (no text)") }
            (minArgs, maxArgs) = (1, 1)
        }
        if spec.name == "storage set", hasSecret {
            guard invocation.args.count == 1 else {
                throw Failure("use: autoweb storage set <key> --secret-cmd CMD | --secret-file PATH (no value)")
            }
            (minArgs, maxArgs) = (1, 1)
        }
        guard invocation.args.count >= minArgs, maxArgs.map({ invocation.args.count <= $0 }) ?? true else {
            throw Failure("usage: autoweb \(spec.usage)")
        }
        return .run(invocation)
    }

    /// `--basic-auth user:pass`, or `--basic-auth user` with the password from a secret source.
    private static func parseBasicAuth(_ invocation: inout Invocation, hasSecret: Bool) throws {
        guard let rawAuth = invocation.options.removeValue(forKey: "basic-auth") else {
            if hasSecret { throw Failure("--secret-cmd/--secret-file on \(invocation.command) requires --basic-auth <user>") }
            return
        }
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
    }
}

/// The Web Storage area a `storage` command reads or changes.
public enum StorageScope: String, Sendable {
    case local, session

    /// `--scope`, or local when it is absent.
    public static func parse(_ raw: String?) throws -> StorageScope {
        guard let raw else { return .local }
        guard let scope = StorageScope(rawValue: raw) else { throw Failure("--scope must be local or session, not '\(raw)'") }
        return scope
    }

    /// The page's global that holds this area.
    public var global: String { self == .local ? "localStorage" : "sessionStorage" }
}
