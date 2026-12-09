import Foundation

/// One part of a reply: the command's answer, or the Page, Tabs and Events around it. The app sends a list of them and
/// the CLI prints it as markdown, `--raw` or `--json`. Nothing is parsed back out of rendered text, so a page cannot
/// end the answer early by printing its own `### Page` heading.
public struct Section: Codable, Sendable, Equatable {
    /// What `--json` makes of the text, and `--raw` of a JSON string.
    public enum Format: String, Codable, Sendable {
        /// A plain string.
        case text
        /// A JSON value that autoweb made (an eval result): parsed; `--raw` prints a string unquoted.
        case json
        /// Bytes from elsewhere (a response body): parsed when it is JSON; `--raw` prints it as it came.
        case body
        /// autoweb's own `- Key: value` lines: an object with lowercased keys, repeated keys joined by "; ".
        case fields
        /// One string per line.
        case lines
    }

    /// The markdown heading; nil prints the text alone.
    public var title: String?
    /// The `--json` key. A `.json` section keyed "" is a whole JSON reply whose keys go to the top level.
    public var key: String
    public var text: String
    public var format: Format
    /// Describes the tab after the command (Page, Tabs, Events) rather than answering it.
    public var context: Bool

    public init(_ title: String?, _ text: String, key: String? = nil, format: Format = .text, context: Bool = false) {
        self.title = title
        self.text = text
        self.format = format
        self.context = context
        self.key = key ?? title.map(Self.key(for:)) ?? "result"
    }

    public static func result(_ text: String, format: Format = .text) -> Section { Section("Result", text, format: format) }
    public static func bare(_ text: String, format: Format = .text) -> Section { Section(nil, text, format: format) }

    /// "Blocked by adblock" -> blocked_by_adblock.
    static func key(for title: String) -> String {
        title.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: "_")
    }
}

public enum Output {
    /// Markdown answers above this size fill an agent's context for no benefit; `-o` writes the whole text.
    public static let defaultMarkdownBytes = 50 * 1024
    /// Snapshot trees above this many lines are cut for the same reason.
    public static let defaultSnapshotLines = 2000

    /// Lines split on the newline byte: String's own split walks grapheme clusters, which is slow on huge snapshots.
    public static func lines(_ text: String) -> [Substring] {
        text.utf8.split(separator: 10, omittingEmptySubsequences: false).map { Substring($0) }
    }

    /// The reply as agents read it by default. A page's own `### Page`, `### Tabs` or `### Events` line inside an
    /// answer moves a level down, so page content cannot pass for autoweb's description of the tab (prompt injection).
    /// `--raw`, `--json` and `-o` keep the text as it came.
    public static func markdown(_ sections: [Section]) -> String {
        sections.map { section in
            let text = section.context ? section.text : demoted(section.text)
            guard let title = section.title else { return text }
            return "### \(title)\n\(text)"
        }.joined(separator: "\n")
    }

    static let contextTitles: Set<String> = ["### Page", "### Tabs", "### Events", "### Changes", "### Result"]

    static func demoted(_ text: String) -> String {
        guard text.contains("### ") else { return text }
        // Split on the newline byte, so "x\r\n### Page" is caught as well.
        return lines(text).map { line in
            let bare = line.hasSuffix("\r") ? line.dropLast() : line
            return contextTitles.contains(String(bare)) ? "#" + line : line
        }.joined(separator: "\n")
    }

    /// The command's own answer without the context around it or the blank lines at its ends.
    /// Joins all non-context sections (for example `CLI` and `App` in `autoweb --raw version`).
    public static func raw(_ sections: [Section]) -> String {
        let answers = sections.filter { !$0.context }
        guard !answers.isEmpty else { return "" }
        return answers.map { answer -> String in
            if answer.format == .json, answer.text.hasPrefix("\""), let decoded = decodeRawJSONString(answer.text) {
                return decoded
            }
            return trimmed(answer.text)
        }.joined(separator: "\n")
    }

    private static let capNoticePrefix = "\n\n… (output cut at "

    private static func decodeRawJSONString(_ text: String) -> String? {
        if let string = try? JSONDecoder().decode(String.self, from: Data(text.utf8)) {
            return string
        }
        // `capMarkdown` appends a truncation notice after cutting a large `.json` string under `--raw`; repair the
        // truncated literal so `--raw` still prints unquoted text followed by the truncation note.
        guard let marker = text.range(of: capNoticePrefix, options: .backwards) else { return nil }
        var body = String(text[..<marker.lowerBound])
        let notice = String(text[marker.lowerBound...])
        // Drop a trailing incomplete backslash escape (`\` or `\uXXX`).
        var backslashes = 0
        for ch in body.reversed() {
            if ch == "\\" { backslashes += 1 } else { break }
        }
        if backslashes % 2 == 1 { body.removeLast() }
        if let range = body.range(of: #"\\u[0-9a-fA-F]{0,3}$"#, options: .regularExpression) {
            body.removeSubrange(range)
        }
        if let decoded = try? JSONDecoder().decode(String.self, from: Data((body + "\"").utf8)) {
            return decoded + notice
        }
        if let range = body.range(of: #"\\u[0-9a-fA-F]{4}$"#, options: .regularExpression) {
            body.removeSubrange(range)
            if let decoded = try? JSONDecoder().decode(String.self, from: Data((body + "\"").utf8)) {
                return decoded + notice
            }
        }
        return nil
    }

    public static func trimmed(_ text: String) -> String {
        var text = Substring(text)
        while text.first?.isNewline == true { text.removeFirst() }
        while text.last?.isNewline == true { text.removeLast() }
        return String(text)
    }

    /// What a `--raw` reply leaves out of stdout, for stderr: page notes, sign-in walls, console counts and events.
    public static func rawNotes(_ sections: [Section]) -> [String] {
        sections.filter(\.context).flatMap { section -> [Substring] in
            switch section.key {
            case "events": return lines(section.text).filter { !$0.isEmpty }
            case "page": return lines(section.text).filter { $0.hasPrefix("- Note: ") || $0.hasPrefix("- Login: ") || $0.hasPrefix("- Console: ") }
            default: return []
            }
        }.map { $0.hasPrefix("- ") ? String($0.dropFirst(2)) : String($0) }
    }

    /// One JSON object: `ok`, `error` on a failure, then each section under its key. A key that comes twice holds a list.
    public static func json(_ sections: [Section], ok: Bool, error: String? = nil) -> String {
        var object: [String: Any] = ["ok": ok]
        if let error { object["error"] = error }
        var values: [String: [Any]] = [:]
        var order: [String] = []
        for section in sections {
            let value = value(section)
            if section.key.isEmpty, let whole = value as? [String: Any] {
                // Keep authoritative top-level `ok` and `error` fields immune to whole-object section payloads.
                for (k, v) in whole where k != "ok" && k != "error" {
                    object[k] = v
                }
            } else {
                if values[section.key] == nil { order.append(section.key) }
                values[section.key, default: []].append(value)
            }
        }
        for key in order { object[key] = values[key]!.count == 1 ? values[key]![0] : values[key]! }
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    private static func value(_ section: Section) -> Any {
        switch section.format {
        case .text: return section.text
        case .json, .body:
            return (try? JSONSerialization.jsonObject(with: Data(section.text.utf8), options: .fragmentsAllowed)) ?? section.text
        case .lines: return lines(section.text).filter { !$0.isEmpty }.map(String.init)
        case .fields:
            let pairs = lines(section.text).compactMap { line -> (String, String)? in
                guard line.hasPrefix("- "), let colon = line.firstIndex(of: ":") else { return nil }
                let key = line[line.index(line.startIndex, offsetBy: 2)..<colon].lowercased()
                return (key, line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
            }
            return Dictionary(pairs, uniquingKeysWith: { a, b in a + "; " + b })
        }
    }

    /// `text` cut to at most `maxBytes` UTF-8 bytes, at a line break when one falls in the second half, never inside a
    /// character, followed by a line that says what was cut. Intended for markdown/raw display only; never apply before
    /// `Output.json`, which parses `.json` sections as JSON.
    public static func capMarkdown(_ text: String, maxBytes: Int = defaultMarkdownBytes) -> String {
        let total = text.utf8.count
        guard total > maxBytes else { return text }
        // The byte prefix may end inside a character; decoding turns that tail into U+FFFD, removed below.
        var kept = String(decoding: text.utf8.prefix(maxBytes), as: UTF8.self)
        while kept.last == "\u{FFFD}" { kept.removeLast() }
        if let newline = kept.lastIndex(of: "\n"), kept.utf8.distance(from: kept.startIndex, to: newline) > maxBytes / 2 {
            kept = String(kept[..<newline])
        }
        return kept + "\(capNoticePrefix)\(kilobytes(kept.utf8.count)) of \(kilobytes(total)); -o FILE saves all of it)"
    }

    /// A snapshot tree cut to `maxLines` lines, with a final line that says how many were left out.
    public static func capSnapshot(_ tree: String, maxLines: Int = defaultSnapshotLines) -> String {
        let all = lines(tree)
        guard all.count > maxLines else { return tree }
        return (all.prefix(maxLines).map(String.init) + ["- (\(all.count - maxLines) more lines cut; -o FILE saves all of them)"]).joined(separator: "\n")
    }

    private static func kilobytes(_ bytes: Int) -> String { "\(max(1, Int((Double(bytes) / 1024).rounded()))) KB" }

    /// How a reply prints: markdown by default, `--raw`, or `--json`.
    public enum Mode: Sendable { case markdown, raw, json }

    /// A reply as the CLI prints it: what goes to stdout and stderr, and the exit status.
    public struct Rendered: Equatable, Sendable {
        public var stdout = ""
        public var stderr = ""
        public var exitCode: Int32 = 0

        public init(stdout: String = "", stderr: String = "", exitCode: Int32 = 0) {
            (self.stdout, self.stderr, self.exitCode) = (stdout, stderr, exitCode)
        }

        /// A failure before the app answered: `autoweb: <message>` on stderr.
        public static func failure(_ message: String) -> Rendered { Rendered(stderr: "autoweb: \(message)\n", exitCode: 1) }
    }

    /// The one place a reply becomes CLI output, for the local CLI and the remote bridge alike. A failure goes to
    /// stderr (except with `--json`); `--raw` sends notes and events to stderr.
    public static func render(_ sections: [Section], ok: Bool, error: String?, mode: Mode) -> Rendered {
        let exitCode: Int32 = ok ? 0 : 1
        switch mode {
        case .json:
            return Rendered(stdout: json(sections, ok: ok, error: error) + "\n", exitCode: exitCode)
        case _ where !ok:
            let text = ["Error: " + (error ?? "failed"), markdown(sections)].filter { !$0.isEmpty }.joined(separator: "\n")
            return Rendered(stderr: text + "\n", exitCode: exitCode)
        case .raw:
            return Rendered(stdout: raw(sections) + "\n", stderr: rawNotes(sections).map { "autoweb: \($0)\n" }.joined())
        case .markdown:
            return Rendered(stdout: markdown(sections) + "\n")
        }
    }
}
