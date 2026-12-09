import CoreGraphics
import Foundation

guard CommandLine.arguments.count == 4 else {
    fputs("usage: selftest <app path> <test page path> <extension dir>  (SUITE=focus|profiles|extensions|playwright|runtime|ui|phase2-ui|phase2-runtime|reading|input|cdp|cdp-proxy|phase3|login-1p runs one suite)\n", stderr)
    exit(2)
}

let appPath = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL.path
let testPagePath = URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL.path
let extensionPath = URL(fileURLWithPath: CommandLine.arguments[3]).standardizedFileURL.path
let appID = appBundleID(appPath: appPath)
let suite = ProcessInfo.processInfo.environment["SUITE"] ?? ""
guard ["", "focus", "profiles", "extensions", "playwright", "runtime", "ui", "phase2-ui", "phase2-runtime", "reading", "input", "cdp", "cdp-proxy", "phase3", "login-1p"].contains(suite) else {
    fputs("selftest: SUITE must be focus, profiles, extensions, playwright, runtime, ui, phase2-ui, phase2-runtime, reading, input, cdp, cdp-proxy, phase3 or login-1p, not '\(suite)'\n", stderr)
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
if suite == "" || suite == "focus" {
    runFocusSuite(appPath: appPath, appID: appID, testPagePath: testPagePath)
}
if suite == "" || suite == "profiles" {
    runProfileSuite(appPath: appPath, appID: appID)
}
if suite == "" || suite == "extensions" {
    runExtensionSuite(appPath: appPath, appID: appID, extensionPath: extensionPath)
}
if suite == "" || suite == "playwright" {
    runPlaywrightSuite(appPath: appPath, appID: appID, testPagePath: testPagePath)
}
if suite == "" || suite == "runtime" {
    runRuntimeSuite(appPath: appPath, appID: appID)
}
if suite == "" || suite == "ui" {
    runUISuite(appPath: appPath, appID: appID)
}
if suite == "" || suite == "phase2-ui" {
    runPhase2UISuite(appPath: appPath, appID: appID)
}
if suite == "" || suite == "phase2-runtime" {
    runPhase2RuntimeSuite(appPath: appPath, appID: appID)
}
if suite == "" || suite == "reading" {
    runReadingSuite(appPath: appPath, appID: appID)
}
if suite == "" || suite == "input" {
    runInputSuite(appPath: appPath, appID: appID)
}
if suite == "" || suite == "cdp" {
    runCDPSuite(appPath: appPath, appID: appID)
}
if suite == "" || suite == "cdp-proxy" {
    runCDPProxySuite(appPath: appPath, appID: appID, testPagePath: testPagePath, extensionPath: extensionPath)
}

if suite == "" || suite == "phase3" {
    runPhase3Suite(appPath: appPath, appID: appID)
}
if suite == "" || suite == "login-1p" {
    runLogin1PasswordSuite(appPath: appPath, appID: appID)
}

print("SUMMARY: \(passedCount) passed, \(failedCount) failed")
exit(failedCount == 0 ? 0 : 1)
