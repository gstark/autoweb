import CoreGraphics
import Foundation

struct SuiteArgs {
    let appPath: String
    let appID: String
    let testPagePath: String
    let extensionPath: String
}

struct Suite {
    let name: String
    /// scripts/selftest.sh installs Playwright and sets AUTOWEB_SELFTEST_NODE and AUTOWEB_SELFTEST_PW_SCRIPT for these.
    let needsPlaywright: Bool
    let run: (SuiteArgs) -> Void
}

// The suites run one after another in this order: each launches its own app instance with its own AUTOWEB_ROOT.
let suites: [Suite] = [
    Suite(name: "focus", needsPlaywright: false, run: runFocusSuite),
    Suite(name: "profiles", needsPlaywright: false, run: runProfileSuite),
    Suite(name: "extensions", needsPlaywright: false, run: runExtensionSuite),
    Suite(name: "playwright", needsPlaywright: true, run: runPlaywrightSuite),
    Suite(name: "runtime", needsPlaywright: false, run: runRuntimeSuite),
    Suite(name: "ui", needsPlaywright: false, run: runUISuite),
    Suite(name: "phase2-ui", needsPlaywright: false, run: runPhase2UISuite),
    Suite(name: "phase2-runtime", needsPlaywright: false, run: runPhase2RuntimeSuite),
    Suite(name: "reading", needsPlaywright: false, run: runReadingSuite),
    Suite(name: "input", needsPlaywright: false, run: runInputSuite),
    Suite(name: "cdp", needsPlaywright: false, run: runCDPSuite),
    Suite(name: "cdp-proxy", needsPlaywright: true, run: runCDPProxySuite),
    Suite(name: "phase3", needsPlaywright: false, run: runPhase3Suite),
    Suite(name: "login-1p", needsPlaywright: false, run: runLogin1PasswordSuite),
]

let arguments = Array(CommandLine.arguments.dropFirst())
let usage = "usage: selftest <app path> <test page path> <extension dir>  (SUITE=<name> runs one suite)\n"
    + "       selftest --list\n"
    + "       selftest --needs-playwright [suite]\n"

// --list prints the suite names. --needs-playwright tells scripts/selftest.sh whether to set Playwright up: exit 0 for
// yes (every suite, or one that needs it), 1 for no, 2 for a name that is no suite.
switch arguments.first {
case "--list":
    print(suites.map(\.name).joined(separator: "\n"))
    exit(0)
case "--needs-playwright":
    let name = arguments.dropFirst().first ?? ""
    if name.isEmpty { exit(0) }
    guard let suite = suites.first(where: { $0.name == name }) else {
        fputs("selftest: no suite named '\(name)'; selftest --list names them\n", stderr)
        exit(2)
    }
    exit(suite.needsPlaywright ? 0 : 1)
default:
    break
}

guard arguments.count == 3 else {
    fputs(usage, stderr)
    exit(2)
}

let suiteArgs: SuiteArgs = {
    let appPath = URL(fileURLWithPath: arguments[0]).standardizedFileURL.path
    return SuiteArgs(
        appPath: appPath,
        appID: appBundleID(appPath: appPath),
        testPagePath: URL(fileURLWithPath: arguments[1]).standardizedFileURL.path,
        extensionPath: URL(fileURLWithPath: arguments[2]).standardizedFileURL.path)
}()
let only = ProcessInfo.processInfo.environment["SUITE"] ?? ""
guard only.isEmpty || suites.contains(where: { $0.name == only }) else {
    fputs("selftest: SUITE must be one of \(suites.map(\.name).joined(separator: ", ")), not '\(only)'\n", stderr)
    exit(2)
}

// With the screen locked, loginwindow stays frontmost and holds Secure Event Input, so the focus, window-order and
// secure-input checks would pass whatever the app does. The other checks still run and report.
let session = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
if (session["CGSSessionScreenIsLocked"] as? Bool) == true {
    fail("screen-unlocked", "the screen is locked; focus, window and secure-input results are not valid")
} else {
    pass("screen-unlocked")
}

for suite in suites where only.isEmpty || suite.name == only {
    print("== \(suite.name)")
    suite.run(suiteArgs)
}

print("SUMMARY: \(passedCount) passed, \(failedCount) failed")
exit(failedCount == 0 ? 0 : 1)
