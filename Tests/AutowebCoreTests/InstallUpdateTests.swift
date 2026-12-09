import Darwin
import Foundation
import Testing
@testable import AutowebCore

// MARK: CLI link

private let newHelper = "/Applications/Autoweb.app/Contents/Helpers/autoweb"
private let oldHelper = "/Users/x/Old/Autoweb.app/Contents/Helpers/autoweb"

private func linkTarget(_ path: String) -> String? { try? FileManager.default.destinationOfSymbolicLink(atPath: path) }

@Test func linkStateTellsOursFromTheirs() throws {
    let dir = TempDir("li-state")
    defer { dir.cleanup() }
    let fm = FileManager.default
    #expect(LinkInstall.state(at: dir.file("none").path) == .missing)
    try fm.createSymbolicLink(atPath: dir.file("ours").path, withDestinationPath: newHelper)
    #expect(LinkInstall.state(at: dir.file("ours").path) == .ours(target: newHelper))
    try fm.createSymbolicLink(atPath: dir.file("dev").path, withDestinationPath: "/tmp/checkout/.build/autoweb")
    #expect(LinkInstall.state(at: dir.file("dev").path) == .foreign("a link to /tmp/checkout/.build/autoweb"))
    try Data().write(to: dir.file("file"))
    #expect(LinkInstall.state(at: dir.file("file").path) == .foreign("a file"))
    try fm.createDirectory(at: dir.file("folder"), withIntermediateDirectories: false)
    #expect(LinkInstall.state(at: dir.file("folder").path) == .foreign("a folder"))
    // A dangling link of ours is still ours: lstat, never a read through it.
    try fm.createSymbolicLink(atPath: dir.file("gone").path, withDestinationPath: "/nowhere/Autoweb.app/Contents/Helpers/autoweb")
    #expect(LinkInstall.state(at: dir.file("gone").path) == .ours(target: "/nowhere/Autoweb.app/Contents/Helpers/autoweb"))
}

@Test func defaultPathsPointAtTheBundleAndAgentFolders() {
    let home = URL(fileURLWithPath: "/Users/someone")
    #expect(LinkInstall.systemCLIPath == "/usr/local/bin/autoweb")
    #expect(LinkInstall.userCLIPath(home: home) == "/Users/someone/.local/bin/autoweb")
    #expect(LinkInstall.helper(inBundle: "/Applications/Autoweb.app") == newHelper)
    #expect(LinkInstall.skillPaths(home: home) == [
        "/Users/someone/.claude/skills/autoweb/SKILL.md",
        "/Users/someone/.codex/skills/autoweb/SKILL.md",
        "/Users/someone/.gemini/config/skills/autoweb/SKILL.md",
    ])
    #expect(LinkInstall.skillPaths(for: "claude", home: home) == ["/Users/someone/.claude/skills/autoweb/SKILL.md"])
    #expect(LinkInstall.skillPaths(for: "codex", home: home) == ["/Users/someone/.codex/skills/autoweb/SKILL.md"])
    #expect(LinkInstall.skillPaths(for: "antigravity", home: home) == ["/Users/someone/.gemini/config/skills/autoweb/SKILL.md"])
    #expect(LinkInstall.skillPaths(for: "all", home: home) == LinkInstall.skillPaths(home: home))
}

@Test func cliInstallCreatesTheFolderAndLinks() throws {
    let dir = TempDir("li-new")
    defer { dir.cleanup() }
    let link = dir.file("home/.local/bin/autoweb").path
    #expect(try LinkInstall.installCLI(helper: newHelper, at: link) == .installed)
    #expect(linkTarget(link) == newHelper)
    #expect(try LinkInstall.installCLI(helper: newHelper, at: link) == .alreadyInstalled)
    // No temporary link is left next to it.
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.file("home/.local/bin").path) == ["autoweb"])
}

@Test func cliInstallReplacesAnOlderBundleLink() throws {
    let dir = TempDir("li-old")
    defer { dir.cleanup() }
    let link = dir.file("autoweb").path
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: oldHelper)
    #expect(try LinkInstall.installCLI(helper: newHelper, at: link) == .replaced)
    #expect(linkTarget(link) == newHelper)
}

@Test func cliInstallRefusesForeignFilesUnlessForced() throws {
    let dir = TempDir("li-foreign")
    defer { dir.cleanup() }
    let file = dir.file("autoweb").path
    try Data("#!/bin/sh\n".utf8).write(to: URL(fileURLWithPath: file))
    #expect(throws: Failure("\(file) is a file, not autoweb's; left alone (--force replaces it)")) {
        try LinkInstall.installCLI(helper: newHelper, at: file)
    }
    #expect(try String(contentsOfFile: file, encoding: .utf8) == "#!/bin/sh\n")
    #expect(try LinkInstall.installCLI(helper: newHelper, at: file, force: true) == .replaced)
    #expect(linkTarget(file) == newHelper)

    let devLink = dir.file("dev").path
    try FileManager.default.createSymbolicLink(atPath: devLink, withDestinationPath: "/tmp/checkout/.build/autoweb")
    #expect(throws: Failure.self) { try LinkInstall.installCLI(helper: newHelper, at: devLink) }
    #expect(linkTarget(devLink) == "/tmp/checkout/.build/autoweb")
    #expect(try LinkInstall.installCLI(helper: newHelper, at: devLink, force: true) == .replaced)
    #expect(linkTarget(devLink) == newHelper)
}

@Test func cliInstallNeverReplacesAFolder() throws {
    let dir = TempDir("li-folder")
    defer { dir.cleanup() }
    let folder = dir.file("autoweb")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    try Data("keep".utf8).write(to: folder.appendingPathComponent("inside"))
    #expect(throws: Failure("\(folder.path) is a folder; not replaced")) {
        try LinkInstall.installCLI(helper: newHelper, at: folder.path, force: true)
    }
    #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("inside").path))
}

@Test func cliInstallRefusesTransientAndRelativeHelpers() throws {
    let dir = TempDir("li-transient")
    defer { dir.cleanup() }
    let link = dir.file("autoweb").path
    #expect(LinkInstall.isTransient("/private/var/folders/x/T/AppTranslocation/ABC/d/Autoweb.app/Contents/Helpers/autoweb"))
    #expect(LinkInstall.isTransient("/Volumes/Autoweb/Autoweb.app/Contents/Helpers/autoweb"))
    #expect(!LinkInstall.isTransient(newHelper))
    #expect(throws: Failure.self) { try LinkInstall.installCLI(helper: "/Volumes/Autoweb/Autoweb.app/Contents/Helpers/autoweb", at: link) }
    #expect(throws: Failure.self) { try LinkInstall.installCLI(helper: "Autoweb.app/Contents/Helpers/autoweb", at: link) }
    #expect(LinkInstall.state(at: link) == .missing)
}

@Test func cliInstallReportsAReadOnlyFolder() throws {
    let dir = TempDir("li-readonly")
    defer {
        chmod(dir.file("bin").path, 0o755)
        dir.cleanup()
    }
    try FileManager.default.createDirectory(at: dir.file("bin"), withIntermediateDirectories: false)
    chmod(dir.file("bin").path, 0o555)
    let link = dir.file("bin/autoweb").path
    #expect(throws: Failure("could not link \(link): Permission denied")) { try LinkInstall.installCLI(helper: newHelper, at: link) }
    #expect(LinkInstall.state(at: link) == .missing)
}

// MARK: Skill

@Test func skillInstallWritesTheSkillOnce() throws {
    let dir = TempDir("li-skill")
    defer { dir.cleanup() }
    let home = dir.url
    for path in LinkInstall.skillPaths(home: home) {
        #expect(try LinkInstall.installSkill(at: path) == .installed)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == SkillContent.markdown)
        #expect(try LinkInstall.installSkill(at: path) == .alreadyInstalled)
    }
}

@Test func skillInstallReplacesAnOlderAutowebSkill() throws {
    let dir = TempDir("li-skill-old")
    defer { dir.cleanup() }
    let path = dir.file("SKILL.md").path
    try Data("---\nname: autoweb\ndescription: old\n---\n\nold text\n".utf8).write(to: URL(fileURLWithPath: path))
    #expect(try LinkInstall.installSkill(at: path) == .replaced)
    #expect(try String(contentsOfFile: path, encoding: .utf8) == SkillContent.markdown)

    // A link into an Autoweb.app is ours too, and is replaced by a file without following it.
    try FileManager.default.removeItem(atPath: path)
    try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: "/nowhere/Autoweb.app/Contents/Resources/SKILL.md")
    #expect(try LinkInstall.installSkill(at: path) == .replaced)
    #expect(LinkInstall.state(at: path) == .foreign("a file"))
}

@Test func skillInstallRefusesSomeoneElsesSkillUnlessForced() throws {
    let dir = TempDir("li-skill-foreign")
    defer { dir.cleanup() }
    let path = dir.file("SKILL.md").path
    let theirs = "---\nname: my-browser\ndescription: mine\n---\n\nname: autoweb\n"
    try Data(theirs.utf8).write(to: URL(fileURLWithPath: path))
    #expect(throws: Failure("\(path) is a file autoweb did not write; left alone (--force replaces it)")) {
        try LinkInstall.installSkill(at: path)
    }
    #expect(try String(contentsOfFile: path, encoding: .utf8) == theirs)
    #expect(try LinkInstall.installSkill(at: path, force: true) == .replaced)
    #expect(try String(contentsOfFile: path, encoding: .utf8) == SkillContent.markdown)

    // A link elsewhere is never written through.
    let real = dir.file("real.md").path
    try Data("real".utf8).write(to: URL(fileURLWithPath: real))
    let linked = dir.file("linked.md").path
    try FileManager.default.createSymbolicLink(atPath: linked, withDestinationPath: real)
    #expect(throws: Failure.self) { try LinkInstall.installSkill(at: linked) }
    #expect(try LinkInstall.installSkill(at: linked, force: true) == .replaced)
    #expect(try String(contentsOfFile: real, encoding: .utf8) == "real")
    #expect(LinkInstall.state(at: linked) == .foreign("a file"))
}

@Test func skillInstallReplacesAtomicallyWithoutUnlinkingOnFailure() throws {
    let dir = TempDir("li-skill-atomic")
    defer {
        chmod(dir.file("ro").path, 0o755)
        dir.cleanup()
    }
    let ro = dir.file("ro")
    try FileManager.default.createDirectory(at: ro, withIntermediateDirectories: false)
    let link = ro.appendingPathComponent("SKILL.md").path
    let oldTarget = "/Applications/Old/Autoweb.app/Contents/Resources/SKILL.md"
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: oldTarget)
    chmod(ro.path, 0o555)
    // Because installSkill writes a sibling temp file and renames atomically (never unlinking first), a failure
    // leaves the existing link intact.
    #expect(throws: Failure.self) { try LinkInstall.installSkill(at: link) }
    #expect(LinkInstall.state(at: link) == .ours(target: oldTarget))
}

@Test func skillContentNamesTheCoreCommands() throws {
    let text = SkillContent.markdown
    #expect(text.hasPrefix("---\nname: autoweb\ndescription: "))
    for needle in ["snapshot", "click", "fill", "-p <name>", "never activate the window", "cdp url", "connectOverCDP", "ext load", "--secret-cmd", "1Password", "- Login: required", "clipboard get"] {
        #expect(text.contains(needle), "skill text lacks \(needle)")
    }
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let repoSkill = repoRoot.appendingPathComponent("skill/SKILL.md")
    try #require(FileManager.default.fileExists(atPath: repoSkill.path), "skill/SKILL.md must exist")
    let onDisk = try String(contentsOf: repoSkill, encoding: .utf8)
    #expect(onDisk == text, "skill/SKILL.md must stay in sync with SkillContent.markdown")

    let repoRemoteCLI = repoRoot.appendingPathComponent("scripts/autoweb-remote.py")
    try #require(FileManager.default.fileExists(atPath: repoRemoteCLI.path), "scripts/autoweb-remote.py must exist")
    let onDiskRemoteCLI = try String(contentsOf: repoRemoteCLI, encoding: .utf8)
    #expect(onDiskRemoteCLI == RemoteCLI.script, "scripts/autoweb-remote.py must stay in sync with RemoteCLI.script")
}

// MARK: SemVer

@Test func semverParses() {
    #expect(SemVer("1.2.3")?.description == "1.2.3")
    #expect(SemVer("v1.2.3")?.description == "1.2.3")
    #expect(SemVer("1.2.3-beta.2+build.7")?.description == "1.2.3-beta.2")
    #expect(SemVer("1.2.3-rc.1")?.isPrerelease == true)
    #expect(SemVer("1.2.3")?.isPrerelease == false)
    for bad in ["", "1.2", "1.2.3.4", "1.x.3", "v", "1.2.3-", "1.2.3-a..b", "-1.2.3", "1.2.3-a$b", "１.2.3"] {
        #expect(SemVer(bad) == nil, "\(bad) parsed")
    }
}

@Test func semverOrdersBySpec() {
    // The order given in the SemVer 2.0 specification, section 11.
    let ordered = ["1.0.0-alpha", "1.0.0-alpha.1", "1.0.0-alpha.beta", "1.0.0-beta", "1.0.0-beta.2", "1.0.0-beta.11",
                   "1.0.0-rc.1", "1.0.0", "1.0.1", "1.1.0", "1.10.0", "2.0.0"].map { SemVer($0)! }
    for (a, b) in zip(ordered, ordered.dropFirst()) {
        #expect(a < b, "\(a) < \(b)")
        #expect(!(b < a), "\(b) !< \(a)")
    }
    #expect(SemVer("v1.0.0+a") == SemVer("1.0.0+b"))
}

@Test func isNewerComparesVersions() {
    #expect(UpdatePolicy.isNewer("v0.2.0", than: "0.1.0"))
    #expect(UpdatePolicy.isNewer("0.1.10", than: "0.1.9"))
    #expect(UpdatePolicy.isNewer("1.0.0", than: "1.0.0-rc.1"))
    #expect(!UpdatePolicy.isNewer("1.0.0-rc.1", than: "1.0.0"))
    #expect(!UpdatePolicy.isNewer("0.1.0", than: "v0.1.0"))
    #expect(!UpdatePolicy.isNewer("0.0.9", than: "0.1.0"))
    #expect(!UpdatePolicy.isNewer("nightly", than: "0.1.0"))
    #expect(!UpdatePolicy.isNewer("0.2.0", than: "garbage"))
}

// MARK: Release JSON

private let sha = String(repeating: "ab", count: 32)
private let download = "https://github.com/gstark/autoweb/releases/download/v0.2.0"

private func releaseJSON(tag: String = "v0.2.0", draft: Bool = false, assets: [[String: String]]) -> Data {
    try! JSONSerialization.data(withJSONObject: ["tag_name": tag, "draft": draft, "prerelease": false, "assets": assets])
}

@Test func releaseParsesTheDiskImageAndChecksums() throws {
    let json = releaseJSON(assets: [
        ["name": "Autoweb.dmg", "browser_download_url": "\(download)/Autoweb.dmg", "digest": "sha256:\(sha.uppercased())"],
        ["name": "Autoweb.dmg.sha256", "browser_download_url": "\(download)/Autoweb.dmg.sha256"],
        ["name": "notes.txt", "browser_download_url": "\(download)/notes.txt"],
    ])
    let release = try UpdatePolicy.parseRelease(json)
    #expect(release.tag == "v0.2.0")
    #expect(release.version == SemVer("0.2.0"))
    #expect(release.dmgURL.absoluteString == "\(download)/Autoweb.dmg")
    #expect(release.sha256URL?.absoluteString == "\(download)/Autoweb.dmg.sha256")
    #expect(release.checksum == sha)
}

@Test func releaseNeedsOneChecksumSource() throws {
    let sidecarOnly = try UpdatePolicy.parseRelease(releaseJSON(assets: [
        ["name": "Autoweb.dmg", "browser_download_url": "\(download)/Autoweb.dmg"],
        ["name": "Autoweb.dmg.sha256", "browser_download_url": "\(download)/Autoweb.dmg.sha256"],
    ]))
    #expect(sidecarOnly.checksum == nil && sidecarOnly.sha256URL != nil)

    let digestOnly = try UpdatePolicy.parseRelease(releaseJSON(assets: [
        ["name": "Autoweb.dmg", "browser_download_url": "\(download)/Autoweb.dmg", "digest": "sha256:\(sha)"],
    ]))
    #expect(digestOnly.checksum == sha && digestOnly.sha256URL == nil)

    #expect(throws: Failure("release v0.2.0 has no SHA-256 checksum for Autoweb.dmg; not installed")) {
        try UpdatePolicy.parseRelease(releaseJSON(assets: [["name": "Autoweb.dmg", "browser_download_url": "\(download)/Autoweb.dmg"]]))
    }
    #expect(throws: Failure.self) {
        try UpdatePolicy.parseRelease(releaseJSON(assets: [
            ["name": "Autoweb.dmg", "browser_download_url": "\(download)/Autoweb.dmg", "digest": "md5:abc"],
        ]))
    }
}

@Test func releaseRefusesBadShapes() {
    let dmg = ["name": "Autoweb.dmg", "browser_download_url": "\(download)/Autoweb.dmg", "digest": "sha256:\(sha)"]
    #expect(throws: Failure("release v0.2.0 is a draft")) { try UpdatePolicy.parseRelease(releaseJSON(draft: true, assets: [dmg])) }
    #expect(throws: Failure("release tag nightly is not a version")) { try UpdatePolicy.parseRelease(releaseJSON(tag: "nightly", assets: [dmg])) }
    #expect(throws: Failure("release v0.2.0 has 0 disk images; expected one")) { try UpdatePolicy.parseRelease(releaseJSON(assets: [])) }
    var second = dmg
    second["name"] = "Autoweb-arm64.dmg"
    #expect(throws: Failure("release v0.2.0 has 2 disk images; expected one")) { try UpdatePolicy.parseRelease(releaseJSON(assets: [dmg, second])) }
    #expect(throws: Failure.self) { try UpdatePolicy.parseRelease(Data("not json".utf8)) }
    #expect(throws: Failure.self) { try UpdatePolicy.parseRelease(Data("{\"tag_name\": \"v1.0.0\"}".utf8)) }
}

@Test func releaseRefusesForeignAssetURLs() {
    for bad in ["http://github.com/gstark/autoweb/releases/download/v0.2.0/Autoweb.dmg",
                "https://evil.example/gstark/autoweb/releases/download/v0.2.0/Autoweb.dmg",
                "https://github.com/someone/autoweb/releases/download/v0.2.0/Autoweb.dmg"] {
        let json = releaseJSON(assets: [["name": "Autoweb.dmg", "browser_download_url": bad, "digest": "sha256:\(sha)"]])
        #expect(throws: Failure.self, "\(bad) accepted") { try UpdatePolicy.parseRelease(json) }
    }
    let badSidecar = releaseJSON(assets: [
        ["name": "Autoweb.dmg", "browser_download_url": "\(download)/Autoweb.dmg", "digest": "sha256:\(sha)"],
        ["name": "Autoweb.dmg.sha256", "browser_download_url": "https://evil.example/x.sha256"],
    ])
    #expect(throws: Failure.self) { try UpdatePolicy.parseRelease(badSidecar) }
}

@Test func assetURLValidationAllowsOnlyGitHubHTTPS() throws {
    #expect(UpdatePolicy.repository == "gstark/autoweb")
    #expect(UpdatePolicy.latestReleaseURL.absoluteString == "https://api.github.com/repos/gstark/autoweb/releases/latest")
    for good in ["\(download)/Autoweb.dmg",
                 "https://GitHub.com/gstark/autoweb/releases/download/v0.2.0/Autoweb.dmg",
                 "https://objects.githubusercontent.com/github-production-release-asset/1/2?X-Amz-Signature=x",
                 "https://release-assets.githubusercontent.com/github-production-release-asset/1/2?sp=r"] {
        #expect(throws: Never.self) { try UpdatePolicy.validateAssetURL(URL(string: good)!) }
    }
    for bad in ["http://objects.githubusercontent.com/x",
                "ftp://github.com/gstark/autoweb/releases/download/v1/a.dmg",
                "https://github.com.evil.example/gstark/autoweb/releases/download/v1/a.dmg",
                "https://evilgithub.com/gstark/autoweb/releases/download/v1/a.dmg",
                "https://api.github.com/gstark/autoweb/releases/download/v1/a.dmg",
                "https://user:pw@github.com/gstark/autoweb/releases/download/v1/a.dmg",
                "https://github.com:8443/gstark/autoweb/releases/download/v1/a.dmg",
                "https://github.com/gstark/autoweb/archive/main.zip",
                "file:///tmp/Autoweb.dmg"] {
        #expect(throws: Failure.self, "\(bad) accepted") { try UpdatePolicy.validateAssetURL(URL(string: bad)!) }
    }
}

// MARK: Checksums

@Test func checksumFilesParse() {
    #expect(UpdatePolicy.parseChecksumFile("\(sha)\n") == sha)
    #expect(UpdatePolicy.parseChecksumFile("\(sha.uppercased())  Autoweb.dmg\n") == sha)
    #expect(UpdatePolicy.parseChecksumFile("") == nil)
    #expect(UpdatePolicy.parseChecksumFile("abc  Autoweb.dmg") == nil)
    // Fullwidth Unicode hex digits (U+FF10, U+FF41) are rejected.
    let fullwidthHex = "０" + String(sha.dropFirst())
    #expect(UpdatePolicy.parseChecksumFile(fullwidthHex) == nil)
    #expect(throws: Failure("the expected checksum is not a SHA-256 hex digest")) {
        try UpdatePolicy.verifyChecksum(expectedHex: fullwidthHex, actualHex: sha)
    }
}

@Test func checksumVerification() throws {
    let data = Data("hello".utf8)
    let digest = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
    let dir = TempDir("li-sha")
    defer { dir.cleanup() }
    try data.write(to: dir.file("a.dmg"))
    #expect(try UpdatePolicy.sha256Hex(ofFileAt: dir.file("a.dmg").path) == digest)
    #expect(throws: Failure.self) { try UpdatePolicy.sha256Hex(ofFileAt: dir.file("missing").path) }

    #expect(throws: Never.self) { try UpdatePolicy.verifyChecksum(expectedHex: " \(digest.uppercased())\n", actualHex: digest) }
    #expect(throws: Failure("checksum mismatch: expected \(sha), got \(digest); the download was not installed")) {
        try UpdatePolicy.verifyChecksum(expectedHex: sha, actualHex: digest)
    }
    #expect(throws: Failure("the expected checksum is not a SHA-256 hex digest")) {
        try UpdatePolicy.verifyChecksum(expectedHex: "", actualHex: digest)
    }
    #expect(throws: Failure("the computed checksum is not a SHA-256 hex digest")) {
        try UpdatePolicy.verifyChecksum(expectedHex: digest, actualHex: String(digest.dropLast()) + "g")
    }
}

// MARK: Updater, serve and child processes

@Test func updaterRefusesARedirectBeforeFollowingIt() throws {
    #expect(Updater.RedirectGuard.allows(URL(string: "https://release-assets.githubusercontent.com/x/a.dmg")))
    #expect(!Updater.RedirectGuard.allows(URL(string: "https://evil.example/a.dmg")))
    #expect(!Updater.RedirectGuard.allows(URL(string: "http://github.com/gstark/autoweb/releases/download/v1/a.dmg")))
    #expect(!Updater.RedirectGuard.allows(nil))

    let guardian = Updater.RedirectGuard()
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let task = session.dataTask(with: URL(string: "https://github.com/gstark/autoweb/releases/download/v1/a.dmg")!)
    let response = HTTPURLResponse(url: task.originalRequest!.url!, statusCode: 302, httpVersion: nil, headerFields: nil)!
    nonisolated(unsafe) var followed: URLRequest?? = .none
    guardian.urlSession(session, task: task, willPerformHTTPRedirection: response,
                        newRequest: URLRequest(url: URL(string: "https://evil.example/a.dmg")!)) { followed = .some($0) }
    #expect(followed == .some(nil))
    #expect(guardian.refused?.host == "evil.example")

    let allowed = URLRequest(url: URL(string: "https://objects.githubusercontent.com/a.dmg")!)
    guardian.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: allowed) { followed = .some($0) }
    #expect(followed == .some(allowed))
}

@Test func serveOptionsReadTheEnvironmentForInstallToo() throws {
    guard case .run(let install) = try CLIParser.parse(["serve", "install", "--port", "20000", "--service", "browser"]) else {
        Issue.record("serve install must parse")
        return
    }
    let options = try ServeManager.Options(install, environment: ["AUTOWEB_ALLOW_USER": "A@x.com, b@y.com", "AUTOWEB_BRIDGE_TOKEN": "tok"])
    #expect(options.port == 20000)
    #expect(options.service == "svc:browser")
    #expect(options.allowedUsers == ["a@x.com", "b@y.com"])
    #expect(options.token == "tok")

    let paths = Autoweb.Paths(root: URL(fileURLWithPath: "/tmp/aw-root"))
    let plist = ServeManager.launchAgent(options, helper: "/Applications/Autoweb.app/Contents/Helpers/autoweb", paths: paths, isDefaultRoot: false)
    let arguments = plist["ProgramArguments"] as? [String]
    #expect(arguments?.suffix(2) == ["--allow-user", "a@x.com,b@y.com"])
    #expect(arguments?.contains("tok") == false)
    let environment = plist["EnvironmentVariables"] as? [String: String]
    #expect(environment?["AUTOWEB_BRIDGE_TOKEN"] == "tok")
    #expect(environment?["AUTOWEB_ROOT"] == "/tmp/aw-root")

    guard case .run(let badPort) = try CLIParser.parse(["serve", "status", "--port", "0"]) else { return }
    #expect(throws: Failure("invalid --port '0'; expected 1..65535")) { try ServeManager.Options(badPort, environment: [:]) }
}

@Test func processRunnerDrainsOutputLargerThanAPipe() {
    // 300 KB on stdout and stderr: a runner that waits for exit before reading would deadlock here.
    let result = ProcessRunner.run("/bin/sh", ["-c", "head -c 300000 /dev/zero | tr '\\0' a; head -c 300000 /dev/zero | tr '\\0' b >&2"], timeout: 20)
    #expect(result.status == 0)
    #expect(result.out.utf8.count == 300_000)
    #expect(result.err.utf8.count == 300_000)

    let slow = ProcessRunner.run("/bin/sleep", ["30"], timeout: 0.3)
    #expect(slow.status != 0)
}

@Test func appLaunchLockSerializesLaunchers() throws {
    let dir = TempDir("launch-lock")
    defer { dir.cleanup() }
    let url = dir.file("autoweb.sock.launch")
    let first = try AppLauncher.lock(url, seconds: 1)
    #expect(throws: Failure.self) { _ = try AppLauncher.lock(url, seconds: 0.2) }
    flock(first, LOCK_UN)
    close(first)
    let second = try AppLauncher.lock(url, seconds: 1)
    close(second)
    #expect(mode(url.path) == 0o600)
}
