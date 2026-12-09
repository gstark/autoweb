import CoreGraphics
import Foundation

guard CommandLine.arguments.count == 3 else {
    fputs("usage: selftest <app path> <test page path>  (SUITE=focus|profiles runs one suite)\n", stderr)
    exit(2)
}

let appPath = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL.path
let testPagePath = URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL.path
let appID = appBundleID(appPath: appPath)
let suite = ProcessInfo.processInfo.environment["SUITE"] ?? ""
guard ["", "focus", "profiles"].contains(suite) else {
    fputs("selftest: SUITE must be focus or profiles, not '\(suite)'\n", stderr)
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

// The suites run one after another: each launches its own app instance with its own AUTOWEB_ROOT.
if suite != "profiles" {
    runFocusSuite(appPath: appPath, appID: appID, testPagePath: testPagePath)
}
if suite != "focus" {
    runProfileSuite(appPath: appPath, appID: appID)
}

print("SUMMARY: \(passedCount) passed, \(failedCount) failed")
exit(failedCount == 0 ? 0 : 1)
