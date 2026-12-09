import Foundation

/// Validation rules for workspace names shared between workspace creation and config scoping.
public enum WorkspaceName {
    public static func isValid(_ name: String) -> Bool {
        name.wholeMatch(of: #/[A-Za-z0-9._-]{1,64}/#) != nil
    }

    /// The first `workspace-<n>` not in `taken`, for a workspace the person opens without naming it.
    public static func nextAvailable(taking taken: Set<String>) -> String {
        (1...).lazy.map { "workspace-\($0)" }.first { !taken.contains($0) }!
    }

    public static func validate(_ name: String) throws {
        guard isValid(name) else {
            throw Failure("a workspace name is 1 to 64 letters, digits, dots, dashes or underscores; not '\(name)'")
        }
    }
}
