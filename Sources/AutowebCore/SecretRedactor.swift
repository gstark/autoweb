import Foundation

/// Masks secrets in replies so values given through `--secret-cmd` or `--secret-file` stay out of the agent's
/// transcript, even when a page echoes them back (an eval result, a request body, an error).
public struct SecretRedactor: Sendable {
    public static let mask = "<hidden>"

    private let longForms: [String]
    private let digitPatterns: [NSRegularExpression]
    private let shortForms: [String]

    public var isEmpty: Bool { longForms.isEmpty && digitPatterns.isEmpty && shortForms.isEmpty }

    public init(_ secrets: Set<String>) {
        let nonEmpty = secrets.filter { !$0.isEmpty }
        // Longest first, so a secret inside another one does not leave the rest of it showing.
        longForms = Set(nonEmpty.filter { $0.count >= 4 }.flatMap(Self.variants(of:))).sorted { $0.count > $1.count }
        // A card or account number that a form shows in groups ("4242 4242 4242 4242").
        digitPatterns = nonEmpty
            .filter { $0.count >= 8 && $0.allSatisfy { $0.isASCII && $0.isNumber } }
            .compactMap { try? NSRegularExpression(pattern: $0.map(String.init).joined(separator: "[ -]?")) }
        shortForms = Set(nonEmpty.filter { $0.count < 4 }.flatMap(Self.variants(of:))).sorted { $0.count > $1.count }
    }

    public static func hide(_ secrets: Set<String>, in text: String) -> String { SecretRedactor(secrets).hide(in: text) }

    /// A secret of 4 or more characters is hidden wherever it appears. A shorter one (a CVC, a PIN) is hidden only as
    /// a whole value: the whole line, a quoted string, or a `key=` or JSON `"key":` value. Hiding every "123" would
    /// break ports, refs and prices.
    public func hide(in text: String) -> String {
        guard !isEmpty, !text.isEmpty else { return text }
        var out = text
        for form in longForms where out.contains(form) {
            out = out.replacingOccurrences(of: form, with: Self.mask)
        }
        for pattern in digitPatterns {
            out = pattern.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: Self.mask)
        }
        for form in shortForms where out.contains(form) {
            out = Self.hideShort(form, in: out)
        }
        return out
    }

    public func hide(in texts: [String]) -> [String] { texts.map { hide(in: $0) } }

    public func hide(in sections: [Section]) -> [Section] {
        sections.map { section in
            var section = section
            section.text = hide(in: section.text)
            return section
        }
    }

    private static let uriAllowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.!~*'()"))
    private static let formAllowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "*-._ "))

    private static func jsonEscaped(_ text: String, _ formatting: JSONEncoder.OutputFormatting) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = formatting
        return (try? encoder.encode(text)).map { String(decoding: $0.dropFirst().dropLast(), as: UTF8.self) }
    }

    /// The secret as written, URL-encoded as encodeURIComponent and form bodies do it, and JSON-escaped once or twice
    /// (an eval that returns JSON.stringify output is escaped again).
    private static func variants(of secret: String) -> [String] {
        let escaped = [jsonEscaped(secret, []), jsonEscaped(secret, .withoutEscapingSlashes)].compactMap { $0 }
        return [secret,
                secret.addingPercentEncoding(withAllowedCharacters: uriAllowed),
                secret.addingPercentEncoding(withAllowedCharacters: formAllowed)?.replacingOccurrences(of: " ", with: "+")].compactMap { $0 }
            + escaped + escaped.compactMap { jsonEscaped($0, .withoutEscapingSlashes) }
    }

    private static func hideShort(_ form: String, in text: String) -> String {
        var out = ""
        var cursor = text.startIndex
        var search = text.startIndex
        while let range = text.range(of: form, options: .literal, range: search..<text.endIndex) {
            if isWholeValue(range, in: text) {
                out += text[cursor..<range.lowerBound] + mask
                cursor = range.upperBound
            }
            search = range.upperBound
        }
        return out + text[cursor...]
    }

    private static func isWholeValue(_ range: Range<String.Index>, in text: String) -> Bool {
        let before: Character? = range.lowerBound > text.startIndex ? text[text.index(before: range.lowerBound)] : nil
        let after: Character? = range.upperBound < text.endIndex ? text[range.upperBound] : nil
        let lineStart = before == nil || before!.isNewline
        let lineEnd = after == nil || after!.isNewline
        if lineStart && lineEnd { return true }
        if before == "\"" && after == "\"" { return true }
        if before == "'" && after == "'" { return true }
        let valueEnd = after == nil || after!.isWhitespace || "&;,}]\"".contains(after!)
        if before == "=" && valueEnd { return true }
        if before == ":" && valueEnd {
            // JSON `"key":123`, not a host's port: the character before the colon must close a JSON key.
            let colon = text.index(before: range.lowerBound)
            return colon > text.startIndex && text[text.index(before: colon)] == "\""
        }
        return false
    }
}

/// Reads a secret for `--secret-cmd` and `--secret-file` in the CLI process, so the app never needs the caller's
/// environment (a password manager's agent or session). Only the first line counts, as `pass show` prints it.
/// No error message repeats what the command printed or the file held.
public enum SecretSource {
    public static let commandTimeout = 60
    /// Read no more than this, so `/dev/zero` or a command like `yes` cannot fill memory.
    public static let maxBytes = 4096

    public static func read(file path: String) throws -> String {
        guard let handle = FileHandle(forReadingAtPath: path) else { throw Failure("cannot read \(path)") }
        defer { try? handle.close() }
        return try firstLine((try? handle.read(upToCount: maxBytes + 1)) ?? Data())
    }

    public static func read(command: String, timeout: Int = commandTimeout) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.standardOutput = output
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { throw Failure("cannot run --secret-cmd: \(error.localizedDescription)") }
        // Read off this thread: a grandchild (gpg under pass, waiting on pinentry) can hold the pipe open after the
        // shell exits, and only the timeout ends that wait.
        final class Box: @unchecked Sendable { var data = Data() }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        let reader = output.fileHandleForReading
        DispatchQueue.global().async {
            box.data = (try? reader.read(upToCount: maxBytes + 1)) ?? Data()
            done.signal()
        }
        if done.wait(timeout: .now() + .seconds(timeout)) == .timedOut {
            process.terminate()
            throw Failure("--secret-cmd timed out after \(timeout) s")
        }
        // A long entry (pass with notes) is cut here; only its first line matters.
        let cut = box.data.count > maxBytes
        if cut { process.terminate() }
        process.waitUntilExit()
        guard cut || (process.terminationReason == .exit && process.terminationStatus == 0) else {
            throw Failure(process.terminationReason == .exit ? "--secret-cmd exited with status \(process.terminationStatus)" : "--secret-cmd was killed")
        }
        return try firstLine(box.data)
    }

    static func firstLine(_ data: Data) throws -> String {
        guard data.count <= maxBytes || data.prefix(maxBytes).contains(UInt8(ascii: "\n")) else {
            throw Failure("the secret is over \(maxBytes) bytes")
        }
        var line = data.prefix(maxBytes).split(separator: UInt8(ascii: "\n"), maxSplits: 1, omittingEmptySubsequences: false).first ?? Data()
        while line.last == UInt8(ascii: "\r") { line = line.dropLast() }
        let value = String(decoding: line, as: UTF8.self)
        guard !value.isEmpty else { throw Failure("the secret is empty") }
        return value
    }
}
