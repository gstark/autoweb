import Foundation
import Testing
@testable import AutowebCore

private func batchError(_ body: () throws -> Any) -> String? {
    do {
        _ = try body()
        return nil
    } catch {
        return "\(error)"
    }
}

private func batch(_ argv: String...) throws -> Invocation {
    guard case .run(let invocation) = try CLIParser.parse(argv) else { throw Failure("expected a command") }
    return invocation
}

// MARK: Input formats

@Test func batchParsesArgvArrays() throws {
    let steps = try Batch.parse(#"[["fill","e1","Alice","--submit"], ["click","e2"]]"#)
    #expect(steps == [["fill", "e1", "Alice", "--submit"], ["click", "e2"]])
}

@Test func batchParsesStepObjects() throws {
    let steps = try Batch.parse(#"[{"command":"fill","args":["e1","--Alice"],"options":{"submit":"true"}}, {"command":"tab new"}]"#)
    #expect(steps == [["fill", "--submit", "--", "e1", "--Alice"], ["tab", "new", "--"]])
}

@Test func batchObjectOptionsTakeBooleansNumbersAndLists() throws {
    let steps = try Batch.parse(#"""
        [{"command":"click","args":["e1"],"options":{"force":true,"instant":false,"timeout":5}},
         {"command":"net mock","args":["*/api"],"options":{"header":["A: 1","B: 2"]}}]
        """#)
    #expect(steps[0] == ["click", "--force", "--timeout", "5", "--", "e1"])
    #expect(steps[1] == ["net", "mock", "--header", "A: 1", "--header", "B: 2", "--", "*/api"])
}

@Test func batchParsesJSONLines() throws {
    let steps = try Batch.parse("""
        ["click","e2"]

        {"command":"press","args":["Enter"]}
        """)
    #expect(steps == [["click", "e2"], ["press", "--", "Enter"]])
}

@Test func batchTreatsOneArgvLineAsOneStep() throws {
    #expect(try Batch.parse(#"["click","e2"]"#) == [["click", "e2"]])
}

@Test func batchRejectsMalformedInput() {
    #expect(batchError { try Batch.parse("") }?.contains("no steps") == true)
    #expect(batchError { try Batch.parse("[]") }?.contains("no steps") == true)
    #expect(batchError { try Batch.parse("click e2") }?.contains("batch step 1") == true)
    #expect(batchError { try Batch.parse(#"[["click", 3]]"#) }?.contains("batch step 1") == true)
    #expect(batchError { try Batch.parse(#"[{"args":["e1"]}]"#) }?.contains("command") == true)
    #expect(batchError { try Batch.parse(#"[{"command":"click","target":"e1"}]"#) }?.contains("target") == true)
    #expect(batchError { try Batch.parse(#"[{"command":"click","options":{"bogus":"1"}}]"#) }?.contains("--bogus") == true)
    #expect(batchError { try Batch.parse(#"[{"command":"click","options":{"force":"maybe"}}]"#) }?.contains("--force") == true)
    #expect(batchError { try Batch.parse("[\"click\",\"e1\"]\n{bad") }?.contains("batch step 2") == true)
}

@Test func batchCapsStepsAndBytes() {
    let many = "[" + Array(repeating: #"["back"]"#, count: Batch.maxSteps + 1).joined(separator: ",") + "]"
    #expect(batchError { try Batch.parse(many) }?.contains("at most \(Batch.maxSteps) steps") == true)
    let big = String(repeating: " ", count: Batch.maxBytes + 1)
    #expect(batchError { try Batch.parse(big) }?.contains("larger than") == true)
}

// MARK: Validation and inheritance

@Test func batchStepsInheritGlobalOptions() throws {
    let top = try batch("-w", "task", "-p", "work", "--instant", "--timeout", "7", "batch")
    let steps = try Batch.invocations([["click", "e1"], ["wait", "e2", "--timeout", "30"]], batch: top)
    #expect(steps.map(\.command) == ["click", "wait"])
    #expect(steps.allSatisfy { $0.workspace == "task" && $0.profile == "work" && $0.instant })
    #expect(steps.map(\.timeout) == [7, 30])
}

@Test func batchRejectsInvalidSteps() throws {
    let top = try batch("batch")
    func error(_ step: [String]) -> String? { batchError { try Batch.invocations([["back"], step], batch: top) } }
    #expect(error(["batch"])?.contains("batch step 2: batch cannot run inside a batch") == true)
    for command in [["help"], ["version"], ["install", "cli"], ["update", "check"], ["serve", "status"]] {
        #expect(error(command)?.hasPrefix("batch step 2: ") == true, "\(command)")
    }
    #expect(error(["clik", "e1"])?.contains("batch step 2: unknown command 'clik'") == true)
    #expect(error(["click"])?.contains("batch step 2: usage: autoweb click") == true)
    #expect(error(["click", "e1", "--submit"])?.contains("batch step 2: click does not take --submit") == true)
    #expect(error(["click", "e1", "--json"])?.contains("batch step 2:") == true)
    #expect(error(["click", "e1", "-w", "other"])?.contains("batch step 2:") == true)
    #expect(error([])?.contains("batch step 2:") == true)
}

@Test func batchStepMayRepeatTheBatchWorkspace() throws {
    let top = try batch("-w", "task", "batch")
    #expect(try Batch.invocations([["click", "e1", "-w", "task"]], batch: top)[0].workspace == "task")
}

// MARK: Wire format

@Test func batchStepsRoundTripThroughOneOption() throws {
    let steps = [
        Request(workspace: "a", command: "fill", args: ["e1", "x"], options: ["submit": ""], timeout: 5),
        Request(workspace: "a", command: "click", args: ["e2"], options: [:]),
    ]
    let encoded = try Batch.encode(steps)
    #expect(try Batch.decode(encoded) == steps)
    #expect(batchError { try Batch.decode(nil) } != nil)
    #expect(batchError { try Batch.decode("[]") } != nil)
}

@Test func batchTimeoutCoversEveryStep() {
    let steps = [
        Request(workspace: "a", command: "click", args: ["e1"], options: [:], timeout: 5),
        Request(workspace: "a", command: "click", args: ["e2"], options: [:]),
        Request(workspace: "a", command: "ask", args: ["ok?"], options: [:]),
    ]
    #expect(Batch.timeout(of: steps) == 5 + 120 + 600)
}

@Test func batchStepLabelIsShort() {
    let step = Request(workspace: "a", command: "fill", args: ["e1", String(repeating: "x", count: 200)], options: [:])
    let label = Batch.label(step)
    #expect(label.hasPrefix("fill e1 xxx"))
    #expect(label.count <= 80)
}

// MARK: CLIRunner

private final class BatchFiles: CLIFileBridge {
    let input: String
    var secretsRead: [String] = []
    let versionSuffix = ""
    let appLocation = "here"
    init(_ input: String) { self.input = input }
    func batchInput(_ invocation: Invocation) throws -> String { input }
    func secret(for invocation: Invocation) throws -> String? {
        guard let command = invocation.secretCommand else { return nil }
        secretsRead.append(command)
        return "pw-\(command)"
    }
    func prepare(_ invocation: inout Invocation) throws -> Bool { invocation.out != nil && invocation.command != "screenshot" }
    func saveAnswer(_ text: String) throws -> String { "saved" }
    func collect(artifact path: String) throws -> String? { nil }
    func cleanUp() {}
}

private final class Sent: @unchecked Sendable {
    var requests: [(Request, Int)] = []
}

private func host(_ sent: Sent, reply: @escaping @Sendable (Request) -> Response) -> CLIHost {
    CLIHost(isRunning: { true }, send: { request, timeout in
        sent.requests.append((request, timeout))
        return reply(request)
    })
}

@Test func batchSendsOneRequestWithEveryStep() throws {
    let sent = Sent()
    let files = BatchFiles(#"[["fill","e1","Alice"],["click","e2"]]"#)
    let rendered = CLIRunner.run(try batch("-w", "t", "batch"), defaultWorkspace: "default",
                                 host: host(sent) { _ in Response(ok: true, sections: [Section("Batch", "1. fill -> ok")]) },
                                 files: files)
    #expect(rendered.exitCode == 0)
    #expect(sent.requests.count == 1)
    let (request, wait) = sent.requests[0]
    #expect(request.command == "batch" && request.args.isEmpty && request.workspace == "t")
    let steps = try Batch.decode(request.options["steps"])
    #expect(steps.map(\.command) == ["fill", "click"])
    #expect(steps.allSatisfy { $0.workspace == "t" })
    #expect(request.timeout == 240)
    #expect(wait == 250)
}

@Test func batchStopsBeforeSendingWhenAStepIsInvalid() throws {
    let sent = Sent()
    let rendered = CLIRunner.run(try batch("batch"), defaultWorkspace: "default",
                                 host: host(sent) { _ in Response(ok: true, sections: []) },
                                 files: BatchFiles(#"[["click","e1"],["batch"]]"#))
    #expect(rendered.exitCode != 0)
    #expect(rendered.stderr.contains("batch step 2"))
    #expect(sent.requests.isEmpty)
}

@Test func batchResolvesSecretsPerStepAndRedactsThem() throws {
    let sent = Sent()
    let files = BatchFiles(#"[["fill","e1","--secret-cmd","one"],["fill","e2","--secret-cmd","two"]]"#)
    let rendered = CLIRunner.run(try batch("batch"), defaultWorkspace: "default",
                                 host: host(sent) { _ in
                                     Response(ok: false, sections: [Section("Batch", "echo pw-one pw-two")], error: "saw pw-two")
                                 }, files: files)
    #expect(files.secretsRead == ["one", "two"])
    let steps = try Batch.decode(sent.requests[0].0.options["steps"])
    #expect(steps[0].args == ["e1", "pw-one"] && steps[0].options["secret"] == "")
    #expect(steps[1].args == ["e2", "pw-two"])
    let shown = rendered.stdout + rendered.stderr
    #expect(!shown.contains("pw-one") && !shown.contains("pw-two"))
}

@Test func batchRejectsAStepThatSavesItsAnswer() throws {
    let sent = Sent()
    let rendered = CLIRunner.run(try batch("batch"), defaultWorkspace: "default",
                                 host: host(sent) { _ in Response(ok: true, sections: []) },
                                 files: BatchFiles(#"[["markdown","-o","page.md"]]"#))
    #expect(rendered.stderr.contains("batch step 1: -o"))
    #expect(sent.requests.isEmpty)
}

@Test func remoteClientsCannotBatch() {
    let reply = RemoteBridge.execute(RemoteExecRequest(argv: ["batch"]), backend: { _, _ in Response(ok: true, sections: []) })
    #expect(reply.exitCode != 0)
    #expect(reply.stderr.contains("batch"))
}

@Test func batchIsInTheRegistry() throws {
    let invocation = try batch("batch", "steps.json")
    #expect(invocation.command == "batch" && invocation.args == ["steps.json"])
    #expect(batchError { try CLIParser.parse(["batch", "a", "b"]) }?.contains("usage: autoweb batch") == true)
}
