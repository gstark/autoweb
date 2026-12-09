import AutowebCore
import CEFBridge
import Foundation

/// A page's alert, confirm, prompt or beforeunload, held open until the agent answers it. No native dialog shows.
@MainActor
final class PendingDialog {
    enum Kind: String {
        case alert, confirm, prompt, beforeUnload = "beforeunload"
    }

    let type: Kind
    let message: String
    let defaultPrompt: String
    private var completion: AWJSDialogCompletion?

    init(type: Kind, message: String, defaultPrompt: String, completion: @escaping AWJSDialogCompletion) {
        (self.type, self.message, self.defaultPrompt) = (type, message, defaultPrompt)
        self.completion = completion
    }

    /// CEF's callback runs exactly once, whoever answers first.
    func resolve(accept: Bool, text: String?) {
        completion?(accept, text)
        completion = nil
    }

    var summary: String { "\(type.rawValue): \(message.debugDescription)" }
}

/// A command's DevTools call that a JavaScript dialog cut short: the page answers nothing until the dialog closes.
struct DialogOpened: Error, CustomStringConvertible {
    var description: String { "a JavaScript dialog is open" }
}

extension Tab {
    /// A dialog the page opened. The command waiting on the page returns at once and reports it; the dialog stays
    /// open for `dialog status`, `dialog accept` or `dialog dismiss`.
    func openDialog(type: AWJSDialogType, message: String, defaultPrompt: String, completion: @escaping AWJSDialogCompletion) -> Bool {
        // Without a session the delegate is already gone; CEFBridge dismisses the dialog.
        guard let session else { return false }
        // A second one cannot open while the first holds the page; should it, the older one is answered first.
        session.dialog?.resolve(accept: false, text: nil)
        let kind: PendingDialog.Kind = switch type {
        case .confirm: .confirm
        case .prompt: .prompt
        case .beforeUnload: .beforeUnload
        default: .alert
        }
        let pending = PendingDialog(type: kind, message: message, defaultPrompt: defaultPrompt, completion: completion)
        session.dialog = pending
        events.append("dialog \(pending.summary)")
        session.cdp.blockedByDialog = true
        session.cdp.interrupt(DialogOpened())
        // A load the command waits for cannot end while the dialog holds the page.
        loaded.fire(.dialog)
        return true
    }

    /// Answers the open dialog and lets the page run again.
    func answerDialog(accept: Bool, text: String?) {
        guard let session, let pending = session.dialog else { return }
        session.dialog = nil
        session.cdp.blockedByDialog = false
        pending.resolve(accept: accept, text: text)
        // A dialog during a reloaded tab's first load blocked the removal of its one-shot sessionStorage restore.
        if session.cdp.scripts.contains(TabSession.sessionRestoreScript) {
            Task { await session.removeSessionRestoreScript() }
        }
    }
}

/// dialog status, accept and dismiss.
extension Browser {
    static let dialogNote = "a JavaScript dialog is open; answer it with: autoweb dialog accept [text] | dialog dismiss"

    func dialog(_ request: Request) async throws -> Response {
        let (workspace, tab) = try currentTab(request)
        guard let pending = tab.session?.dialog else {
            if request.command == "dialog status" {
                return Response(ok: true, sections: [.result("no dialog is open")] + (await context(tab, in: workspace)))
            }
            throw Failure("no dialog is open in tab \(tab.id); a click that opens one leaves it open for this command")
        }
        switch request.command {
        case "dialog status":
            var lines = ["- Type: \(pending.type.rawValue)", "- Message: \(pending.message)"]
            if pending.type == .prompt { lines.append("- Default: \(pending.defaultPrompt)") }
            return Response(ok: true, sections: [Section("Dialog", lines.joined(separator: "\n"), format: .fields)] + (await context(tab, in: workspace)))
        case "dialog accept":
            let text = request.args.first
            if text != nil, pending.type != .prompt {
                throw Failure("the open dialog is a \(pending.type.rawValue), which takes no text; run autoweb dialog accept without it")
            }
            tab.beginLoadWait()
            tab.answerDialog(accept: true, text: pending.type == .prompt ? (text ?? pending.defaultPrompt) : nil)
        default:
            tab.beginLoadWait()
            tab.answerDialog(accept: false, text: nil)
        }
        let verb = request.command == "dialog accept" ? "accepted" : "dismissed"
        // Accepting a beforeunload, or a confirm whose script navigates, starts a load.
        let outcome = await tab.waitForNavigation(startWithin: .milliseconds(300), timeout: .seconds(loadSeconds(request)))
        return await loadResponse(outcome, tab, in: workspace, request, answer: [.result("\(verb) the \(pending.type.rawValue) dialog \(pending.message.debugDescription)")])
    }

    /// Before any other command: a dialog nobody answered would hold its page, and every command on it, for good.
    /// A beforeunload is accepted, so the navigation or close that asked goes on; the rest are dismissed.
    func dismissForgottenDialogs(_ request: Request) {
        guard let workspace = model.workspace(named: request.workspace) else { return }
        for tab in workspace.tabs {
            guard let pending = tab.session?.dialog else { continue }
            let accept = pending.type == .beforeUnload
            tab.answerDialog(accept: accept, text: nil)
            tab.events.append("dialog \(pending.summary) was \(accept ? "accepted" : "dismissed") before \(request.command) ran")
        }
    }

    /// The reply for a command a dialog cut short: what the page looks like, the dialog among the events.
    func dialogResponse(_ tab: Tab, in workspace: Workspace, answer: [Section] = []) async -> Response {
        Response(ok: true, sections: answer + (await context(tab, in: workspace, note: Self.dialogNote)))
    }
}
