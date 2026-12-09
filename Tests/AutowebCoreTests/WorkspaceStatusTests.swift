import Foundation
import Testing
import AutowebCore

private func parseRun(_ argv: String...) throws -> Invocation {
    guard case .run(let invocation) = try CLIParser.parse(argv) else {
        Issue.record("expected a command for \(argv)")
        return Invocation(command: "")
    }
    return invocation
}

@Test func parseWSStatusNoArgs() throws {
    let plain = try parseRun("ws", "status")
    #expect(plain.command == "ws status")
    #expect(plain.args.isEmpty)

    let asJSON = try parseRun("--json", "ws", "status")
    #expect(asJSON.command == "ws status")
    #expect(asJSON.args.isEmpty)
    #expect(asJSON.json)
}

@Test func parseWSStatusWithName() throws {
    let named = try parseRun("ws", "status", "foo")
    #expect(named.command == "ws status")
    #expect(named.args == ["foo"])
}

@Test func parseWSStatusRejectsTooManyArgs() {
    #expect(throws: Failure("usage: autoweb ws status [name]")) {
        try CLIParser.parse(["ws", "status", "foo", "bar"])
    }
}

@Test func helpIncludesWSStatus() throws {
    let groupHelp = try CommandRegistry.help(["ws"])
    #expect(groupHelp.contains("ws status [name]"))
    let cmdHelp = try CommandRegistry.help(["ws", "status"])
    #expect(cmdHelp.hasPrefix("usage: autoweb ws status [name]"))
}

@Test func formatEmptyWorkspaces() throws {
    #expect(WorkspaceStatus.formatLines([]) == "(no open workspaces)")
    let sections = WorkspaceStatus.sections(for: [])
    #expect(Output.markdown(sections) == "### Workspaces\n(no open workspaces)")
    let json = try #require(try JSONSerialization.jsonObject(with: Data(Output.json(sections, ok: true).utf8)) as? [String: Any])
    #expect(json["ok"] as? Bool == true)
    #expect(json["workspaces"] as? [String] == ["(no open workspaces)"])
}

@Test func formatHealthyWorkspace() {
    let entry = WorkspaceStatusEntry(
        name: "main",
        profile: "work",
        tabCount: 2,
        unloadedTabs: 0,
        frozenTabs: 0,
        currentURL: "https://app.example.com/dashboard",
        currentTitle: "Dashboard",
        isWorking: false,
        askQuestion: nil,
        unreadConsoleErrors: 0,
        failedRequests: 0,
        lastCommand: "goto",
        lastCommandAt: "2026-12-09T12:00:00Z"
    )
    let formatted = WorkspaceStatus.formatLines([entry])
    #expect(formatted.contains("- main:"))
    #expect(formatted.contains("profile work"))
    #expect(formatted.contains("idle"))
    #expect(formatted.contains("2 tabs"))
    #expect(formatted.contains("Dashboard <https://app.example.com/dashboard>"))
    #expect(formatted.contains("last: goto @ 2026-12-09T12:00:00Z"))
    #expect(!formatted.contains("unloaded"))
    #expect(!formatted.contains("frozen"))
    #expect(!formatted.contains("console error"))
    #expect(!formatted.contains("failed request"))
    #expect(!formatted.contains("ask:"))
}

@Test func formatWorkspaceWithErrorsAskAndTabCounts() {
    let entry = WorkspaceStatusEntry(
        name: "checkout",
        profile: "ephemeral",
        tabCount: 3,
        unloadedTabs: 1,
        frozenTabs: 1,
        currentURL: "https://shop.example/pay",
        currentTitle: "Checkout",
        isWorking: true,
        askQuestion: "Complete 2FA\nand click Done",
        unreadConsoleErrors: 2,
        failedRequests: 1,
        lastCommand: "ask",
        lastCommandAt: "2026-12-09T12:01:00Z"
    )
    let formatted = WorkspaceStatus.formatLines([entry])
    #expect(formatted.split(separator: "\n").count == 1)
    #expect(formatted.contains("- checkout:"))
    #expect(formatted.contains("profile ephemeral"))
    #expect(formatted.contains("working"))
    #expect(formatted.contains("3 tabs (1 unloaded, 1 frozen)"))
    #expect(formatted.contains("Checkout <https://shop.example/pay>"))
    #expect(formatted.contains("2 console errors"))
    #expect(formatted.contains("1 failed request"))
    #expect(formatted.contains("ask: \"Complete 2FA and click Done\""))
    #expect(formatted.contains("last: ask @ 2026-12-09T12:01:00Z"))
}

@Test func formatSingleWorkspaceFieldsAndJSON() throws {
    let entry = WorkspaceStatusEntry(
        name: "debug",
        profile: "shared",
        tabCount: 3,
        unloadedTabs: 1,
        frozenTabs: 2,
        currentURL: "https://app.example/err",
        currentTitle: "Line 1\n- Name: spoofed",
        isWorking: true,
        askQuestion: "Sign in\n- Profile: fake",
        unreadConsoleErrors: 4,
        failedRequests: 2,
        lastCommand: "click",
        lastCommandAt: "2026-12-09T12:05:00Z"
    )
    let sections = WorkspaceStatus.sections(for: [entry], single: true)
    let json = try #require(try JSONSerialization.jsonObject(with: Data(Output.json(sections, ok: true).utf8)) as? [String: Any])
    let ws = try #require(json["workspace"] as? [String: String])
    #expect(ws["name"] == "debug")
    #expect(ws["profile"] == "shared")
    #expect(ws["state"] == "working")
    #expect(ws["tabs"] == "3")
    #expect(ws["unloaded tabs"] == "1")
    #expect(ws["frozen tabs"] == "2")
    #expect(ws["url"] == "https://app.example/err")
    #expect(ws["title"] == "Line 1 - Name: spoofed")
    #expect(ws["ask"] == "Sign in - Profile: fake")
    #expect(ws["console errors"] == "4")
    #expect(ws["failed requests"] == "2")
    #expect(ws["last command"] == "click")
    #expect(ws["last command at"] == "2026-12-09T12:05:00Z")
}

@Test func redactSecretsInAskQuestion() {
    let raw = WorkspaceStatusEntry(
        name: "login",
        profile: "ephemeral",
        tabCount: 1,
        currentURL: "https://example.com/?token=s3cr3t-pass",
        currentTitle: "Sign in s3cr3t-pass",
        isWorking: true,
        askQuestion: "Enter MFA code after using s3cr3t-pass"
    )
    let redacted = WorkspaceStatus.redact(raw, secrets: ["s3cr3t-pass"])
    #expect(redacted.askQuestion == "Enter MFA code after using <hidden>")
    #expect(redacted.currentURL == "https://example.com/?token=<hidden>")
    #expect(redacted.currentTitle == "Sign in <hidden>")

    let line = WorkspaceStatus.formatLines([redacted])
    #expect(!line.contains("s3cr3t-pass"))
    #expect(line.contains("ask: \"Enter MFA code after using <hidden>\""))

    let fields = WorkspaceStatus.formatFields(redacted)
    #expect(!fields.contains("s3cr3t-pass"))
    #expect(fields.contains("- Ask: Enter MFA code after using <hidden>"))
}

@Test func entryRoundTripsThroughJSON() throws {
    let entry = WorkspaceStatusEntry(
        name: "w1",
        profile: "ephemeral",
        tabCount: 1,
        unloadedTabs: 0,
        frozenTabs: 1,
        currentURL: "https://example.com",
        currentTitle: "Example",
        isWorking: false,
        askQuestion: "Approve login",
        unreadConsoleErrors: 3,
        failedRequests: 2,
        lastCommand: "open",
        lastCommandAt: "2026-12-09T12:00:00Z"
    )
    let data = try JSONEncoder().encode(entry)
    let decoded = try JSONDecoder().decode(WorkspaceStatusEntry.self, from: data)
    #expect(decoded == entry)
}
