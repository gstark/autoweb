import Foundation

/// Validation rules for workspace names shared between workspace creation and config scoping.
public enum WorkspaceName {
    public static func isValid(_ name: String) -> Bool {
        name.wholeMatch(of: #/[A-Za-z0-9._-]{1,64}/#) != nil
    }

    public static func validate(_ name: String) throws {
        guard isValid(name) else {
            throw Failure("a workspace name is 1 to 64 letters, digits, dots, dashes or underscores; not '\(name)'")
        }
    }
}
