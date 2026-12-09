import Foundation

/// The Dock badge and the macOS notification for workspaces whose agent waits on `autoweb ask`.
public enum AskBadge {
    /// One workspace's open question: the tab with the ask bar and what the agent asked.
    public struct Wait: Equatable, Sendable {
        public let workspace: String
        public let tabID: Int
        public let question: String

        public init(workspace: String, tabID: Int, question: String) {
            self.workspace = workspace
            self.tabID = tabID
            self.question = question
        }
    }

    /// The questions that appeared or changed, and the workspaces whose question went away; both by workspace name.
    public struct Change: Equatable, Sendable {
        public let started: [Wait]
        public let ended: [String]
    }

    public static let bodyLimit = 180

    /// nil (no badge) when nobody waits.
    public static func dockBadgeLabel(waitingCount: Int) -> String? {
        waitingCount > 0 ? "\(waitingCount)" : nil
    }

    public static func notificationTitle(workspace: String) -> String { "Autoweb: \(workspace)" }

    /// One per workspace, so a new question replaces the last one and the end of an ask removes it.
    public static func notificationIdentifier(workspace: String) -> String { "ask-\(workspace)" }

    /// The question on one line, with the workspace's secrets hidden, cut at a word to at most `bodyLimit` characters.
    public static func notificationBody(question: String, secrets: Set<String> = []) -> String {
        let line = SecretRedactor.hide(secrets, in: question)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard line.count > bodyLimit else { return line }
        let cut = line.prefix(bodyLimit - 1)
        let atWord = cut.lastIndex(of: " ").map { cut[..<$0] } ?? cut
        return atWord + "…"
    }

    /// What changed between two looks at the waiting workspaces, keyed by workspace name.
    public static func transition(from old: [String: Wait], to new: [String: Wait]) -> Change {
        Change(
            started: new.values.filter { old[$0.workspace] != $0 }.sorted { $0.workspace < $1.workspace },
            ended: old.keys.filter { new[$0] == nil }.sorted())
    }
}
