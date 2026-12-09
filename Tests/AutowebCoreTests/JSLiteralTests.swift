import Foundation
import JavaScriptCore
import Testing
import AutowebCore

@Test func jsLiteralStringEscapesLineSeparatorsAndKeepsSlashes() throws {
    let text = "a/b\n\"q\"\u{2028}sep\u{2029}end"
    let encoded = JSLiteral.string(text)
    #expect(!encoded.contains("\u{2028}"))
    #expect(!encoded.contains("\u{2029}"))
    #expect(encoded.contains("\\u2028"))
    #expect(encoded.contains("\\u2029"))
    #expect(encoded.contains("a/b"))
    #expect(PageScripts.jsString(text) == encoded)

    let context = try #require(JSContext())
    #expect(context.evaluateScript(encoded)?.toString() == text)
}

@Test func jsLiteralEncodeProducesDeterministicJSSafeJSON() throws {
    let dict = ["z": "1\u{2028}2", "a": "https://example.com/\u{2029}"]
    let encoded = JSLiteral.encode(dict)
    #expect(!encoded.contains("\u{2028}") && !encoded.contains("\u{2029}"))
    #expect(encoded.contains("https://example.com/"))
    // Sorted keys: "a" appears before "z".
    let aPos = try #require(encoded.range(of: "\"a\"")).lowerBound
    let zPos = try #require(encoded.range(of: "\"z\"")).lowerBound
    #expect(aPos < zPos)

    let context = try #require(JSContext())
    let roundTripped = context.evaluateScript("(\(encoded)).z")?.toString()
    #expect(roundTripped == "1\u{2028}2")
}

@Test func jsLiteralEncodeJSONObjectAndPageScriptsCallEscapeLineSeparators() throws {
    let args: [String: Any] = ["target": "line\u{2028}break\u{2029}here", "url": "https://a.example/x"]
    let obj = JSLiteral.encodeJSONObject(args)
    #expect(!obj.contains("\u{2028}") && !obj.contains("\u{2029}"))
    #expect(obj.contains("\\u2028") && obj.contains("\\u2029"))

    let script = PageScripts.callWithCore("return a.target;", args)
    #expect(!script.contains("\u{2028}") && !script.contains("\u{2029}"))
    #expect(script.contains("\\u2028") && script.contains("\\u2029"))
}
