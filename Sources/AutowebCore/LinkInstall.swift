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

    /// Claude Code's and Codex's personal skill folders.
    public static func skillPaths(home: URL) -> [String] {
        [".claude/skills/autoweb/SKILL.md", ".codex/skills/autoweb/SKILL.md"].map { home.appendingPathComponent($0).path }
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

    /// Writes `SkillContent.markdown` to `path`. Replaces an older autoweb skill, or a link into an Autoweb.app;
    /// anything else only with `force`.
    @discardableResult
    public static func installSkill(at path: String, content: String = SkillContent.markdown, force: Bool = false) throws -> Outcome {
        let data = Data(content.utf8)
        let outcome: Outcome
        switch state(at: path) {
        case .missing: outcome = .installed
        case .ours:
            try remove(path)
            outcome = .replaced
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
            try remove(path)
            outcome = .replaced
        }
        try PrivateFile.write(data, toPath: path)
        return outcome
    }

    public static func abbreviated(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }

    private static func makeParent(of path: String) throws {
        let parent = (path as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        } catch {
            throw Failure("could not create \(parent): \(error.localizedDescription)")
        }
    }

    private static func remove(_ path: String) throws {
        guard unlink(path) == 0 else { throw Failure("could not remove \(path): \(errorText())") }
    }

    private static func errorText() -> String { String(cString: strerror(errno)) }
}

/// The agent skill that `autoweb install skill` writes for Claude Code and Codex.
public enum SkillContent {
    /// The frontmatter line that marks a SKILL.md as autoweb's, so a later install may replace it.
    static let marker = "name: autoweb"

    static func isAutowebSkill(_ data: Data) -> Bool {
        guard let text = String(data: data, encoding: .utf8), text.hasPrefix("---\n") else { return false }
        return text.split(separator: "\n", maxSplits: 3).dropFirst().prefix(2).contains { $0 == marker }
    }

    public static let markdown = """
    ---
    name: autoweb
    description: Drive a real Chromium browser on macOS from the shell with the autoweb CLI. The window never takes focus, and each agent works in its own workspace. Use for any browser task: opening sites, logging in with a saved profile, clicking, filling forms, reading page text, screenshots, PDFs, network and console logs, cookies, Playwright over CDP, and Chrome extensions.
    ---

    # autoweb

    autoweb drives Autoweb.app, a Chromium browser for agents. Every command prints a short reply. Run `autoweb help` for the full list and `autoweb help <command>` for one command's options.

    ## Focus safety

    Autoweb never takes keyboard focus or raises a window over the person's work. Do not use `open -a`, AppleScript or other tools to bring it forward. `autoweb show` shows the workspace's window without taking focus. Actions run at human speed by default; `--instant` acts at once.

    ## Workspaces and profiles

    - A workspace is one agent's set of tabs. Pick one with `-w <name>` or `AUTOWEB_WORKSPACE`. Use your own name so parallel agents do not share tabs.
    - A profile holds logins and storage. Without `-p`, a workspace gets a fresh profile that keeps nothing. With `-p <name>`, logins persist across runs.
    - `autoweb ws list`, `autoweb ws close <name>`, `autoweb profile list`, `autoweb profile delete <name>`.
    - `autoweb profile proxy set <name> socks5://host:port` routes a profile through a proxy.
    - `autoweb close` closes your workspace when you finish.

    ## Core loop

    ```sh
    autoweb -w me open https://example.com
    autoweb -w me snapshot            # page tree with [ref=eN] handles
    autoweb -w me click e12
    autoweb -w me fill e7 "hello" --submit
    autoweb -w me wait --text "Saved"
    autoweb -w me markdown            # readable page text
    ```

    Targets are a snapshot ref (`e12`), `role=button[name="Save"]`, `text=Save`, or a CSS selector. Take a new snapshot after the page changes; `snapshot --diff` shows only what changed.

    Other verbs: `goto`, `back`, `forward`, `reload`, `find <text>`, `eval <script>`, `hover`, `check`, `uncheck`, `select`, `drag`, `type`, `press <key>`, `scroll`, `upload`, `download`, `screenshot`, `pdf`, `ask <question>`, and the `tab`, `mouse`, `key`, `dialog`, `viewport`, `net`, `console`, `cookie` and `state` groups.

    ## Secrets

    Never put a password on the command line. Use `fill <target> --secret-cmd "pass show site"` or `--secret-file <path>`; autoweb keeps the value out of its replies and logs.

    ## Output

    - `-o <path>` writes the answer (a screenshot, a PDF, a download) to a file.
    - `--raw` prints only the answer. `--json` prints one JSON object.

    ## Chrome DevTools Protocol (CDP)

    - `autoweb -w me cdp url` prints the endpoint for Playwright's `chromium.connectOverCDP(url)`.
    - `autoweb -w me cdp targets` lists the workspace's DevTools targets.

    ## Chrome extensions

    - `autoweb -p <profile> ext load <path>` loads an unpacked extension into the profile.
    - `autoweb -p <profile> ext list` and `ext remove <id>` manage them.

    """
}
