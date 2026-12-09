import Foundation

/// One JSON line per command, for debugging autoweb itself. It must never hold a value that an agent typed, filled or
/// evaluated, a query string (magic links and OAuth codes live there), a cookie value, an auth header or a proxy password.
public enum CommandLog {
    /// Commands whose arguments are text the agent supplied, with how many leading arguments are safe to keep
    /// (`fill e3 <text>` keeps its target).
    static let textCommands: [String: Int] = [
        "type": 0, "eval": 0, "fill": 1, "select": 1, "dialog accept": 0, "cookie set": 1, "state load": 0, "key press": 0,
        "cdp call": 1, "clipboard set": 0, "geo set": 0,
    ]
    /// Commands whose first argument is an address, so a query is cut even without a scheme.
    static let urlCommands: Set<String> = ["open", "goto", "tab new"]
    /// Options logged with their value; any other is logged as present only.
    static let shownOptions: Set<String> = [
        "timeout", "text", "url", "max-results", "filter", "domain", "path", "out",
        "type", "status", "content-type", "format", "color-scheme", "device", "kind", "rp", "dest",
    ]
    /// Upper bound on option/arg values collected for error-message redaction so multi-megabyte payloads (e.g. `--data`)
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
                    guard option.key != "data", option.value.utf8.count <= maxRedactionValueBytes else { return }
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
