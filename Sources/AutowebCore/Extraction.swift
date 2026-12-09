import Foundation

/// What `forms`, `tables` and `links` read from a page, and how they print. The page scripts (`PageScripts.forms`,
/// `tables`, `links`) return these as JSON; the text here is what the agent reads.
public enum Extraction {
    // MARK: forms

    public struct Field: Codable, Equatable, Sendable {
        public var tag: String
        public var type: String?
        public var name: String?
        public var label: String?
        public var value: String?
        /// Set for a checkbox or radio button only.
        public var checked: Bool?
        /// The labels of a `<select>`'s options.
        public var options: [String]?
        public var required: Bool
        public var disabled: Bool
        /// The browser's message when the field fails its own validation.
        public var validationMessage: String?
        /// The snapshot ref, when the element already has one.
        public var ref: String?

        public init(tag: String, type: String? = nil, name: String? = nil, label: String? = nil, value: String? = nil,
                    checked: Bool? = nil, options: [String]? = nil, required: Bool = false, disabled: Bool = false,
                    validationMessage: String? = nil, ref: String? = nil) {
            (self.tag, self.type, self.name, self.label, self.value) = (tag, type, name, label, value)
            (self.checked, self.options, self.required, self.disabled) = (checked, options, required, disabled)
            (self.validationMessage, self.ref) = (validationMessage, ref)
        }
    }

    public struct Form: Codable, Equatable, Sendable {
        public var name: String?
        public var method: String?
        public var action: String?
        public var ref: String?
        /// The controls that belong to no form.
        public var standalone: Bool?
        public var fields: [Field]

        public init(name: String? = nil, method: String? = nil, action: String? = nil, ref: String? = nil,
                    standalone: Bool? = nil, fields: [Field] = []) {
            (self.name, self.method, self.action, self.ref, self.standalone, self.fields) = (name, method, action, ref, standalone, fields)
        }
    }

    public struct FormsReply: Decodable, Sendable {
        public let forms: [Form]
        public let next: Int?
    }

    public static func formsText(_ forms: [Form]) -> String {
        guard !forms.isEmpty else { return "(no forms)" }
        var lines: [String] = []
        for form in forms {
            if form.standalone == true {
                lines.append("- (fields outside any form)")
            } else {
                var line = "- form"
                if let name = nonEmpty(form.name) { line += " \(quoted(name))" }
                if let method = nonEmpty(form.method) { line += " [method=\(method)]" }
                if let action = nonEmpty(form.action) { line += " [action=\(action)]" }
                if let ref = form.ref { line += " [ref=\(ref)]" }
                lines.append(line)
            }
            if form.fields.isEmpty { lines.append("  - (no fields)") }
            lines += form.fields.map { "  - " + fieldText($0) }
        }
        return lines.joined(separator: "\n")
    }

    static func fieldText(_ field: Field) -> String {
        var line = field.tag
        if let type = nonEmpty(field.type), field.tag == "input" || field.tag == "button" { line += "[\(type)]" }
        if let label = nonEmpty(field.label) { line += " \(quoted(label))" }
        if let name = nonEmpty(field.name) { line += " name=\(quoted(name))" }
        // The page script masks these already; a password must not show even if one slips through.
        if let value = nonEmpty(field.value) { line += " value=" + (field.type == "password" ? SecretRedactor.mask : quoted(value)) }
        if let options = field.options, !options.isEmpty { line += " options=[" + options.map(quoted).joined(separator: ",") + "]" }
        if field.checked == true { line += " [checked]" }
        if field.required { line += " [required]" }
        if field.disabled { line += " [disabled]" }
        if let message = nonEmpty(field.validationMessage) { line += " [invalid: \(quoted(message))]" }
        if let ref = field.ref { line += " [ref=\(ref)]" }
        return line
    }

    // MARK: tables

    public struct Table: Codable, Equatable, Sendable {
        public var caption: String?
        public var headers: [String]
        public var rows: [[String]]

        public init(caption: String? = nil, headers: [String] = [], rows: [[String]] = []) {
            (self.caption, self.headers, self.rows) = (caption, headers, rows)
        }
    }

    public struct TablesReply: Decodable, Sendable {
        public let tables: [Table]
        public let next: Int?
    }

    /// Each table as a GitHub-flavored markdown table under a numbered line. A table with no header cells gets an empty
    /// header row, since the format needs one; short rows are padded to the widest.
    public static func tablesText(_ tables: [Table]) -> String {
        guard !tables.isEmpty else { return "(no tables)" }
        return tables.enumerated().map { index, table in
            let width = max(table.headers.count, table.rows.map(\.count).max() ?? 0, 1)
            let row = { (cells: [String]) in
                "| " + (0..<width).map { $0 < cells.count ? cell(cells[$0]) : "" }.joined(separator: " | ") + " |"
            }
            var lines = ["Table \(index + 1)" + (nonEmpty(table.caption).map { ": \(cell($0))" } ?? "")]
            lines.append(row(table.headers))
            lines.append("|" + Array(repeating: " --- |", count: width).joined())
            lines += table.rows.map(row)
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    static func cell(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ").replacingOccurrences(of: "|", with: "\\|")
    }

    // MARK: links

    public struct Link: Codable, Equatable, Sendable {
        public var text: String
        public var href: String
        public var ref: String?

        public init(text: String, href: String, ref: String? = nil) {
            (self.text, self.href, self.ref) = (text, href, ref)
        }
    }

    public struct LinksReply: Decodable, Sendable {
        public let links: [Link]
        public let next: Int?
    }

    /// Links in page order, each text and URL pair once, at most `limit` of them. `total` counts the distinct ones.
    public static func linksText(_ links: [Link], limit: Int) -> (text: String, total: Int) {
        var seen = Set<String>()
        let unique = links.filter { seen.insert($0.text + "\u{0}" + $0.href).inserted }
        guard !unique.isEmpty else { return ("(no links)", 0) }
        var lines = unique.prefix(limit).map { link in
            (nonEmpty(link.text).map(quoted) ?? "(no text)") + " " + link.href + (link.ref.map { " [ref=\($0)]" } ?? "")
        }.map { "- " + $0 }
        if unique.count > limit {
            lines.append("- (\(unique.count - limit) more not shown; --max-results \(unique.count) shows all)")
        }
        return (lines.joined(separator: "\n"), unique.count)
    }

    // MARK: helpers

    private static func nonEmpty(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return text
    }

    /// A JSON string literal, as snapshot lines quote names.
    static func quoted(_ text: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? text.debugDescription
    }
}
