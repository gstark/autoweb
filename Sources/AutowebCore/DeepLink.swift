import Foundation

/// A pane of the Settings window, named by the last part of `autoweb://settings/<section>`.
public enum SettingsSection: String, CaseIterable, Codable, Sendable {
    case general, appearance, extensions, passkeys
}

/// A URL that another app hands to Autoweb: one of its own `autoweb://` links, or a web page when Autoweb is the
/// default browser.
public enum DeepLink: Hashable, Sendable {
    /// `autoweb://tab/<id>`: bring the tab with this id to the front.
    case tab(Int)
    /// `autoweb://settings` (general) or `autoweb://settings/<section>`.
    case settings(SettingsSection)
    /// An `http` or `https` page to open in a tab.
    case web(URL)

    public static let scheme = "autoweb"

    /// The link for a URL, or nil for any other scheme (`javascript:`, `file:`, `data:`, ...), a tab id that is not
    /// a positive integer, an unknown settings section, or extra path parts. Scheme, host and section are
    /// case-insensitive.
    public static func parse(_ url: URL) -> DeepLink? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        switch scheme {
        case "http", "https":
            return .web(url)
        case Self.scheme:
            let parts = url.pathComponents.filter { $0 != "/" }
            switch host {
            case "tab":
                guard parts.count == 1, let text = parts.first, text.allSatisfy(\.isASCII),
                      text.allSatisfy(\.isNumber), let id = Int(text), id > 0 else { return nil }
                return .tab(id)
            case "settings":
                guard parts.count <= 1 else { return nil }
                guard let text = parts.first else { return .settings(.general) }
                return SettingsSection(rawValue: text.lowercased()).map(DeepLink.settings)
            default:
                return nil
            }
        default:
            return nil
        }
    }

    /// The link for typed or pasted text; leading and trailing whitespace is ignored.
    public static func parse(_ text: String) -> DeepLink? {
        URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap(parse)
    }

    public static func url(forTab id: Int) -> URL {
        URL(string: "\(scheme)://tab/\(id)")!
    }

    public static func url(forSettings section: SettingsSection) -> URL {
        URL(string: "\(scheme)://settings/\(section.rawValue)")!
    }
}
