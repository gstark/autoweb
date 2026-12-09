import Foundation
import Testing
@testable import AutowebCore

private func run(_ argv: String...) throws -> Invocation {
    guard case .run(let invocation) = try CLIParser.parse(argv) else {
        Issue.record("expected a command for \(argv)")
        return Invocation(command: "")
    }
    return invocation
}

private func expectError(_ argv: String..., contains needles: [String], sourceLocation: SourceLocation = #_sourceLocation) {
    do {
        _ = try CLIParser.parse(argv)
        Issue.record("expected error for \(argv)", sourceLocation: sourceLocation)
    } catch {
        let message = "\(error)"
        for needle in needles {
            #expect(message.contains(needle), "expected \(argv) error '\(message)' to contain '\(needle)'", sourceLocation: sourceLocation)
        }
    }
}

@Test func storageCommandsParseWithLocalScopeByDefault() throws {
    let list = try run("storage", "list")
    #expect(list.command == "storage list")
    #expect(list.args.isEmpty)
    #expect(list.options["scope"] == nil)

    let get = try run("storage", "get", "token")
    #expect(get.command == "storage get")
    #expect(get.args == ["token"])

    let set = try run("storage", "set", "token", "abc")
    #expect(set.command == "storage set")
    #expect(set.args == ["token", "abc"])

    #expect(try run("storage", "delete", "token").args == ["token"])
    #expect(try run("storage", "clear").command == "storage clear")
}

@Test func storageScopeTakesLocalOrSession() throws {
    #expect(try run("storage", "list", "--scope", "session").options["scope"] == "session")
    #expect(try run("storage", "get", "k", "--scope=local").options["scope"] == "local")
    #expect(try run("storage", "clear", "--scope", "session").options["scope"] == "session")
    expectError("storage", "list", "--scope", "cookies", contains: ["--scope", "local", "session", "cookies"])
    expectError("cookie", "list", "--scope", "session", contains: ["cookie list", "--scope"])
}

@Test func storageArgumentCounts() {
    expectError("storage", "get", contains: ["usage: autoweb storage get <key>"])
    expectError("storage", "set", "k", contains: ["usage: autoweb storage set <key> <value>"])
    expectError("storage", "delete", "a", "b", contains: ["usage: autoweb storage delete <key>"])
    expectError("storage", "list", "x", contains: ["usage: autoweb storage list"])
    expectError("storage", "wipe", contains: ["unknown storage command 'wipe'", "list", "clear"])
}

@Test func storageSetTakesItsValueFromASecretSource() throws {
    let viaCmd = try run("storage", "set", "token", "--secret-cmd", "pass show site")
    #expect(viaCmd.args == ["token"])
    #expect(viaCmd.secretCommand == "pass show site")

    let viaFile = try run("storage", "set", "token", "--secret-file", "pw.txt", "--scope", "session")
    #expect(viaFile.secretFile == "pw.txt")
    #expect(viaFile.options["scope"] == "session")

    expectError("storage", "set", "token", "value", "--secret-file", "pw.txt", contains: ["storage set", "--secret-file", "no value"])
    expectError("storage", "get", "token", "--secret-file", "pw.txt", contains: ["storage get", "--secret-file"])
}

@Test func storageSetSecretIsBoundAsTheValueAndHidden() throws {
    var invocation = try run("storage", "set", "token", "--secret-file", "pw.txt")
    let secrets = try CLIRunner.bindSecrets(&invocation, secret: "s3cret-value")
    #expect(invocation.args == ["token", "s3cret-value"])
    #expect(invocation.options["secret"] == "")
    #expect(invocation.options["proxy-password"] == nil)
    #expect(secrets == ["s3cret-value"])
}

@Test func tabCloneTakesNoArguments() throws {
    let clone = try run("tab", "clone")
    #expect(clone.command == "tab clone")
    #expect(clone.args.isEmpty)
    expectError("tab", "clone", "2", contains: ["usage: autoweb tab clone"])
}

@Test func storageAndTabCloneHaveHelp() throws {
    let group = try CommandRegistry.help(["storage"])
    for verb in ["storage list", "storage get <key>", "storage set <key> <value>", "storage delete <key>", "storage clear"] {
        #expect(group.contains(verb), "storage help lacks \(verb): \(group)")
    }
    #expect(group.contains("localStorage and sessionStorage"))
    #expect(try CommandRegistry.help(["storage", "set"]).contains("--scope <local|session>"))
    #expect(try CommandRegistry.help(["tab"]).contains("tab clone"))
}

@Test func screenshotAnnotateFlagParsesAndAppearsInHelp() throws {
    let basic = try run("screenshot", "--annotate")
    #expect(basic.command == "screenshot")
    #expect(basic.args.isEmpty)
    #expect(basic.options["annotate"] == "")

    let combined = try run("screenshot", "#card", "--full-page", "--2x", "--format", "jpeg", "--annotate")
    #expect(combined.command == "screenshot")
    #expect(combined.args == ["#card"])
    #expect(combined.options["annotate"] == "")
    #expect(combined.options["full-page"] == "")
    #expect(combined.options["2x"] == "")
    #expect(combined.options["format"] == "jpeg")

    // --annotate is a boolean flag and only valid on screenshot.
    #expect(throws: Failure("--annotate takes no value")) {
        _ = try CLIParser.parse(["screenshot", "--annotate=yes"])
    }
    #expect(throws: Failure("click does not take --annotate; run autoweb help click")) {
        _ = try CLIParser.parse(["click", "e1", "--annotate"])
    }

    let help = try CommandRegistry.help(["screenshot"])
    #expect(help.contains("--annotate"))
    #expect(help.contains("overlay [eN] snapshot ref badges on visible elements before capturing"))
}
