import Foundation

/// A point-in-time health and status snapshot of one open workspace.
public struct WorkspaceStatusEntry: Codable, Equatable, Sendable {
    public var name: String
    /// `"ephemeral"` or the named profile's name.
    public var profile: String
    public var tabCount: Int
    public var unloadedTabs: Int
    public var frozenTabs: Int
    public var currentURL: String?
    public var currentTitle: String?
    public var isWorking: Bool
    /// Active `ask` prompt text, with workspace secrets redacted.
    public var askQuestion: String?
    public var unreadConsoleErrors: Int
    public var failedRequests: Int
    public var lastCommand: String?
    /// ISO 8601 timestamp of `lastCommand`.
    public var lastCommandAt: String?

    public init(
        name: String,
        profile: String,
        tabCount: Int,
        unloadedTabs: Int = 0,
        frozenTabs: Int = 0,
        currentURL: String? = nil,
        currentTitle: String? = nil,
        isWorking: Bool = false,
        askQuestion: String? = nil,
        unreadConsoleErrors: Int = 0,
        failedRequests: Int = 0,
        lastCommand: String? = nil,
        lastCommandAt: String? = nil
    ) {
        self.name = name
        self.profile = profile
        self.tabCount = tabCount
        self.unloadedTabs = unloadedTabs
        self.frozenTabs = frozenTabs
        self.currentURL = currentURL
        self.currentTitle = currentTitle
        self.isWorking = isWorking
        self.askQuestion = askQuestion
        self.unreadConsoleErrors = unreadConsoleErrors
        self.failedRequests = failedRequests
        self.lastCommand = lastCommand
        self.lastCommandAt = lastCommandAt
    }
}

/// Pure-Swift formatting, redaction, and section rendering for `autoweb ws status [name]`.
public enum WorkspaceStatus {
    public static let emptyMessage = "(no open workspaces)"

    public static func formatTimestamp(_ date: Date) -> String {
        date.ISO8601Format()
    }

    /// Hides a workspace's known secrets in text fields that may reflect them (`askQuestion`, `currentURL`, `currentTitle`).
    public static func redact(_ entry: WorkspaceStatusEntry, secrets: Set<String>) -> WorkspaceStatusEntry {
        guard !secrets.isEmpty else { return entry }
        let redactor = SecretRedactor(secrets)
        var copy = entry
        copy.askQuestion = copy.askQuestion.map { redactor.hide(in: $0) }
        copy.currentURL = copy.currentURL.map { redactor.hide(in: $0) }
        copy.currentTitle = copy.currentTitle.map { redactor.hide(in: $0) }
        return copy
    }

    /// One compact, readable summary line per workspace, or `"(no open workspaces)"` when empty.
    public static func formatLines(_ entries: [WorkspaceStatusEntry]) -> String {
        guard !entries.isEmpty else { return emptyMessage }
        return entries.map(formatLine).joined(separator: "\n")
    }

    public static func formatLine(_ entry: WorkspaceStatusEntry) -> String {
        var parts: [String] = [
            "profile \(entry.profile)",
            entry.isWorking ? "working" : "idle",
            tabSummary(entry),
        ]

        let cleanTitle = entry.currentTitle.map(singleLine).flatMap { $0.isEmpty ? nil : $0 }
        let cleanURL = entry.currentURL.map(singleLine).flatMap { $0.isEmpty ? nil : $0 }
        switch (cleanTitle, cleanURL) {
        case let (title?, url?): parts.append("\(title) <\(url)>")
        case let (nil, url?): parts.append("<\(url)>")
        case let (title?, nil): parts.append(title)
        case (nil, nil): break
        }

        if entry.unreadConsoleErrors > 0 {
            parts.append("\(entry.unreadConsoleErrors) console error\(entry.unreadConsoleErrors == 1 ? "" : "s")")
        }
        if entry.failedRequests > 0 {
            parts.append("\(entry.failedRequests) failed request\(entry.failedRequests == 1 ? "" : "s")")
        }
        if let question = entry.askQuestion.map(singleLine), !question.isEmpty {
            parts.append("ask: \"\(question)\"")
        }
        if let last = lastCommandSummary(entry) {
            parts.append(last)
        }
        return "- \(entry.name): " + parts.joined(separator: ", ")
    }

    /// Structured `- Key: value` fields for a single workspace so `--json` produces a key-value object.
    public static func formatFields(_ entry: WorkspaceStatusEntry) -> String {
        var lines = [
            "- Name: \(singleLine(entry.name))",
            "- Profile: \(singleLine(entry.profile))",
            "- State: \(entry.isWorking ? "working" : "idle")",
            "- Tabs: \(entry.tabCount)",
            "- Unloaded tabs: \(entry.unloadedTabs)",
            "- Frozen tabs: \(entry.frozenTabs)",
        ]
        if let url = entry.currentURL.map(singleLine), !url.isEmpty {
            lines.append("- URL: \(url)")
        }
        if let title = entry.currentTitle.map(singleLine), !title.isEmpty {
            lines.append("- Title: \(title)")
        }
        if let question = entry.askQuestion.map(singleLine), !question.isEmpty {
            lines.append("- Ask: \(question)")
        }
        lines.append("- Console errors: \(entry.unreadConsoleErrors)")
        lines.append("- Failed requests: \(entry.failedRequests)")
        if let lastCommand = entry.lastCommand.map(singleLine), !lastCommand.isEmpty {
            lines.append("- Last command: \(lastCommand)")
        }
        if let lastCommandAt = entry.lastCommandAt.map(singleLine), !lastCommandAt.isEmpty {
            lines.append("- Last command at: \(lastCommandAt)")
        }
        return lines.joined(separator: "\n")
    }

    /// Builds `Output`-compatible sections: `.fields` for a single named workspace, `.lines` for the overview list.
    public static func sections(for entries: [WorkspaceStatusEntry], single: Bool = false) -> [Section] {
        if single, let entry = entries.first {
            return [Section("Workspace", formatFields(entry), format: .fields)]
        }
        return [Section("Workspaces", formatLines(entries), format: .lines)]
    }

    private static func tabSummary(_ entry: WorkspaceStatusEntry) -> String {
        let base = "\(entry.tabCount) tab\(entry.tabCount == 1 ? "" : "s")"
        var qualifiers: [String] = []
        if entry.unloadedTabs > 0 { qualifiers.append("\(entry.unloadedTabs) unloaded") }
        if entry.frozenTabs > 0 { qualifiers.append("\(entry.frozenTabs) frozen") }
        guard !qualifiers.isEmpty else { return base }
        return "\(base) (\(qualifiers.joined(separator: ", ")))"
    }

    private static func lastCommandSummary(_ entry: WorkspaceStatusEntry) -> String? {
        let cmd = entry.lastCommand.map(singleLine).flatMap { $0.isEmpty ? nil : $0 }
        let at = entry.lastCommandAt.map(singleLine).flatMap { $0.isEmpty ? nil : $0 }
        switch (cmd, at) {
        case let (cmd?, at?): return "last: \(cmd) @ \(at)"
        case let (cmd?, nil): return "last: \(cmd)"
        case let (nil, at?): return "last @ \(at)"
        case (nil, nil): return nil
        }
    }

    private static func singleLine(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
