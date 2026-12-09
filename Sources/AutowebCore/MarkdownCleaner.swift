import Foundation

/// Cleans extracted markdown so embedded base64 image payloads never bloat agent context.
public enum MarkdownCleaner {
    // Matches markdown images whose target is a base64 data:image URI (with optional angle brackets and title).
    private static let markdownDataImage = try! NSRegularExpression(
        pattern: #"!\[[^\]]*\]\(\s*<?data:image/[A-Za-z0-9.+-]+;base64,[A-Za-z0-9+/=\s_-]+>?(?:\s+(?:"[^"]*"|'[^']*'))?\s*\)"#,
        options: [.caseInsensitive]
    )
    // Matches inline HTML <img> tags carrying a base64 data:image src.
    private static let htmlDataImage = try! NSRegularExpression(
        pattern: #"<img\b[^>]*\bsrc\s*=\s*(?:"data:image/[^"]*;base64,[^"]*"|'data:image/[^']*;base64,[^']*')[^>]*>"#,
        options: [.caseInsensitive]
    )
    // Catches any remaining bare or reference-style data:image/...;base64,... URIs.
    private static let bareDataImage = try! NSRegularExpression(
        pattern: #"data:image/[A-Za-z0-9.+-]+;base64,[A-Za-z0-9+/=_-]+"#,
        options: [.caseInsensitive]
    )

    /// Replaces `data:image/...;base64,...` images and URIs in markdown with `[image]` placeholders.
    public static func stripDataURIImages(_ markdown: String) -> String {
        guard markdown.range(of: "data:image/", options: .caseInsensitive) != nil else { return markdown }
        var out = markdown
        for regex in [markdownDataImage, htmlDataImage, bareDataImage] {
            out = regex.stringByReplacingMatches(
                in: out,
                range: NSRange(out.startIndex..., in: out),
                withTemplate: "[image]"
            )
        }
        return out
    }
}
