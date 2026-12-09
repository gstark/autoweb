import Foundation

/// One JSON line per command, for debugging autoweb itself. It must never hold a value that an agent typed, filled or
/// evaluated, a query string (magic links and OAuth codes live there), a cookie value, an auth header or a proxy password.
public enum CommandLog {
    /// Commands whose arguments are text the agent supplied, with how many leading arguments are safe to keep
    /// (`fill e3 <text>` keeps its target).
    static let textCommands: [String: Int] = [
        "type": 0, "eval": 0, "fill": 1, "select": 1, "dialog accept": 0, "cookie set": 1, "storage set": 1, "state load": 0, "key press": 0,
        "cdp call": 1, "clipboard set": 0, "geo set": 0,
    ]
    /// Commands whose first argument is an address, so a query is cut even without a scheme.
    static let urlCommands: Set<String> = ["open", "goto", "tab new"]
    /// Options logged with their value; any other is logged as present only.
    static let shownOptions: Set<String> = [
        "timeout", "text", "url", "max-results", "filter", "domain", "path", "out",
        "type", "status", "content-type", "format", "color-scheme", "device", "kind", "rp", "dest",
    ]
    /// Upper bound on option/arg values collected for error-message redaction so multi-megabyte payloads (a `state load` file)
    /// are not scanned on every error.
    private static let maxRedactionValueBytes = 4096

    public static func line(_ request: Request, ok: Bool, error: String?, at time: Date, seconds: Double) -> String {
        let kept = textCommands[request.command].map { min($0, request.args.count) } ?? request.args.count
        var urlReplacements: [(raw: String, clean: String)] = []
        var secrets: Set<String> = []
        var args = request.args.prefix(kept).enumerated().map { index, raw in
            let clean = withoutSecrets(raw, isAddress: urlCommands.contains(request.command) && index == 0)
            if clean != raw, raw.utf8.count <= maxRedactionValueBytes {
                urlReplacements.append((raw, clean))
            }
            return clean
        }
        if request.args.count > kept {
            args.append(SecretRedactor.mask)
            for raw in request.args.dropFirst(kept) where !raw.isEmpty && raw.utf8.count <= maxRedactionValueBytes {
                secrets.insert(raw)
            }
        }
        var entry: [String: Any] = [
            "time": time.formatted(.iso8601),
            "workspace": request.workspace,
            "command": request.command,
            "args": args,
            "ms": Int(seconds * 1000),
            "ok": ok,
        ]
        if let profile = request.profile { entry["profile"] = profile }
        if !request.options.isEmpty {
            entry["options"] = request.options.reduce(into: [String: String]()) { shown, option in
                if option.value.isEmpty || shownOptions.contains(option.key) {
                    shown[option.key] = withoutSecrets(option.value, isAddress: option.key == "url")
                } else {
                    shown[option.key] = SecretRedactor.mask
                    guard option.value.utf8.count <= maxRedactionValueBytes else { return }
                    secrets.insert(option.value)
                    // Repeatable headers travel as a JSON array; also scrub each header and its value if echoed in an error.
                    if option.key == "headers" {
                        for header in CLIParser.decodeHeaders(option.value) where !header.isEmpty {
                            secrets.insert(header)
                            if let colon = header.firstIndex(of: ":") {
                                let val = header[header.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                                if val.count >= 4 { secrets.insert(val) }
                            }
                        }
                    }
                }
            }
            if let password = request.options["basic-auth-password"], !password.isEmpty,
               password.utf8.count <= maxRedactionValueBytes {
                secrets.insert(password)
                if let user = request.options["basic-auth-user"], !user.isEmpty {
                    let encoded = Data("\(user):\(password)".utf8).base64EncodedString()
                    if encoded.utf8.count <= maxRedactionValueBytes { secrets.insert(encoded) }
                }
            }
        }
        if !ok, let error {
            var line = error.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
            for pair in urlReplacements.sorted(by: { $0.raw.count > $1.raw.count }) {
                line = line.replacingOccurrences(of: pair.raw, with: pair.clean)
            }
            // Use SecretRedactor for hidden args/options/headers/basic-auth so raw, URL-encoded, and JSON-escaped
            // variants are redacted consistently without ad-hoc substring loops.
            line = SecretRedactor(secrets).hide(in: line)
            entry["error"] = scrub(line)
        }
        let data = (try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    private static let headerPattern = try! NSRegularExpression(
        pattern: #"(?i)\b(authorization|proxy-authorization|cookie|set-cookie)(\s*:\s*).*$"#, options: [.anchorsMatchLines])
    private static let fieldPattern = try! NSRegularExpression(
        pattern: #"(?i)\b(token|access_token|refresh_token|id_token|code|password|passwd|pwd|secret|api_key|apikey|key|sid|session)=[^&\s;#]+"#)
    private static let userinfoPattern = try! NSRegularExpression(pattern: #"://([^:/@\s]*):([^@/\s]+)@"#)
    private static let noOptionPattern = try! NSRegularExpression(pattern: #"no option \S+"#)

    /// Hides header values, credential-looking query and form fields, and URL passwords in free text such as an error.
    public static func scrub(_ text: String) -> String {
        var out = text
        func replace(_ pattern: NSRegularExpression, _ template: String) {
            out = pattern.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: template)
        }
        replace(headerPattern, "$1$2" + SecretRedactor.mask)
        replace(fieldPattern, "$1=" + SecretRedactor.mask)
        replace(userinfoPattern, "://$1:" + SecretRedactor.mask + "@")
        replace(noOptionPattern, "no option " + SecretRedactor.mask)
        return out
    }

    /// A URL keeps its scheme, host and path; its password and its query or fragment go.
    static func withoutSecrets(_ text: String, isAddress: Bool) -> String {
        let hasScheme = text.contains("://")
        guard hasScheme || isAddress else { return text }
        var out = text
        if hasScheme {
            out = userinfoPattern.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out),
                                                           withTemplate: "://$1:" + SecretRedactor.mask + "@")
        }
        if let cut = out.firstIndex(where: { $0 == "?" || $0 == "#" }) { out = String(out[..<cut]) + "?…" }
        return out
    }
}

/// One command an agent ran in a workspace, for `autoweb log` and the window's activity drawer. The summary and the
/// error pass through the workspace's secrets and `CommandLog.scrub`, so neither holds a password, a secret option's
/// value, a URL's query or an auth header.
public struct WorkspaceActivityEntry: Identifiable, Codable, Equatable, Sendable {
    public let id: Int
    public let timestamp: Date
    public let command: String
    /// The command as a CLI line without `autoweb -w <workspace>`: `goto https://example.com`, `click e12`.
    public let summary: String
    public let durationMs: Int
    public let ok: Bool
    public let error: String?

    public init(id: Int, timestamp: Date, command: String, summary: String, durationMs: Int, ok: Bool, error: String?) {
        (self.id, self.timestamp, self.command, self.summary) = (id, timestamp, command, summary)
        (self.durationMs, self.ok, self.error) = (durationMs, ok, error)
    }

    /// Longest argument or option value kept; the rest becomes `…`.
    static let maxValueLength = 60
    static let maxErrorLength = 300

    /// The request as a CLI line. A secret option's value and a `fill --secret-cmd` text show as `<hidden>`, and every
    /// value in `secrets` (the workspace's and the request's own) is hidden wherever it appears.
    public static func summarize(_ request: Request, secrets: Set<String>) -> String {
        var words = [request.command]
        for (index, arg) in request.args.enumerated() {
            if (request.command == "fill" || request.command == "storage set"), request.options["secret"] != nil, index == 1 {
                words.append(SecretRedactor.mask)
                continue
            }
            let isAddress = CommandLog.urlCommands.contains(request.command) && index == 0
            words.append(shown(CommandLog.withoutSecrets(arg, isAddress: isAddress)))
        }
        for (key, value) in request.options.sorted(by: { $0.key < $1.key }) where key != "secret" {
            if value.isEmpty {
                words.append("--\(key)")
            } else if CommandLog.shownOptions.contains(key) {
                words += ["--\(key)", shown(CommandLog.withoutSecrets(value, isAddress: key == "url"))]
            } else {
                words += ["--\(key)", SecretRedactor.mask]
            }
        }
        return redact(words.joined(separator: " "), request: request, secrets: secrets)
    }

    /// The error's first line, with every secret hidden.
    public static func redactedError(_ error: String, request: Request, secrets: Set<String>) -> String {
        let line = error.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
        return clipped(redact(line, request: request, secrets: secrets), to: maxErrorLength)
    }

    /// One line per entry, oldest first; with `maxResults`, only the newest that many, after a note of how many are left out.
    public static func formatLines(_ entries: [WorkspaceActivityEntry], maxResults: Int?, timeZone: TimeZone = .current) -> String {
        guard !entries.isEmpty else { return "(no recorded commands)" }
        let limit = maxResults ?? entries.count
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "HH:mm:ss"
        var lines = entries.suffix(limit).map { entry in
            let status = entry.ok ? "ok" : "error"
            let error = entry.error.map { ": " + $0 } ?? ""
            return "- \(formatter.string(from: entry.timestamp)) \(status) \(entry.durationMs) ms \(entry.summary)\(error)"
        }
        if entries.count > limit {
            lines.insert("- (\(entries.count - limit) earlier command(s) omitted; --max-results \(entries.count) shows all)", at: 0)
        }
        return lines.joined(separator: "\n")
    }

    /// Values the request itself carries that must never show: a secret fill text, passwords, header values.
    static func requestSecrets(_ request: Request) -> Set<String> {
        var found: Set<String> = []
        if (request.command == "fill" || request.command == "storage set"), request.options["secret"] != nil, request.args.count >= 2 { found.insert(request.args[1]) }
        if let password = request.options["basic-auth-password"], !password.isEmpty {
            found.insert(password)
            if let user = request.options["basic-auth-user"] {
                found.insert(Data("\(user):\(password)".utf8).base64EncodedString())
            }
        }
        if let password = request.options["proxy-password"], !password.isEmpty { found.insert(password) }
        if let headers = request.options["headers"] {
            for header in CLIParser.decodeHeaders(headers) {
                guard let colon = header.firstIndex(of: ":") else { continue }
                let value = header[header.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if !value.isEmpty { found.insert(value) }
            }
        }
        return found
    }

    private static func redact(_ text: String, request: Request, secrets: Set<String>) -> String {
        CommandLog.scrub(SecretRedactor(secrets.union(requestSecrets(request))).hide(in: text))
    }

    /// One line, clipped, and quoted when it has spaces, so the summary reads as a shell line.
    private static func shown(_ value: String) -> String {
        let flat = clipped(value.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " "),
                           to: maxValueLength)
        guard flat.isEmpty || flat.contains(where: { $0.isWhitespace || $0 == "\"" || $0 == "'" }) else { return flat }
        return "\"" + flat.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private static func clipped(_ text: String, to length: Int) -> String {
        text.count > length ? String(text.prefix(length)) + "…" : text
    }
}

/// A workspace's recent commands, oldest first, at most `capacity` of them.
public struct WorkspaceActivityLog: Equatable, Sendable {
    public static let defaultCapacity = 200
    /// Commands that are about the app, not the workspace, and `log` itself, which would only show its own reads.
    static let unrecorded: Set<String> = [
        "log", "mcp", "version", "help", "quit", "ws list", "ws status", "ws close", "ws close-all",
        "profile list", "profile delete", "profile proxy set", "profile proxy unset",
        "ext list", "ext load", "ext remove", "cdp url", "adblock update",
        "install cli", "install skill", "update check", "update install",
        "serve start", "serve install", "serve uninstall", "serve status",
    ]

    public let capacity: Int
    public private(set) var entries: [WorkspaceActivityEntry] = []
    private var nextID = 1

    public init(capacity: Int = defaultCapacity) {
        self.capacity = max(1, capacity)
    }

    public static func records(_ command: String) -> Bool { !unrecorded.contains(command) }

    public mutating func record(_ request: Request, ok: Bool, error: String?, at time: Date, seconds: Double,
                                secrets: Set<String>) {
        let entry = WorkspaceActivityEntry(
            id: nextID, timestamp: time, command: request.command,
            summary: WorkspaceActivityEntry.summarize(request, secrets: secrets),
            durationMs: max(0, Int((seconds * 1000).rounded())), ok: ok,
            error: ok ? nil : error.map { WorkspaceActivityEntry.redactedError($0, request: request, secrets: secrets) })
        nextID += 1
        entries.append(entry)
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
    }

    public mutating func clear() {
        entries.removeAll()
    }
}
