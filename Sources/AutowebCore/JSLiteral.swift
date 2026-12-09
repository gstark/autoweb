import Foundation

/// Safe JavaScript literal encoders. JSON allows raw U+2028/U+2029 line/paragraph separators, which break older JS
/// parsers inside string literals; every helper here escapes them to `\u2028` and `\u2029`.
public enum JSLiteral {
    /// Encodes a Swift `String` as a JavaScript string literal without escaping forward slashes.
    public static func string(_ value: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let raw = (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
        return escapeLineSeparators(raw)
    }

    /// Encodes an `Encodable` value as a deterministic JS-safe JSON expression (sorted keys, unescaped slashes).
    public static func encode<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let raw = (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
        return escapeLineSeparators(raw)
    }

    /// Encodes a Foundation JSON object (such as `[String: Any]` or `[Any]`) via `JSONSerialization` as a JS-safe JSON
    /// expression without escaping slashes.
    public static func encodeJSONObject(_ object: Any) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else {
            return "{}"
        }
        return escapeLineSeparators(String(decoding: data, as: UTF8.self))
    }

    private static func escapeLineSeparators(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }
}
