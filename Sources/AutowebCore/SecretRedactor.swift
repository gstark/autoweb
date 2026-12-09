import Darwin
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
        try read(command: command, timeout: timeout, killGrace: .seconds(2))
    }

    static func read(command: String, timeout: Int, killGrace: Duration) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.standardOutput = output
        process.standardInput = FileHandle.nullDevice

        final class State: @unchecked Sendable {
            let lock = NSLock()
            let done = DispatchSemaphore(value: 0)
            let exitDone = DispatchSemaphore(value: 0)
            var data = Data()
            var pipeClosed = false
            var exited = false
            var cut = false
            var signaledDone = false
            var signaledExit = false
            var terminationReason: Process.TerminationReason = .exit
            var terminationStatus: Int32 = -1

            func signalDoneLocked() {
                guard !signaledDone else { return }
                signaledDone = true
                done.signal()
            }

            func signalExitLocked() {
                guard !signaledExit else { return }
                signaledExit = true
                exitDone.signal()
            }
        }

        let state = State()
        let reader = output.fileHandleForReading
        let limit = maxBytes + 1

        // Read asynchronously via readabilityHandler so a grandchild holding stdout open or a command ignoring
        // SIGTERM never leaks a blocked global-queue thread.
        reader.readabilityHandler = { handle in
            let chunk = handle.availableData
            state.lock.lock()
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                state.pipeClosed = true
                if state.exited { state.signalDoneLocked() }
            } else if state.data.count < limit {
                let remaining = limit - state.data.count
                state.data.append(chunk.prefix(remaining))
                if state.data.count >= limit {
                    state.cut = true
                    state.pipeClosed = true
                    handle.readabilityHandler = nil
                    state.signalDoneLocked()
                }
            }
            state.lock.unlock()
        }

        process.terminationHandler = { proc in
            state.lock.lock()
            state.exited = true
            state.terminationReason = proc.terminationReason
            state.terminationStatus = proc.terminationStatus
            state.signalExitLocked()
            let shouldDrain = !state.pipeClosed
            if !shouldDrain { state.signalDoneLocked() }
            state.lock.unlock()
            if shouldDrain {
                // Allow a short drain after the shell exits so buffered stdout arrives without blocking on a
                // grandchild that inherited the write end of the pipe.
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(200)) {
                    state.lock.lock()
                    reader.readabilityHandler = nil
                    state.pipeClosed = true
                    state.signalDoneLocked()
                    state.lock.unlock()
                }
            }
        }

        defer {
            reader.readabilityHandler = nil
            process.terminationHandler = nil
        }

        do {
            try process.run()
        } catch {
            throw Failure("cannot run --secret-cmd: \(error.localizedDescription)")
        }
        // Close the parent's copy of the write end so EOF arrives as soon as the child closes stdout.
        try? output.fileHandleForWriting.close()

        func terminateAndReap() {
            let pid = process.processIdentifier
            let alreadyExited = state.lock.withLock { state.exited }
            guard !alreadyExited else { return }
            process.terminate()
            let graceParts = killGrace.components
            let graceMs = max(1, Int(graceParts.seconds * 1000 + graceParts.attoseconds / 1_000_000_000_000_000))
            if state.exitDone.wait(timeout: .now() + .milliseconds(graceMs)) == .timedOut {
                let stillRunning = state.lock.withLock { !state.exited }
                if stillRunning {
                    _ = kill(pid, SIGKILL)
                    _ = state.exitDone.wait(timeout: .now() + .seconds(1))
                }
            }
        }

        if state.done.wait(timeout: .now() + .seconds(timeout)) == .timedOut {
            state.lock.withLock {
                reader.readabilityHandler = nil
                state.pipeClosed = true
            }
            terminateAndReap()
            throw Failure("--secret-cmd timed out after \(timeout) s")
        }

        let (cut, data, reason, status) = state.lock.withLock {
            (state.cut, state.data, state.terminationReason, state.terminationStatus)
        }
        if cut {
            terminateAndReap()
            return try firstLine(data)
        }
        guard reason == .exit && status == 0 else {
            throw Failure(reason == .exit ? "--secret-cmd exited with status \(status)" : "--secret-cmd was killed")
        }
        return try firstLine(data)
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
