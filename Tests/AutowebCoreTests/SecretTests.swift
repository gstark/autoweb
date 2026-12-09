import Foundation
import Testing
import AutowebCore

@Test func longSecretsHideRawEncodedAndEscapedForms() {
    let secrets: Set<String> = ["s3cr3t tok3n", "P@ss/\"x1"]
    #expect(SecretRedactor.hide(secrets, in: "got s3cr3t tok3n here") == "got <hidden> here")
    #expect(SecretRedactor.hide(secrets, in: "p=s3cr3t+tok3n&a=1") == "p=<hidden>&a=1")
    #expect(SecretRedactor.hide(secrets, in: "p=s3cr3t%20tok3n&a=1") == "p=<hidden>&a=1")
    #expect(SecretRedactor.hide(secrets, in: #"{"p":"P@ss\/\"x1"}"#) == #"{"p":"<hidden>"}"#)
    #expect(SecretRedactor.hide(secrets, in: #"{"p":"P@ss/\"x1"}"#) == #"{"p":"<hidden>"}"#)
}

@Test func groupedCardNumbersAreHidden() {
    let secrets: Set<String> = ["4242424242424242"]
    #expect(SecretRedactor.hide(secrets, in: "card 4242 4242 4242 4242") == "card <hidden>")
    #expect(SecretRedactor.hide(secrets, in: "card 4242-4242-4242-4242") == "card <hidden>")
}

@Test func shortSecretsHideOnlyAsWholeValues() {
    let secrets: Set<String> = ["123"]
    #expect(SecretRedactor.hide(secrets, in: "123") == "<hidden>")
    #expect(SecretRedactor.hide(secrets, in: "\"123\"") == "\"<hidden>\"")
    #expect(SecretRedactor.hide(secrets, in: "cvc=123&x=1") == "cvc=<hidden>&x=1")
    #expect(SecretRedactor.hide(secrets, in: #"{"cvc":"123"}"#) == #"{"cvc":"<hidden>"}"#)
    // Ports, refs and longer numbers stay intact.
    #expect(SecretRedactor.hide(secrets, in: "http://localhost:1234/x") == "http://localhost:1234/x")
    #expect(SecretRedactor.hide(secrets, in: "- button [ref=e123]") == "- button [ref=e123]")
    #expect(SecretRedactor.hide(secrets, in: "order 41235") == "order 41235")
}

@Test func redactorAppliesToArraysAndSections() {
    let redactor = SecretRedactor(["hunter22"])
    #expect(redactor.hide(in: ["a hunter22", "b"]) == ["a <hidden>", "b"])
    let sections = redactor.hide(in: [Section.result("pw hunter22"), Section("Page", "- Title: hunter22", context: true)])
    #expect(sections.map(\.text) == ["pw <hidden>", "- Title: <hidden>"])
    #expect(SecretRedactor([]).isEmpty)
    #expect(SecretRedactor([""]).isEmpty)
}

@Test func secretFileReadsFirstLineAndTrimsLineEndings() throws {
    let dir = TempDir("secret-file")
    defer { dir.cleanup() }
    try Data("pa ss\r\nsecond line\n".utf8).write(to: dir.file("s"))
    #expect(try SecretSource.read(file: dir.file("s").path) == "pa ss")
    try Data("only".utf8).write(to: dir.file("t"))
    #expect(try SecretSource.read(file: dir.file("t").path) == "only")
}

@Test func secretFileErrorsNeverEchoContent() throws {
    let dir = TempDir("secret-errors")
    defer { dir.cleanup() }
    #expect(throws: Failure("cannot read \(dir.file("missing").path)")) { try SecretSource.read(file: dir.file("missing").path) }
    try Data("\n".utf8).write(to: dir.file("empty"))
    #expect(throws: Failure("the secret is empty")) { try SecretSource.read(file: dir.file("empty").path) }
    try Data(String(repeating: "k", count: 5000).utf8).write(to: dir.file("big"))
    #expect(throws: Failure("the secret is over 4096 bytes")) { try SecretSource.read(file: dir.file("big").path) }
    // A long file is fine when its first line fits.
    try Data(("short\n" + String(repeating: "k", count: 5000)).utf8).write(to: dir.file("notes"))
    #expect(try SecretSource.read(file: dir.file("notes").path) == "short")
}

@Test func secretCommandReadsFirstLineOfOutput() throws {
    #expect(try SecretSource.read(command: "/usr/bin/printf 'tok3n\\nnotes\\n'") == "tok3n")
    #expect(throws: Failure("--secret-cmd exited with status 3")) { try SecretSource.read(command: "exit 3") }
    #expect(throws: Failure("--secret-cmd timed out after 1 s")) { try SecretSource.read(command: "/bin/sleep 5", timeout: 1) }
    #expect(SecretSource.commandTimeout == 60)
    #expect(SecretSource.maxBytes == 4096)
}

@Test func secretCommandStopsReadingEndlessOutput() throws {
    #expect(try SecretSource.read(command: "/usr/bin/yes abc") == "abc")
}

@Test func secretCommandDoesNotBlockOnGrandchildHoldingStdout() throws {
    let start = ContinuousClock.now
    let secret = try SecretSource.read(command: "/bin/sleep 5 & /usr/bin/printf 'tok3n\\n'", timeout: 5)
    #expect(secret == "tok3n")
    #expect(ContinuousClock.now - start < .seconds(2))
}

@Test func secretCommandKillsChildThatIgnoresSIGTERM() throws {
    let start = ContinuousClock.now
    #expect(throws: Failure("--secret-cmd timed out after 1 s")) {
        try SecretSource.read(command: "trap '' TERM; while :; do /bin/sleep 1; done", timeout: 1)
    }
    // 1s timeout + 2s SIGKILL grace must complete well under 6s (never hangs waiting on ignored SIGTERM).
    #expect(ContinuousClock.now - start < .seconds(6))
}
