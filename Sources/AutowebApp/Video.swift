import AutowebCore
import Foundation

/// `video start`, `video stop` and `video status`: a demo video of the workspace's current tab. Screenshots come
/// through DevTools, so recording never shows, raises or focuses the window.
extension Browser {
    func video(_ request: Request) async throws -> Response {
        let workspace = try existingWorkspace(request)
        let recording = workspace.tabs.first { $0.recorder != nil }
        switch request.command {
        case "video start":
            if let recording {
                throw Failure("workspace \(workspace.name) already records tab \(recording.id) to \(recording.recordingPath ?? "a file"); "
                    + "run autoweb video stop first")
            }
            guard let tab = workspace.currentTab else { throw Failure("workspace \(workspace.name) has no current tab") }
            let path = try request.options["out"] ?? defaultVideoPath()
            // The CLI makes the path absolute; the app's own working directory means nothing to the caller.
            guard path.hasPrefix("/") else { throw Failure("video start needs an absolute path, not '\(path)'") }
            let recorder = VideoRecorder(tab: tab, outputURL: URL(fileURLWithPath: path))
            try recorder.start()
            tab.recorder = recorder
            tab.recordingPath = path
            return Response(ok: true, sections: [.result("recording tab \(tab.id) to \(path)")] + context(tab, in: workspace))
        case "video stop":
            guard let tab = recording, let recorder = tab.recorder else {
                throw Failure("workspace \(workspace.name) is not recording; start with autoweb video start")
            }
            tab.recorder = nil
            tab.recordingPath = nil
            let result = try await recorder.stop()
            let fields = [
                "- Duration: \(String(format: "%.1f", result.durationSeconds)) s",
                "- Frames: \(result.frameCount)",
                "- Bytes: \(result.fileSizeBytes)",
            ]
            return Response(ok: true, sections: [.result(result.path), Section("Video", fields.joined(separator: "\n"), format: .fields)])
        default:
            guard let tab = recording else { return Response(ok: true, sections: [.result("not recording")]) }
            return Response(ok: true, sections: [.result("recording tab \(tab.id) to \(tab.recordingPath ?? "a file")")])
        }
    }

    /// `<root>/videos/demo-<time>.mp4`, in a 0700 folder.
    private func defaultVideoPath() throws -> String {
        let folder = Autoweb.root.appendingPathComponent("videos")
        try PrivateFile.createDirectory(folder)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return folder.appendingPathComponent("demo-\(formatter.string(from: Date())).mp4").path
    }
}

/// `passkey list` and `passkey delete`, over the passkeys `PasskeyManager` keeps in `<root>/passkeys.json`.
extension Browser {
    /// Copies new and changed passkeys out of the virtual authenticators of every named profile's loaded tabs.
    func syncPasskeys(_ workspaces: [Workspace]? = nil) async {
        for workspace in workspaces ?? model.workspaces {
            guard let profile = workspace.profileName else { continue }
            for tab in workspace.tabs where tab.isAttached && !tab.isClosed {
                await passkeys.syncFromTab(tab, profileName: profile)
            }
        }
    }

    func passkey(_ request: Request) async throws -> Response {
        if let profile = request.profile { try ProfileStore.checkName(profile) }
        // -p's profile, else the open workspace's named one, else every profile.
        let profile = request.profile ?? model.workspace(named: request.workspace)?.profileName
        await syncPasskeys()
        if request.command == "passkey delete" {
            let deleted = try passkeys.delete(idPrefix: request.args[0], profile: profile)
            let tabs = model.workspaces.filter { $0.profileName == deleted.profile }.flatMap(\.tabs)
            await passkeys.removeFromAuthenticators(deleted, tabs: tabs)
            return Response(ok: true, sections: [.result("deleted passkey \(deleted.publicSummary())")])
        }
        let stored = try passkeys.store.list(profile: profile, rpId: request.options["rp"])
        let scope = profile.map { "profile \($0)" } ?? "any profile"
        let lines = stored.map { "- " + $0.publicSummary() }
        return Response(ok: true, sections: [
            Section("Passkeys", lines.isEmpty ? "no passkeys for \(scope)" : lines.joined(separator: "\n"), format: .lines),
        ])
    }
}
