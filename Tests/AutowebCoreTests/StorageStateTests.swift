import Foundation
import Testing
import AutowebCore

@Test func parsesPlaywrightStorageState() throws {
    let json = """
    {"cookies":[{"name":"sid","value":"abc","domain":".example.com","path":"/","expires":1900000000,"httpOnly":true,"secure":true,"sameSite":"Lax"},
                {"name":"tmp","value":"1","domain":"example.com","expires":-1,"sameSite":"None"}],
     "origins":[{"origin":"https://example.com","localStorage":[{"name":"k","value":"v"}]}]}
    """
    let state = try StorageState.parse(json)
    #expect(state.cookies == [
        .init(name: "sid", value: "abc", domain: ".example.com", path: "/", expires: 1_900_000_000, secure: true, httpOnly: true, sameSite: .lax),
        .init(name: "tmp", value: "1", domain: "example.com", sameSite: .none),
    ])
    #expect(state.origins == [.init(origin: "https://example.com", localStorage: [.init(name: "k", value: "v")])])
    #expect(state.skipped.isEmpty)
}

@Test func rejectsNonObjectsAndWrongContainerTypes() {
    #expect(throws: Failure("not storage-state JSON")) { try StorageState.parse("[]") }
    #expect(throws: Failure("not storage-state JSON")) { try StorageState.parse("nope") }
    #expect(throws: Failure("storage-state cookies must be an array")) { try StorageState.parse(#"{"cookies":{}}"#) }
    #expect(throws: Failure("storage-state origins must be an array")) { try StorageState.parse(#"{"origins":1}"#) }
}

@Test func skipsInvalidEntriesWithoutEchoingValues() throws {
    let json = """
    {"cookies":[{"name":"a","value":"tok-SECRET","domain":"x.com","secure":1},
                {"name":"b","value":null,"domain":"x.com"},
                {"name":"c","domain":"x.com","expires":true},
                {"value":"tok-SECRET","domain":"x.com"},
                {"name":"d","domain":"x.com","sameSite":"weird"}],
     "origins":[{"origin":"https://x.com","localStorage":[{"name":"k","value":5}]}, "bad", {"origin":""}]}
    """
    let state = try StorageState.parse(json)
    #expect(state.cookies.isEmpty)
    #expect(state.skipped.map(\.summary) == [
        "cookie #1: secure must be a boolean",
        "cookie #2: value must be a string",
        "cookie #3: expires must be a number",
        "cookie #4: missing name",
        "cookie #5: sameSite must be Strict, Lax or None",
        "origin #1 localStorage #1: value must be a string",
        "origin #2: expected object",
        "origin #3: origin is empty",
    ])
    #expect(!state.skipped.map(\.summary).joined().contains("SECRET"))
}

@Test func encodesBackToPlaywrightShape() throws {
    let state = StorageState(
        cookies: [.init(name: "sid", value: "abc", domain: "x.com", expires: 1_900_000_000, secure: true, sameSite: .strict),
                  .init(name: "s", value: "1", domain: "x.com")],
        origins: [.init(origin: "https://x.com", localStorage: [.init(name: "k", value: "v")])])
    let json = state.json()
    #expect(json.contains(#""expires":-1"#))
    #expect(json.contains(#""sameSite":"Strict""#))
    #expect(json.contains(#""sameSite":"Lax""#))
    #expect(json.contains("https://x.com"))
    let again = try StorageState.parse(json)
    #expect(again.cookies[0] == state.cookies[0])
    #expect(again.cookies[1].sameSite == .lax)
    #expect(again.origins == state.origins)
}
