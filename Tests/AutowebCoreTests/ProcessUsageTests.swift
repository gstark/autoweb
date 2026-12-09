import Foundation
import Testing
import AutowebCore

private func makeProcArgs2(argc: Int32, execPath: String, paddingNulls: Int = 4, args: [String], env: [String] = []) -> Data {
    var data = Data()
    var le = argc.littleEndian
    withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    data.append(contentsOf: execPath.utf8)
    data.append(contentsOf: [UInt8](repeating: 0, count: max(1, paddingNulls)))
    for arg in args {
        data.append(contentsOf: arg.utf8)
        data.append(0)
    }
    for entry in env {
        data.append(contentsOf: entry.utf8)
        data.append(0)
    }
    return data
}

@Test func classifyCEFHelperProcessesInsideFrameworks() {
    let fw = "/Applications/Autoweb.app/Contents/Frameworks"

    #expect(UsageProcessGroup.allCases == [.app, .renderer, .gpu, .network, .other])
    #expect(UsageProcessGroup.allCases.map(\.rawValue) == ["App", "Renderer", "GPU", "Network", "Other"])

    #expect(ProcessUsageClassifier.classify(
        executablePath: "\(fw)/Autoweb Helper (Renderer).app/Contents/MacOS/Autoweb Helper (Renderer)",
        appFrameworksPath: fw
    ) == .renderer)

    #expect(ProcessUsageClassifier.classify(
        executablePath: "\(fw)/Autoweb Helper (GPU).app/Contents/MacOS/Autoweb Helper (GPU)",
        appFrameworksPath: fw
    ) == .gpu)

    #expect(ProcessUsageClassifier.classify(
        executablePath: "\(fw)/Autoweb Helper (Plugin).app/Contents/MacOS/Autoweb Helper (Plugin)",
        appFrameworksPath: fw
    ) == .other)

    let helper = "\(fw)/Autoweb Helper.app/Contents/MacOS/Autoweb Helper"
    #expect(ProcessUsageClassifier.classify(
        executablePath: helper,
        arguments: [helper, "--type=utility", "--utility-sub-type=network.mojom.NetworkService"],
        appFrameworksPath: fw
    ) == .network)

    #expect(ProcessUsageClassifier.classify(
        executablePath: helper,
        arguments: [helper, "--type=utility", "--utility-sub-type=network"],
        appFrameworksPath: fw
    ) == .network)

    #expect(ProcessUsageClassifier.classify(
        executablePath: helper,
        arguments: [helper, "--type=utility", "--utility-sub-type=audio.mojom.AudioService"],
        appFrameworksPath: fw
    ) == .other)

    #expect(ProcessUsageClassifier.classify(
        executablePath: helper,
        arguments: [helper, "--type=utility", "--utility-sub-type=storage.mojom.StorageService"],
        appFrameworksPath: fw
    ) == .other)

    #expect(ProcessUsageClassifier.classify(
        executablePath: helper,
        arguments: [],
        appFrameworksPath: fw
    ) == .other)

    #expect(ProcessUsageClassifier.classify(
        executablePath: "\(fw)/Chromium Embedded Framework.framework/Helpers/chrome_crashpad_handler",
        appFrameworksPath: fw
    ) == .other)
}

@Test func classifyExcludesNonAppChildren() {
    let fw = "/Applications/Autoweb.app/Contents/Frameworks"

    #expect(ProcessUsageClassifier.classify(executablePath: "/opt/homebrew/bin/op", appFrameworksPath: fw) == nil)
    #expect(ProcessUsageClassifier.classify(executablePath: "/usr/bin/open", appFrameworksPath: fw) == nil)
    #expect(ProcessUsageClassifier.classify(executablePath: "/bin/zsh", appFrameworksPath: fw) == nil)
    // Sibling path sharing a string prefix must not match once normalized with trailing "/".
    #expect(ProcessUsageClassifier.classify(
        executablePath: "/Applications/Autoweb.app/Contents/FrameworksOther/Autoweb Helper (Renderer)",
        appFrameworksPath: fw
    ) == nil)
    // Trailing slash in appFrameworksPath works identically.
    #expect(ProcessUsageClassifier.classify(
        executablePath: "\(fw)/Autoweb Helper (GPU)",
        appFrameworksPath: fw + "/"
    ) == .gpu)
}

@Test func classifyWithoutFrameworksPathFallback() {
    #expect(ProcessUsageClassifier.classify(
        executablePath: "/tmp/build/Autoweb Helper (Renderer)",
        appFrameworksPath: nil
    ) == .renderer)
    #expect(ProcessUsageClassifier.classify(
        executablePath: "/tmp/build/Autoweb Helper",
        arguments: ["Autoweb Helper", "--utility-sub-type=network.mojom.NetworkService"],
        appFrameworksPath: nil
    ) == .network)
    #expect(ProcessUsageClassifier.classify(
        executablePath: "/tmp/build/chrome_crashpad_handler",
        appFrameworksPath: nil
    ) == .other)
    #expect(ProcessUsageClassifier.classify(
        executablePath: "/opt/homebrew/bin/op",
        appFrameworksPath: nil
    ) == nil)
    #expect(ProcessUsageClassifier.classify(
        executablePath: "/usr/bin/open",
        appFrameworksPath: nil
    ) == nil)
}

@Test func parseProcArgsParsesValidKernProcArgs2() {
    let helper = "/Applications/Autoweb.app/Contents/Frameworks/Autoweb Helper.app/Contents/MacOS/Autoweb Helper"
    let expected = [helper, "--type=utility", "", "--utility-sub-type=network.mojom.NetworkService"]
    let raw = makeProcArgs2(
        argc: Int32(expected.count),
        execPath: helper,
        paddingNulls: 7,
        args: expected,
        env: ["HOME=/Users/test", "PATH=/usr/bin"]
    )
    #expect(ProcessUsageClassifier.parseProcArgs(raw) == expected)
}

@Test func parseProcArgsHandlesMalformedAndTruncatedBuffers() {
    // Empty and short buffers.
    #expect(ProcessUsageClassifier.parseProcArgs(Data()) == [])
    #expect(ProcessUsageClassifier.parseProcArgs(Data([1, 2, 3])) == [])

    // Zero and negative argc.
    #expect(ProcessUsageClassifier.parseProcArgs(makeProcArgs2(argc: 0, execPath: "/bin/ls", args: ["ls"])) == [])
    #expect(ProcessUsageClassifier.parseProcArgs(makeProcArgs2(argc: -5, execPath: "/bin/ls", args: ["ls"])) == [])

    // Huge argc on small buffer does not OOM or trap.
    #expect(ProcessUsageClassifier.parseProcArgs(makeProcArgs2(argc: Int32.max, execPath: "/bin/ls", args: ["ls", "-la"])) == ["ls", "-la"])

    // Unterminated exec_path (no NUL at all).
    var unterminatedExec = Data()
    var one = Int32(1).littleEndian
    withUnsafeBytes(of: &one) { unterminatedExec.append(contentsOf: $0) }
    unterminatedExec.append(contentsOf: "/bin/ls".utf8)
    #expect(ProcessUsageClassifier.parseProcArgs(unterminatedExec) == [])

    // Truncated right after exec_path NULs (no argv bytes left).
    var noArgv = unterminatedExec
    noArgv.append(contentsOf: [0, 0, 0])
    #expect(ProcessUsageClassifier.parseProcArgs(noArgv) == [])

    // Unterminated final argument.
    var unterminatedArg = noArgv
    unterminatedArg.append(contentsOf: "arg0".utf8)
    #expect(ProcessUsageClassifier.parseProcArgs(unterminatedArg) == ["arg0"])

    // Non-zero startIndex Data slice (tests unaligned / sliced buffer handling).
    var prefixed = Data([0xAA])
    prefixed.append(makeProcArgs2(argc: 2, execPath: "/app", paddingNulls: 3, args: ["/app", "--flag"]))
    let slice = prefixed.dropFirst(1)
    #expect(ProcessUsageClassifier.parseProcArgs(slice) == ["/app", "--flag"])
}
