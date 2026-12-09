import Darwin
import Foundation

/// `autoweb install cli` and `autoweb install skill`: the CLI link on PATH and the agent skill files.
///
/// Only lstat and readlink look at what is already there, never a read through it: following a person's link into
/// ~/Downloads or ~/Documents would raise a macOS privacy prompt. Nothing that is not autoweb's own is replaced
/// without `force`, and a folder is never replaced, not even with `force`.
public enum LinkInstall {
    public enum Outcome: Equatable, Sendable {
        /// Nothing was there.
        case installed
        /// The same link or the same skill text was already there; nothing changed.
        case alreadyInstalled
        /// An older autoweb link or skill, or with `force` someone else's file, was replaced.
        case replaced
    }

    public enum State: Equatable, Sendable {
        case missing
        /// A symlink into some Autoweb.app, this copy or another.
        case ours(target: String)
        /// Anything else, described for an error: "a file", "a folder", "a link to ~/dev/autoweb/.build/autoweb".
        case foreign(String)
    }

    /// `/usr/local/bin` is on every default PATH, including the non-login shells agents run. `~/.local/bin` needs no
    /// administrator, but is on PATH only where the person put it.
    public static let systemCLIPath = "/usr/local/bin/autoweb"

    public static func userCLIPath(home: URL) -> String { home.appendingPathComponent(".local/bin/autoweb").path }

    /// Claude Code's, Codex's and Antigravity's personal skill files, relative to the home folder.
    public static let skillFiles: KeyValuePairs<String, String> = [
        "claude": ".claude/skills/autoweb/SKILL.md",
        "codex": ".codex/skills/autoweb/SKILL.md",
        "antigravity": ".gemini/config/skills/autoweb/SKILL.md",
    ]

    /// What `install skill` takes: one agent, or all of them.
    public static var agents: [String] { skillFiles.map(\.key) + ["all"] }

    public static func skillPaths(home: URL) -> [String] {
        skillFiles.map { home.appendingPathComponent($0.value).path }
    }

    public static func skillPaths(for agent: String, home: URL) -> [String] {
        guard let file = skillFiles.first(where: { $0.key == agent }) else { return skillPaths(home: home) }
        return [home.appendingPathComponent(file.value).path]
    }

    /// `install cli` and `install skill`. They need no app: they only link this CLI and write the skill files.
    public static func run(_ invocation: Invocation, helper: String?, cwd: URL) throws -> [Section] {
        let force = invocation.options["force"] != nil
        let dest = invocation.options["dest"].map { PrivateFile.resolve($0, relativeTo: cwd) }
        func describe(_ outcome: Outcome, _ path: String) -> String {
            switch outcome {
            case .installed: return "installed \(path)"
            case .alreadyInstalled: return "\(path) was already up to date"
            case .replaced: return "replaced \(path)"
            }
        }
        if invocation.command == "install cli" {
            guard let helper else { throw Failure("cannot find the autoweb CLI to link") }
            let path = dest ?? systemCLIPath
            let outcome = try installCLI(helper: helper, at: path, force: force)
            return [.result(describe(outcome, path)), Section("CLI", "- Target: \(helper)", format: .fields, context: true)]
        }
        let paths: [String]
        if let dest {
            guard invocation.args.first != "all" else {
                throw Failure("--dest names one file; name one agent: claude, codex or antigravity")
            }
            paths = [dest]
        } else {
            paths = skillPaths(for: invocation.args.first ?? "all", home: FileManager.default.homeDirectoryForCurrentUser)
        }
        let lines = try paths.map { "- " + describe(try installSkill(at: $0, force: force), $0) }
        return [Section("Skill", lines.joined(separator: "\n"), format: .lines)]
    }

    /// The CLI inside a bundle, where scripts/build.sh puts it.
    public static func helper(inBundle bundle: String) -> String {
        (bundle as NSString).appendingPathComponent("Contents/Helpers/autoweb")
    }

    public static func state(at path: String) -> State {
        var st = stat()
        guard lstat(path, &st) == 0 else { return .missing }
        switch st.st_mode & S_IFMT {
        case S_IFLNK:
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else { return .foreign("an unreadable link") }
            return isInBundle(target) ? .ours(target: target) : .foreign("a link to \(abbreviated(target))")
        case S_IFDIR: return .foreign("a folder")
        case S_IFREG: return .foreign("a file")
        default: return .foreign("a special file")
        }
    }

    public static func isInBundle(_ path: String) -> Bool { path.contains("/Autoweb.app/Contents/") }

    /// A copy macOS runs from a randomized read-only mount (an app opened where it was downloaded) or a disk image:
    /// a link to it breaks once the app quits or the image is ejected.
    public static func isTransient(_ path: String) -> Bool {
        path.contains("/AppTranslocation/") || path.hasPrefix("/Volumes/")
    }

    /// Points `linkPath` at `helper`. A new link goes in with one rename, so the path never names nothing or a
    /// half-made link. Replaces an older autoweb link; anything else only with `force`.
    @discardableResult
    public static func installCLI(helper: String, at linkPath: String, force: Bool = false) throws -> Outcome {
        guard helper.hasPrefix("/") else { throw Failure("the CLI path must be absolute: \(helper)") }
        if isTransient(helper) {
            throw Failure("Autoweb is running from a temporary copy (\(abbreviated(helper))); move Autoweb.app to /Applications, open it from there and install again")
        }
        let outcome: Outcome
        switch state(at: linkPath) {
        case .missing: outcome = .installed
        case .ours(let target) where target == helper: return .alreadyInstalled
        case .ours: outcome = .replaced
        case .foreign("a folder"): throw Failure("\(linkPath) is a folder; not replaced")
        case .foreign(let what):
            guard force else { throw Failure("\(linkPath) is \(what), not autoweb's; left alone (--force replaces it)") }
            outcome = .replaced
        }
        try makeParent(of: linkPath)
        let parent = (linkPath as NSString).deletingLastPathComponent
        let temporary = (parent as NSString).appendingPathComponent(".autoweb-link-\(UUID().uuidString)")
        guard symlink(helper, temporary) == 0 else { throw Failure("could not link \(linkPath): \(errorText())") }
        guard rename(temporary, linkPath) == 0 else {
            let message = errorText()
            unlink(temporary)
            throw Failure("could not link \(linkPath): \(message)")
        }
        return outcome
    }

    /// Writes `SkillContent.markdown` to `path` atomically (writing a sibling 0600 temp file and renaming it directly
    /// over `path`, never unlinking first or writing through a symlink). Replaces an older autoweb skill or a link into
    /// an Autoweb.app; anything else only with `force`.
    @discardableResult
    public static func installSkill(at path: String, content: String = SkillContent.markdown, force: Bool = false) throws -> Outcome {
        let data = Data(content.utf8)
        let outcome: Outcome
        switch state(at: path) {
        case .missing: outcome = .installed
        case .ours: outcome = .replaced
        case .foreign("a folder"): throw Failure("\(path) is a folder; not replaced")
        case .foreign("a file"):
            // A regular file is read, never a link: the read cannot leave the skill folder.
            let existing = FileManager.default.contents(atPath: path)
            if existing == data { return .alreadyInstalled }
            guard force || existing.map(SkillContent.isAutowebSkill) == true else {
                throw Failure("\(path) is a file autoweb did not write; left alone (--force replaces it)")
            }
            outcome = .replaced
        case .foreign(let what):
            guard force else { throw Failure("\(path) is \(what), not autoweb's; left alone (--force replaces it)") }
            outcome = .replaced
        }
        try writeAtomicallyReplacingEntry(data, at: path)
        return outcome
    }

    public static func abbreviated(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }

    /// Writes `data` to a new 0600 sibling temp file and renames it atomically over `path`. Refuses directories;
    /// replaces an existing regular file or symlink entry itself without ever writing through a symlink target.
    private static func writeAtomicallyReplacingEntry(_ data: Data, at path: String) throws {
        guard !path.isEmpty else { throw Failure("missing file path") }
        try makeParent(of: path)
        let parent = (path as NSString).deletingLastPathComponent
        let temporary = (parent as NSString).appendingPathComponent(".autoweb-skill-\(UUID().uuidString)")
        let fd = open(temporary, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY, 0o600)
        guard fd >= 0 else {
            throw Failure("could not create a temporary file in \(parent): \(errorText())")
        }
        var moved = false
        defer { if !moved { unlink(temporary) } }
        let failed = fchmod(fd, 0o600) != 0 ? errno : POSIXIO.writeAllReturningErrno(fd: fd, data: data)
        let closed = close(fd) == 0
        if let failed { throw Failure("could not write \(path): \(String(cString: strerror(failed)))") }
        guard closed else { throw Failure("could not write \(path): \(errorText())") }
        var st = stat()
        if lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR {
            throw Failure("\(path) is a folder; not replaced")
        }
        guard rename(temporary, path) == 0 else {
            throw Failure("could not save \(path): \(errorText())")
        }
        moved = true
    }

    private static func makeParent(of path: String) throws {
        let parent = (path as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        } catch {
            throw Failure("could not create \(parent): \(error.localizedDescription)")
        }
    }

    private static func errorText() -> String { String(cString: strerror(errno)) }
}

/// The agent skill that `autoweb install skill` writes for Claude Code, Codex and Antigravity.
public enum SkillContent {
    /// The frontmatter line that marks a SKILL.md as autoweb's, so a later install may replace it.
    static let marker = "name: autoweb"

    static func isAutowebSkill(_ data: Data) -> Bool {
        guard let text = String(data: data, encoding: .utf8), text.hasPrefix("---\n") else { return false }
        return text.split(separator: "\n", maxSplits: 3).dropFirst().prefix(2).contains { $0 == marker }
    }
}
