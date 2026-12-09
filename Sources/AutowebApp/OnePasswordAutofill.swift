import AutowebCore
import Foundation

/// Puts a picked 1Password login into the page with trusted input: each field is focused, its text selected, and the
/// value inserted through `Input.insertText`, so React, Vue and other controlled inputs see real `beforeinput` and
/// `input` events. Fields inside open shadow roots and inside login iframes are found too. A page that asks for the
/// username first gets it and Return, then the password when its field appears. A one-time code goes into a code
/// field, or one digit per box when the code is split across boxes. Nothing is submitted after the last field.
///
/// The page must still be where the person opened the picker (`OnePasswordAutofillPolicy`): `op` can wait on Touch ID
/// long enough for the tab to move to another site.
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
    static let movedAway = "the page moved to another site before 1Password could fill it"

    /// Fills `secret` into the tab's login form. `expectedURL` is the page the person saw when they opened the picker.
    /// `item` lets a login iframe or a second step on one of the item's sites take the login. The caller has made the
    /// tab's input ready (`Browser.prepareInput`).
    static func fill(secret: OnePasswordSecret, into fields: Fields = .all, tab: Tab, cdp: CDP, item: OnePasswordItem?,
                     expectedURL: String) async throws -> Outcome {
        let fill = Run(tab: tab, cdp: cdp, item: item, expectedURL: expectedURL)
        do {
            let outcome = try await fill.run(secret: secret, fields: fields)
            await fill.cleanup()
            return outcome
        } catch {
            await fill.cleanup()
            throw error
        }
    }

    /// The current code, or nil for an otpauth:// URI that `op --otp` could not turn into one.
    private static func oneTimeCode(_ otp: String) -> String? {
        let code = otp.filter { !$0.isWhitespace }
        guard !code.isEmpty, code.count <= 10, code.allSatisfy({ $0.isASCII && ($0.isNumber || $0.isLetter) }) else { return nil }
        return code
    }

    private typealias Scripts = OnePasswordAutofillScripts

    private struct Found: Decodable {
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

    /// One fill. It remembers every frame it scanned, so the scan's references to the page's fields are dropped from
    /// each of them at the end, whatever happened.
    @MainActor
    private final class Run {
        let tab: Tab
        let cdp: CDP
        let item: OnePasswordItem?
        let expectedURL: String
        private var scanned: [FrameHandle?] = []

        init(tab: Tab, cdp: CDP, item: OnePasswordItem?, expectedURL: String) {
            (self.tab, self.cdp, self.item, self.expectedURL) = (tab, cdp, item, expectedURL)
        }

        func run(secret: OnePasswordSecret, fields: Fields) async throws -> Outcome {
            var outcome = Outcome()
            let code = secret.otp.flatMap(OnePasswordAutofill.oneTimeCode)
            guard var form = try await findForm(secondStep: false) else { return outcome }

            if fields.contains(.username), form.fields.username, !secret.username.isEmpty {
                outcome.username = try await put(secret.username, field: "username", isSecret: false, in: form.frame)
            }
            if fields.contains(.password), !form.fields.password, form.fields.username, outcome.username {
                // The username step of a two-step page: go on to the password step.
                try await pressReturn()
                if let next = try await waitForPassword() { form = next }
            }
            if fields.contains(.password), form.fields.password {
                outcome.password = try await put(secret.password, field: "password", isSecret: true, in: form.frame)
            }
            if fields.contains(.oneTimeCode), let code, form.fields.otp > 0 {
                outcome.oneTimeCode = try await putCode(code, boxes: form.fields.otp, in: form.frame)
            }
            return outcome
        }

        /// Runs in a task of its own: a cancelled fill (Esc in the picker) must still clear what it left in the page.
        func cleanup() async {
            let frames = scanned
            scanned = []
            let cdp = cdp
            await Task { @MainActor in
                for frame in frames {
                    _ = try? await cdp.evaluate(Scripts.cleanup, in: frame, timeout: .seconds(2))
                }
            }.value
        }

        // MARK: Finding the form

        /// The main frame must keep the expected origin; after the username step it may also move to another host
        /// of the same site or of the item.
        private func mainFrameAllowed(_ url: String, secondStep: Bool) -> Bool {
            secondStep
                ? OnePasswordAutofillPolicy.mayContinue(currentURL: url, expectedURL: expectedURL, item: item)
                : OnePasswordAutofillPolicy.sameOrigin(url, expectedURL)
        }

        /// The frame with the best login form: a password field wins over a username alone, which wins over a code
        /// field. Throws when the page left the expected site.
        private func findForm(secondStep: Bool) async throws -> Form? {
            guard !tab.isClosed else { throw Failure("the tab closed") }
            guard mainFrameAllowed(tab.url, secondStep: secondStep) else { throw Failure(OnePasswordAutofill.movedAway) }
            var best: Form?
            let frames: [FrameHandle?] = [nil] + ((try? await cdp.frames()) ?? []).map { Optional($0) }
            for frame in frames {
                if !scanned.contains(frame) { scanned.append(frame) }
                guard let json = try? await cdp.evaluate(Scripts.scan, in: frame, timeout: .seconds(3)),
                      let found = try? JSONDecoder().decode(Found.self, from: Data(json.utf8)) else { continue }
                if frame == nil {
                    guard mainFrameAllowed(found.url, secondStep: secondStep), mainFrameAllowed(tab.url, secondStep: secondStep)
                    else { throw Failure(OnePasswordAutofill.movedAway) }
                } else if !OnePasswordAutofillPolicy.mayFill(frameURL: found.url, pageURL: expectedURL, item: item) {
                    continue
                }
                guard found.score > 0 else { continue }
                if best.map({ found.score > $0.fields.score }) ?? true { best = Form(frame: frame, fields: found) }
            }
            return best
        }

        private func waitForPassword() async throws -> Form? {
            let deadline = ContinuousClock.now + OnePasswordAutofill.secondStepWait
            while ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(250))
                if let form = try await findForm(secondStep: true), form.fields.password { return form }
            }
            return nil
        }

        // MARK: Typing

        /// Focuses the scanned field, selects its text, and inserts `value` over it. Returns whether the field holds
        /// it. Only when a framework threw the text away does a script carry the value itself.
        private func put(_ value: String, field: String, index: Int = 0, isSecret: Bool, in frame: FrameHandle?) async throws -> Bool {
            guard try await cdp.evaluate(Scripts.focus(field, index: index), in: frame, timeout: .seconds(3)) == "true" else { return false }
            _ = try await cdp.send("Input.insertText", ["text": value])
            let check = Scripts.afterInsert(field, index: index, expectedLength: value.utf16.count, isSecret: isSecret)
            switch try await cdp.evaluate(check, in: frame, timeout: .seconds(3)) {
            case "ok":
                return true
            case "mismatch":
                let set = Scripts.fallbackSet(field, index: index, value: value, isSecret: isSecret)
                return try await cdp.evaluate(set, in: frame, timeout: .seconds(3)) == "true"
            default:
                return false
            }
        }

        /// A code field takes the whole code; split boxes take one character each, in order.
        private func putCode(_ code: String, boxes: Int, in frame: FrameHandle?) async throws -> Bool {
            if boxes <= 1 { return try await put(code, field: "otp", isSecret: true, in: frame) }
            let chars = Array(code)
            guard chars.count <= boxes else { return false }
            for (index, char) in chars.enumerated() {
                guard try await put(String(char), field: "otp", index: index, isSecret: true, in: frame) else { return false }
            }
            return true
        }

        /// Return in the focused field, as a key the person pressed. CEFBridge drops the key if the page leaves it
        /// alone, so it never reaches the window or the menu bar.
        private func pressReturn() async throws {
            let enter = try Keys.parse("Enter").key
            let base: JSONObject = ["key": enter.key, "code": enter.code, "windowsVirtualKeyCode": enter.keyCode,
                                    "nativeVirtualKeyCode": enter.keyCode]
            let text = enter.text ?? "\r"
            _ = try await cdp.send("Input.dispatchKeyEvent", base.merging(["type": "keyDown", "text": text, "unmodifiedText": text]) { $1 })
            _ = try await cdp.send("Input.dispatchKeyEvent", base.merging(["type": "keyUp"]) { $1 })
        }
    }
}
