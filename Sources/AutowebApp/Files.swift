import AutowebCore
import CEFBridge
import Darwin
import Foundation

/// A `download` command's file, from the moment it is armed until Chrome finishes writing it.
@MainActor
final class DownloadWait {
    /// Where `-o` asked for the file; nil puts it in the root's downloads folder.
    let out: String?
    var id: UInt32?
    var path: String?
    var bytes: Int64 = 0
    var complete = false
    var canceled = false
    let changed = Signal<Void>()

    init(out: String?) { self.out = out }
}

extension Tab {
    /// A file chooser the page opened: it gets the files `upload` queued, or is cancelled. No Open panel shows.
    func fileChooser(completion: @escaping AWFileDialogCompletion) -> Bool {
        guard let session, let files = session.uploadFiles else { return false }
        session.uploadFiles = nil
        completion(files)
        return true
    }

    /// Where a download goes. Armed by `download`, it is that command's file; otherwise it lands in the root's
    /// downloads folder and the next reply says so. Never a Save panel.
    func downloadDestination(id: UInt32, url: String, suggestedName: String) -> String? {
        let armed = workspace?.download.flatMap { $0.id == nil ? $0 : nil }
        let path: String
        do {
            if let out = armed?.out {
                let target = try PrivateFile.validateTarget(out)
                // Missing folders are made 0700, like every other file autoweb writes; existing ones keep their mode.
                try PrivateFile.createDirectory(target.deletingLastPathComponent())
                // Chrome would write "name (1)" beside a file already there; -o names this exact file. Only a regular
                // file goes: a symlink or folder put there since the check stays, and Chrome's write then fails.
                var st = stat()
                if lstat(out, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG { unlink(out) }
                path = out
            } else {
                path = try Self.managedDownloadPath(suggestedName.isEmpty ? (URL(string: url)?.lastPathComponent ?? "") : suggestedName)
            }
        } catch {
            events.append("download of \(suggestedName.isEmpty ? url : suggestedName) refused: \(error)")
            return nil
        }
        if let armed {
            armed.id = id
            armed.path = path
            armed.changed.fire(())
        } else {
            events.append("download started: \(path)")
        }
        return path
    }

    func downloadUpdated(id: UInt32, path: String, bytes: Int64, complete: Bool, canceled: Bool) {
        if complete, !path.isEmpty { Self.makeOwnerOnly(path) }
        if let armed = workspace?.download, armed.id == id {
            if !path.isEmpty { armed.path = path }
            armed.bytes = bytes
            armed.complete = complete
            armed.canceled = canceled
            armed.changed.fire(())
            return
        }
        if complete { events.append("download finished: \(path) (\(bytes) bytes)") }
        if canceled { events.append("download canceled: \(path)") }
    }

    /// Chrome writes a download with the umask's mode (usually 0644). A downloaded file is often private (a bank
    /// statement, an invoice), so it becomes 0600 like PDFs and screenshots. Through the open file, so a symlink
    /// swapped in at `path` is never followed.
    static func makeOwnerOnly(_ path: String) {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return }
        fchmod(fd, 0o600)
    }

    /// `<root>/downloads/<name>`, in a folder only this user reads, never over a file already there.
    static func managedDownloadPath(_ suggested: String) throws -> String {
        let folder = Autoweb.paths.downloadsFolder
        try PrivateFile.createDirectory(folder)
        var name = (suggested as NSString).lastPathComponent.replacingOccurrences(of: ":", with: "_")
        while name.hasPrefix(".") { name.removeFirst() }
        if name.isEmpty { name = "download" }
        let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var candidate = folder.appendingPathComponent(name).path
        var n = 1
        while FileManager.default.fileExists(atPath: candidate) {
            n += 1
            candidate = folder.appendingPathComponent(ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)").path
        }
        return candidate
    }
}

/// upload and download.
extension Browser {
    /// Sets files on an `<input type=file>` through DevTools, which fires its input and change events as a person's
    /// choice does. Any other target is clicked with the files queued for the chooser it opens.
    func upload(_ request: Request) async throws -> Response {
        let (workspace, tab) = try currentTab(request)
        let session = try tab.loadedSession()
        let target = request.args[0]
        let files = Array(request.args.dropFirst())
        try await prepareInput(tab)
        return try await act(request, tab, in: workspace) {
            // A file input is often styled away to nothing behind its button, so it only has to exist.
            let located = try await present(tab, target, request)
            if located.info.tag == "input", located.info.type == "file" {
                let object = try await session.cdp.remoteObject(PageScripts.element(TargetSelector(kind: .ref(located.ref)), refSeed: session.refSeed), in: located.frame)
                defer { Task { _ = try? await session.cdp.send("Runtime.releaseObject", ["objectId": object.id], session: object.session) } }
                _ = try await session.cdp.send("DOM.setFileInputFiles", ["files": files, "objectId": object.id], session: object.session)
            } else {
                session.uploadFiles = files
                defer { session.uploadFiles = nil }
                try await click(tab, try await actionable(tab, target, request, enabled: true), request)
                let deadline = Date().addingTimeInterval(3)
                while session.uploadFiles != nil, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
                guard session.uploadFiles == nil else {
                    throw Failure("\(target) opened no file chooser; give the <input type=file> itself (snapshot shows it as a button)")
                }
            }
            let names = files.map { ($0 as NSString).lastPathComponent }
            return "set \(names.count) file\(names.count == 1 ? "" : "s") on \(target): \(names.joined(separator: ", "))"
        }
    }

    /// Clicks the target and waits for the file it downloads. A link Chrome opens inline instead (a PDF) is saved
    /// from the page it shows.
    func download(_ request: Request) async throws -> Response {
        let (workspace, tab) = try currentTab(request)
        let target = request.args[0]
        try await prepareInput(tab)
        let wait = DownloadWait(out: request.options["out"])
        workspace.download = wait
        defer { if workspace.download === wait { workspace.download = nil } }
        let located = try await actionable(tab, target, request, enabled: true)
        tab.beginLoadWait()
        do {
            try await click(tab, located, request)
        } catch is DialogOpened {
            return await dialogResponse(tab, in: workspace)
        }
        workspace.lastAgentInputAt = Date()
        let seconds = Double(request.timeout.map { max(1, $0 - 1) } ?? Self.defaultTimeout - 1)
        let deadline = Date().addingTimeInterval(seconds)
        let clicked = Date()
        while !wait.complete {
            if wait.canceled { throw Failure("the download from \(target) was canceled") }
            if wait.id == nil, Date().timeIntervalSince(clicked) > 1.5, !tab.isLoading, let saved = try await savedInline(tab, wait) {
                return Response(ok: true, sections: [.result(saved.text)] + (await context(tab, in: workspace)), artifactPath: saved.path)
            }
            guard Date() < deadline else {
                throw Failure(wait.id == nil ? "\(target) started no download within \(Self.number(seconds)) s"
                    : "the download to \(wait.path ?? "?") did not finish within \(Self.number(seconds)) s (\(wait.bytes) bytes so far)")
            }
            _ = await wait.changed.wait(timeout: .milliseconds(250))
        }
        let path = wait.path ?? ""
        return Response(ok: true, sections: [.result("saved \(path) (\(wait.bytes) bytes)")] + (await context(tab, in: workspace)),
                        artifactPath: wait.path)
    }

    /// When the click opened a PDF in the tab (or in a popup it made current) instead of downloading it, its bytes.
    private func savedInline(_ tab: Tab, _ wait: DownloadWait) async throws -> (text: String, path: String)? {
        let shown = tab.workspace?.currentTab ?? tab
        guard let type = try? await shown.session?.cdp.evaluate("document.contentType"), type == "application/pdf" else { return nil }
        let json = try await pageScript(shown, PageScripts.documentBytesBody, [:], in: nil, lite: true)
        let reply = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? JSONObject
        guard let encoded = reply?["data"] as? String, let data = Data(base64Encoded: encoded) else { throw Failure("could not read the PDF at \(shown.url)") }
        let name = URL(string: shown.url)?.lastPathComponent ?? "document.pdf"
        let path = try wait.out ?? Tab.managedDownloadPath(name.hasSuffix(".pdf") ? name : name + ".pdf")
        try PrivateFile.write(data, toPath: path)
        return ("saved \(path) (\(data.count) bytes) from the PDF the page showed", path)
    }
}
