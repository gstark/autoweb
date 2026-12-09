import AppKit
import AutowebCore
import Foundation

/// Workspace-scoped clipboard commands and CDP binding bridge.
extension Browser {
    func clipboard(_ request: Request) throws -> Response {
        let workspace = try existingWorkspace(request)
        if request.command == "clipboard set" {
            workspace.clipboard.setFromCLI(request.args[0])
            let count = request.args[0].count
            return Response(ok: true, sections: [.bare("the clipboard of workspace \(workspace.name) holds \(count) character(s); every page in it can paste them")])
        }
        guard let text = workspace.clipboard.text else {
            return Response(ok: true, sections: [.bare("the clipboard of workspace \(workspace.name) is empty")])
        }
        let origin = workspace.clipboard.origin.map { "\($0) (only pages there can paste it)" } ?? "any page in the workspace"
        return Response(ok: true, sections: [.result(text), Section("Clipboard", "- From: \(origin)", format: .fields, context: true)])
    }

    /// A page's call on the clipboard binding. Right after the person's own click or key the Mac's clipboard is used;
    /// otherwise the workspace's, where a page reads only what its own origin (or the CLI) put there.
    func clipboardCall(from tab: Tab, _ params: JSONObject) {
        guard params["name"] as? String == ClipboardScripts.defaultBindingName,
              let payload = params["payload"] as? String, let context = params["executionContextId"] as? Int,
              let message = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? JSONObject,
              let id = message["id"] as? Int, let op = message["op"] as? String,
              let workspace = tab.workspace else { return }
        let origin = message["origin"] as? String ?? "null"
        let route = ClipboardRoutingPolicy.decide(lastAgentInputAt: workspace.lastAgentInputAt,
                                                  lastHumanInputAt: model.lastHumanInputAt)
        let redactor = SecretRedactor(secrets[workspace.name] ?? [])
        let reply: JSONObject
        switch op {
        case "write":
            guard let text = message["text"] as? String else {
                reply = ["ok": false, "denied": true]
                break
            }
            if route == .system {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            } else {
                workspace.clipboard.setFromPage(text, origin: origin)
                tab.events.append("clipboard: copied \(WorkspaceClipboard.quoted(text, limit: 80, redactor: redactor)) from \(origin)")
            }
            reply = ["ok": true]
        case "read":
            if route == .system {
                reply = ["ok": true, "text": NSPasteboard.general.string(forType: .string) ?? ""]
            } else if let text = workspace.clipboard.read(forOrigin: origin) {
                reply = ["ok": true, "text": text]
                if message["event"] as? String == "paste" {
                    tab.events.append("clipboard: pasted \(text.count) character(s) into \(origin)")
                }
            } else if !workspace.clipboard.isEmpty {
                reply = ["ok": false, "denied": true]
                tab.events.append("clipboard: blocked \(origin) from reading what \(workspace.clipboard.origin ?? "another origin") copied")
            } else {
                reply = ["ok": true, "text": ""]
            }
        default:
            reply = ["ok": false, "denied": true]
        }
        let json = JSLiteral.encodeJSONObject(reply)
        let replyName = JSLiteral.string(ClipboardScripts.replyFunctionName())
        let expression = "globalThis[\(replyName)](\(id), \(json))"
        guard let session = tab.session else { return }
        Task { _ = try? await session.cdp.send("Runtime.evaluate", ["expression": expression, "contextId": context], timeout: .seconds(5)) }
    }
}
