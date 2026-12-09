import Foundation

/// How the window names a page: the sidebar, the palette and the Dashboard all show the same short forms.
public enum URLDisplay {
    /// The host (with any port) and path, without the scheme, query or a lone `/`. An address without a host, such as
    /// `data:` or `file:`, comes back unchanged; a blank page is empty.
    public static func short(_ url: String) -> String {
        guard let (components, host) = parts(url) else { return blank(url) ? "" : url }
        return host + (components.path == "/" ? "" : components.path)
    }

    /// The host with any port; the same fallbacks as `short`.
    public static func host(_ url: String) -> String {
        guard let (_, host) = parts(url) else { return blank(url) ? "" : url }
        return host
    }

    /// The page's title, else its short address, else "New Tab".
    public static func tabTitle(title: String, url: String) -> String {
        if !title.isEmpty { return title }
        let address = short(url)
        return address.isEmpty ? "New Tab" : address
    }

    private static func blank(_ url: String) -> Bool { url.isEmpty || url == "about:blank" }

    private static func parts(_ url: String) -> (URLComponents, String)? {
        guard !blank(url), let components = URLComponents(string: url), let host = components.host, !host.isEmpty else {
            return nil
        }
        return (components, host + (components.port.map { ":\($0)" } ?? ""))
    }
}
