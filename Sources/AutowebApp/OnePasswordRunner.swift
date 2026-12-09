import AppKit
import AutowebCore
import Foundation

/// Why the 1Password CLI cannot answer, in words the picker shows as a setup hint.
enum OnePasswordProblem: Error, Equatable, CustomStringConvertible {
    /// No `op` binary in Homebrew's folders or on PATH.
    case notInstalled
    /// `op` runs but has no account it can use: the 1Password app's CLI integration is off, or the app is locked
    /// and the person dismissed the Touch ID prompt.
    case notSignedIn(String)
    /// Anything else `op` said, or a timeout.
    case failed(String)

    var description: String {
        switch self {
        case .notInstalled: return "the 1Password CLI (op) is not installed"
        case .notSignedIn(let detail): return detail
        case .failed(let detail): return detail
        }
    }
}

/// Runs the 1Password CLI for the person's own picks. Only the item list (titles, usernames, vaults, URLs) stays in
/// memory, for a short time. A password or one-time code is read from `op` only when the person picks an item, goes
/// straight to the page, and is never kept.
@MainActor
final class OnePasswordRunner {
    /// How long the item list stays fresh. Refresh reads it again at once.
    static let listLifetime: TimeInterval = 60
    /// `op` can wait on a Touch ID prompt, so the person gets time to answer it.
    static let commandTimeout: Duration = .seconds(90)
    /// The test build's stand-in for `op`, read only in a `.test` build.
    static let testBinaryVariable = "AUTOWEB_TEST_OP_BIN"

    private var cached: (items: [OnePasswordItem], at: Date)?
    /// The `op item list` run in flight and the callers waiting on it. It stops when the last of them is cancelled.
    private var loading: (id: Int, task: Task<[OnePasswordItem], Error>, waiters: Set<Int>)?
    private var nextID = 0

    init() {}

    // MARK: Locating op

    /// The `op` binary to run, or nil when there is none. A `.test` build takes `AUTOWEB_TEST_OP_BIN` first; no
    /// other build reads that variable.
    static func locate(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        let files = FileManager.default
        if Autoweb.isTestBuild(Autoweb.bundleIdentifier),
           let override = environment[testBinaryVariable], !override.isEmpty {
            return files.isExecutableFile(atPath: override) ? URL(fileURLWithPath: override) : nil
        }
        // An app started from the Dock gets a short PATH without Homebrew, so Homebrew's folders come first.
        var candidates = ["/opt/homebrew/bin/op", "/usr/local/bin/op"]
        for folder in (environment["PATH"] ?? "").split(separator: ":") where !folder.isEmpty {
            candidates.append(String(folder) + "/op")
        }
        return candidates.first { files.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    var isInstalled: Bool { Self.locate() != nil }

    // MARK: Items

    /// The Login items, from memory while they are fresh. Several callers at once share one `op` run. A cancelled
    /// caller (Esc in the picker) returns at once, and the run stops when no caller is left, so `op` and its Touch ID
    /// prompt go away with the picker.
    func items() async throws -> [OnePasswordItem] {
        if let cached, Date().timeIntervalSince(cached.at) < Self.listLifetime { return cached.items }
        let load = loading ?? startLoading()
        let waiter = nextID
        nextID += 1
        loading?.waiters.insert(waiter)
        defer { leave(load.id, waiter) }
        return try await withTaskCancellationHandler {
            let items = try await load.task.value
            try Task.checkCancellation()
            return items
        } onCancel: {
            Task { @MainActor [weak self] in self?.leave(load.id, waiter) }
        }
    }

    private func startLoading() -> (id: Int, task: Task<[OnePasswordItem], Error>, waiters: Set<Int>) {
        let id = nextID
        nextID += 1
        let task = Task { @MainActor [weak self] () throws -> [OnePasswordItem] in
            defer { if self?.loading?.id == id { self?.loading = nil } }
            let output = try await Self.run(["item", "list", "--categories", "Login", "--format", "json"])
            let items = try OnePasswordParser.parseItemList(output)
            self?.cached = (items, Date())
            return items
        }
        loading = (id, task, [])
        return (id, task, [])
    }

    /// A caller stopped waiting on load `id`; the last one to go stops `op`.
    private func leave(_ id: Int, _ waiter: Int) {
        guard let current = loading, current.id == id, current.waiters.contains(waiter) else { return }
        loading?.waiters.remove(waiter)
        if loading?.waiters.isEmpty == true {
            current.task.cancel()
            loading = nil
        }
    }

    /// Forgets the item list and reads it again.
    func refresh() async throws -> [OnePasswordItem] {
        cached = nil
        return try await items()
    }

    /// Forgets the item list without reading it again.
    func forget() {
        cached = nil
    }

    // MARK: Secrets

    /// The username, password and current one-time code of one item. Call it only for the item the person picked.
    /// The result is not kept anywhere: the caller fills the page with it and lets it go.
    func secret(for item: OnePasswordItem) async throws -> OnePasswordSecret {
        let id = try Self.checkedID(item.id)
        let output = try await Self.run(["item", "get", id, "--format", "json", "--reveal"])
        var secret = try OnePasswordParser.parseItemSecrets(output)
        // Without a `totp` value the parser gives the otpauth:// URI; `--otp` turns it into the current code.
        if let otp = secret.otp, otp.lowercased().hasPrefix("otpauth:") {
            let code = try? await Self.run(["item", "get", id, "--otp"])
            secret.otp = code.map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
                .flatMap { $0.isEmpty ? nil : $0 }
        }
        return secret
    }

    /// An item id is what `op` printed in the list: letters and digits. Anything else could read as an option.
    private static func checkedID(_ id: String) throws -> String {
        guard !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            throw OnePasswordProblem.failed("the 1Password item id \(id.debugDescription) is not valid")
        }
        return id
    }

    // MARK: Running op

    /// Runs `op` with `arguments` off the main thread and returns what it printed. A failure says why in the
    /// picker's terms; a cancelled caller stops `op` and gets `CancellationError`.
    private static func run(_ arguments: [String]) async throws -> Data {
        guard let binary = locate() else { throw OnePasswordProblem.notInstalled }
        let result: OnePasswordProcess.Result
        do {
            result = try await OnePasswordProcess.run(binary, arguments, timeout: commandTimeout)
        } catch OnePasswordProcessError.timedOut(let seconds) {
            throw OnePasswordProblem.failed("op did not answer within \(seconds) s")
        } catch OnePasswordProcessError.launchFailed(let detail) {
            throw OnePasswordProblem.failed("cannot run op: \(detail)")
        }
        guard result.status == 0 else {
            throw classify(String(decoding: result.stderr, as: UTF8.self), status: result.status)
        }
        return result.stdout
    }

    /// Reads `op`'s error text.
    static func classify(_ stderr: String, status: Int32) -> OnePasswordProblem {
        let text = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        let signInSigns = [
            "not currently signed in", "no accounts configured", "account is not signed in", "op signin",
            "authorization prompt dismissed", "connecting to desktop app", "desktop app integration", "is locked",
        ]
        if signInSigns.contains(where: lower.contains) {
            return .notSignedIn(text.isEmpty ? "1Password is not signed in" : Self.firstLine(text))
        }
        return .failed(text.isEmpty ? "op exited with status \(status)" : Self.firstLine(text))
    }

    /// `op` starts its errors with `[ERROR] 2024/01/01 12:00:00`; the words after it say what went wrong.
    private static func firstLine(_ text: String) -> String {
        var line = text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? text
        if line.hasPrefix("[ERROR]"),
           let range = line.range(of: #"^\[ERROR\]\s+\S+\s+\S+\s+"#, options: .regularExpression) {
            line.removeSubrange(range)
        }
        return line
    }
}
