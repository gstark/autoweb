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
    private var loading: Task<[OnePasswordItem], Error>?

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

    /// The Login items, from memory while they are fresh. Several callers at once share one `op` run.
    func items() async throws -> [OnePasswordItem] {
        if let cached, Date().timeIntervalSince(cached.at) < Self.listLifetime { return cached.items }
        if let loading { return try await loading.value }
        let task = Task { @MainActor () throws -> [OnePasswordItem] in
            let output = try await Self.run(["item", "list", "--categories", "Login", "--format", "json"])
            return try OnePasswordParser.parseItemList(output)
        }
        loading = task
        defer { loading = nil }
        let items = try await task.value
        cached = (items, Date())
        return items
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
    /// picker's terms.
    private static func run(_ arguments: [String]) async throws -> Data {
        guard let binary = locate() else { throw OnePasswordProblem.notInstalled }
        let result = try await ProcessRun.run(binary, arguments, timeout: commandTimeout)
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

/// One child process, its output read off the main thread so a full pipe never stalls it.
private enum ProcessRun {
    struct Result: Sendable {
        let status: Int32
        let stdout: Data
        let stderr: Data
    }

    static func run(_ binary: URL, _ arguments: [String], timeout: Duration) async throws -> Result {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                let out = Pipe(), err = Pipe()
                process.executableURL = binary
                process.arguments = arguments
                process.standardOutput = out
                process.standardError = err
                process.standardInput = FileHandle.nullDevice
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: OnePasswordProblem.failed("cannot run op: \(error.localizedDescription)"))
                    return
                }
                final class Box: @unchecked Sendable { var data = Data() }
                let stdout = Box(), stderr = Box()
                let group = DispatchGroup()
                for (pipe, box) in [(out, stdout), (err, stderr)] {
                    group.enter()
                    DispatchQueue.global().async {
                        box.data = pipe.fileHandleForReading.readDataToEndOfFile()
                        group.leave()
                    }
                }
                let seconds = Double(timeout.components.seconds)
                if group.wait(timeout: .now() + seconds) == .timedOut {
                    process.terminate()
                    group.wait()
                    process.waitUntilExit()
                    continuation.resume(throwing: OnePasswordProblem.failed("op did not answer within \(Int(seconds)) s"))
                    return
                }
                process.waitUntilExit()
                continuation.resume(returning: Result(status: process.terminationStatus, stdout: stdout.data, stderr: stderr.data))
            }
        }
    }
}

// MARK: - Autofill

/// Puts a picked 1Password login into the page with trusted input: each field is focused, its text selected, and the
/// value inserted through `Input.insertText`, so React, Vue and other controlled inputs see real `beforeinput` and
/// `input` events. Fields inside open shadow roots and inside login iframes are found too. A page that asks for the
/// username first gets it and Return, then the password when its field appears. A one-time code goes into a code
/// field, or one digit per box when the code is split across boxes. Nothing is submitted after the last field.
@MainActor
enum OnePasswordAutofill {
    struct Fields: OptionSet {
        let rawValue: Int
        static let username = Fields(rawValue: 1)
        static let password = Fields(rawValue: 2)
        static let oneTimeCode = Fields(rawValue: 4)
        static let all: Fields = [.username, .password, .oneTimeCode]
    }

    /// What went into the page, for the person's status line. It never holds a value.
    struct Outcome: Equatable {
        var username = false
        var password = false
        var oneTimeCode = false

        var filledAnything: Bool { username || password || oneTimeCode }

        var summary: String {
            let parts = [username ? "username" : nil, password ? "password" : nil, oneTimeCode ? "one-time code" : nil]
                .compactMap { $0 }
            return parts.isEmpty ? "no login fields found" : "filled " + parts.joined(separator: ", ")
        }
    }

    /// How long a two-step page gets to show its password field after the username goes in.
    static let secondStepWait: Duration = .seconds(8)

    /// Fills `secret` into the tab's login form. `item`, when given, lets a login iframe from one of the item's
    /// sites take the login even when it is on another site than the page; otherwise a frame must be on the page's
    /// own site or an equivalent one.
    static func fill(secret: OnePasswordSecret, into fields: Fields = .all, tab: Tab, cdp: CDP,
                     item: OnePasswordItem? = nil) async throws -> Outcome {
        try await cdp.start()
        if !cdp.inputReady {
            // The page acts focused while the window is not key, so the inserted text reaches the focused field.
            _ = try? await cdp.send("Emulation.setFocusEmulationEnabled", ["enabled": true])
            cdp.inputReady = true
        }
        var outcome = Outcome()
        let code = secret.otp.flatMap(Self.oneTimeCode)
        guard var form = try await findForm(tab: tab, cdp: cdp, item: item) else { return outcome }

        if fields.contains(.username), form.fields.username, !secret.username.isEmpty {
            outcome.username = try await put(secret.username, field: "username", in: form.frame, cdp: cdp)
        }
        if fields.contains(.password), !form.fields.password, form.fields.username, outcome.username {
            // The username step of a two-step page: go on to the password step.
            try await pressReturn(cdp: cdp)
            if let next = try await waitForPassword(tab: tab, cdp: cdp, item: item) { form = next }
        }
        if fields.contains(.password), form.fields.password {
            outcome.password = try await put(secret.password, field: "password", in: form.frame, cdp: cdp)
        }
        if fields.contains(.oneTimeCode), let code, form.fields.otp > 0 {
            outcome.oneTimeCode = try await putCode(code, boxes: form.fields.otp, in: form.frame, cdp: cdp)
        }
        return outcome
    }

    /// The current code, or nil for an otpauth:// URI that `op --otp` could not turn into one.
    private static func oneTimeCode(_ otp: String) -> String? {
        let code = otp.filter { !$0.isWhitespace }
        guard !code.isEmpty, code.count <= 10, code.allSatisfy({ $0.isASCII && ($0.isNumber || $0.isLetter) }) else { return nil }
        return code
    }

    // MARK: Finding the form

    fileprivate struct Found: Decodable {
        let username: Bool
        let password: Bool
        /// The boxes for the code: 1 for a single field, more when each takes one character.
        let otp: Int
        let url: String
        let score: Int
    }

    private struct Form {
        let frame: FrameHandle?
        let fields: Found
    }

    /// The frame with the best login form: a password field wins over a username alone, which wins over a code field.
    private static func findForm(tab: Tab, cdp: CDP, item: OnePasswordItem?) async throws -> Form? {
        let pageURL = tab.url
        var best: Form?
        let frames: [FrameHandle?] = [nil] + ((try? await cdp.frames()) ?? []).map { Optional($0) }
        for frame in frames {
            guard let json = try? await cdp.evaluate(Scripts.scan, in: frame, timeout: .seconds(3)),
                  let found = try? JSONDecoder().decode(Found.self, from: Data(json.utf8)),
                  found.score > 0 else { continue }
            if frame != nil, !mayFill(frameURL: found.url, pageURL: pageURL, item: item) { continue }
            if best.map({ found.score > $0.fields.score }) ?? true { best = Form(frame: frame, fields: found) }
        }
        return best
    }

    /// A login iframe may take the login only on the page's own site, an equivalent one, or a site of the item.
    private static func mayFill(frameURL: String, pageURL: String, item: OnePasswordItem?) -> Bool {
        let probe = OnePasswordItem(id: "", title: "", vault: "", username: "", urls: [pageURL] + (item?.urls ?? []))
        return OnePasswordMatcher.rank(item: probe, forPageURL: frameURL) != .none
    }

    private static func waitForPassword(tab: Tab, cdp: CDP, item: OnePasswordItem?) async throws -> Form? {
        let deadline = ContinuousClock.now + secondStepWait
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(250))
            if let form = try await findForm(tab: tab, cdp: cdp, item: item), form.fields.password { return form }
        }
        return nil
    }

    // MARK: Typing

    /// Focuses the marked field, selects its text, and inserts `value` over it. Returns whether the field holds it.
    private static func put(_ value: String, field: String, in frame: FrameHandle?, cdp: CDP) async throws -> Bool {
        guard try await cdp.evaluate(Scripts.focus(field, index: 0), in: frame, timeout: .seconds(3)) == "true" else { return false }
        _ = try await cdp.send("Input.insertText", ["text": value])
        return try await settle(value, field: field, index: 0, in: frame, cdp: cdp)
    }

    /// A code field takes the whole code; split boxes take one character each, in order.
    private static func putCode(_ code: String, boxes: Int, in frame: FrameHandle?, cdp: CDP) async throws -> Bool {
        if boxes <= 1 { return try await put(code, field: "otp", in: frame, cdp: cdp) }
        let chars = Array(code)
        guard chars.count <= boxes else { return false }
        for (index, char) in chars.enumerated() {
            guard try await cdp.evaluate(Scripts.focus("otp", index: index), in: frame, timeout: .seconds(3)) == "true" else { return false }
            _ = try await cdp.send("Input.insertText", ["text": String(char)])
            guard try await settle(String(char), field: "otp", index: index, in: frame, cdp: cdp) else { return false }
        }
        return true
    }

    /// Fires `change`, and when a framework threw the inserted text away, sets the value through the native setter
    /// and fires `input` so its state follows.
    private static func settle(_ value: String, field: String, index: Int, in frame: FrameHandle?, cdp: CDP) async throws -> Bool {
        try await cdp.evaluate(Scripts.settle(field, index: index, value: value), in: frame, timeout: .seconds(3)) == "true"
    }

    /// Return in the focused field, as a key the person pressed. CEFBridge drops the key if the page leaves it alone,
    /// so it never reaches the window or the menu bar.
    private static func pressReturn(cdp: CDP) async throws {
        let base: JSONObject = ["key": "Enter", "code": "Enter", "windowsVirtualKeyCode": 13, "nativeVirtualKeyCode": 13]
        _ = try await cdp.send("Input.dispatchKeyEvent", base.merging(["type": "keyDown", "text": "\r", "unmodifiedText": "\r"]) { $1 })
        _ = try await cdp.send("Input.dispatchKeyEvent", base.merging(["type": "keyUp"]) { $1 })
    }

    // MARK: Page scripts

    private enum Scripts {
        /// The fields the scan found, kept on the window under a registry symbol so later calls reach them without
        /// marking the page's DOM.
        static let store = "globalThis[Symbol.for('autoweb.onepassword')]"

        /// Finds visible username, password and code fields in the document and its open shadow roots.
        static let scan = """
            (() => {
              const inputs = [];
              const walk = (root) => {
                for (const el of root.querySelectorAll('*')) {
                  if (el instanceof HTMLInputElement) inputs.push(el);
                  if (el.shadowRoot) walk(el.shadowRoot);
                }
              };
              walk(document);
              const visible = (el) => {
                if (el.disabled || el.readOnly) return false;
                const r = el.getBoundingClientRect();
                if (r.width < 2 || r.height < 2) return false;
                const s = getComputedStyle(el);
                return s.visibility !== 'hidden' && s.display !== 'none' && Number(s.opacity) > 0.05;
              };
              const text = (el) => [el.name, el.id, el.getAttribute('autocomplete'), el.placeholder,
                el.getAttribute('aria-label'), el.className].filter(Boolean).join(' ').toLowerCase();
              const shown = inputs.filter(visible);
              const passwords = shown.filter((el) => el.type === 'password');
              const password = passwords.find((el) => !/new-password/.test(el.autocomplete)) || passwords[0];
              const textual = shown.filter((el) => ['text', 'email', 'tel', ''].includes(el.type) || el.type === 'search' && /user|email|login/.test(text(el)));
              const isCode = (el) => el.autocomplete === 'one-time-code'
                || /\\b(otp|totp|2fa|mfa|one[-_ ]?time|verification|security[-_ ]?code|auth(entication)?[-_ ]?code|passcode|token)\\b/.test(text(el))
                || (/code/.test(text(el)) && (el.inputMode === 'numeric' || el.maxLength > 0 && el.maxLength <= 8));
              const boxes = shown.filter((el) => el.maxLength === 1 && ['text', 'tel', 'number', ''].includes(el.type));
              let otp = [];
              if (boxes.length >= 4 && boxes.length <= 8) otp = boxes;
              else { const one = textual.find(isCode) || shown.find((el) => el.type === 'number' && isCode(el)); if (one) otp = [one]; }
              const looksLikeUser = (el) => /username|email/.test(el.autocomplete)
                || el.type === 'email' || /user|login|email|account|identifier|e-mail|signin/.test(text(el));
              const before = (el) => !password || (el.compareDocumentPosition(password) & Node.DOCUMENT_POSITION_FOLLOWING);
              const candidates = textual.filter((el) => !otp.includes(el) && !isCode(el));
              const username = candidates.find((el) => looksLikeUser(el) && before(el))
                || (password ? candidates.filter(before).pop() : undefined);
              \(store) = { username, password, otp };
              const score = (password ? 4 : 0) + (username ? 2 : 0) + (otp.length ? 1 : 0);
              return JSON.stringify({ username: !!username, password: !!password, otp: otp.length, url: location.href, score });
            })()
            """

        static func focus(_ field: String, index: Int) -> String {
            """
            (() => {
              const found = \(store) || {};
              const el = \(field.debugDescription) === 'otp' ? (found.otp || [])[\(index)] : found[\(field.debugDescription)];
              if (!el || !el.isConnected) return 'false';
              el.scrollIntoView({ block: 'center', inline: 'nearest' });
              el.focus();
              try { el.select(); } catch {}
              let active = document.activeElement;
              while (active && active.shadowRoot && active.shadowRoot.activeElement) active = active.shadowRoot.activeElement;
              return String(active === el);
            })()
            """
        }

        static func settle(_ field: String, index: Int, value: String) -> String {
            let json = (try? JSONSerialization.data(withJSONObject: [value], options: []))
                .map { String(decoding: $0, as: UTF8.self) } ?? "[\"\"]"
            return """
                (() => {
                  const found = \(store) || {};
                  const el = \(field.debugDescription) === 'otp' ? (found.otp || [])[\(index)] : found[\(field.debugDescription)];
                  if (!el || !el.isConnected) return 'false';
                  const want = \(json)[0];
                  if (el.value !== want) {
                    const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set;
                    setter.call(el, want);
                    el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, inputType: 'insertText', data: want }));
                  }
                  el.dispatchEvent(new Event('change', { bubbles: true, composed: true }));
                  return String(el.value === want);
                })()
                """
        }
    }
}
