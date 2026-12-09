import AutowebCore
import Foundation

/// `video start`, `video stop` and `video status`: a demo video of the workspace's current tab. Screenshots come
/// through DevTools, so recording never shows, raises or focuses the window.
extension Browser {
    func video(_ request: Request) async throws -> Response {
        let workspace = try existingWorkspace(request)
        let recording = workspace.tabs.first { $0.session?.recorder != nil }
        switch request.command {
        case "video start":
            if let recording {
                throw Failure("workspace \(workspace.name) already records tab \(recording.id) to \(recording.session?.recordingPath ?? "a file"); "
                    + "run autoweb video stop first")
            }
            guard let tab = workspace.currentTab else { throw Failure("workspace \(workspace.name) has no current tab") }
            let session = try tab.loadedSession()
            let path = try request.options["out"] ?? defaultVideoPath()
            // The CLI makes the path absolute; the app's own working directory means nothing to the caller.
            guard path.hasPrefix("/") else { throw Failure("video start needs an absolute path, not '\(path)'") }
            let recorder = VideoRecorder(session: session, outputURL: URL(fileURLWithPath: path))
            try recorder.start()
            session.recorder = recorder
            session.recordingPath = path
            return Response(ok: true, sections: [.result("recording tab \(tab.id) to \(path)")] + (await context(tab, in: workspace)))
        case "video stop":
            guard let session = recording?.session, let recorder = session.recorder else {
                throw Failure("workspace \(workspace.name) is not recording; start with autoweb video start")
            }
            session.recorder = nil
            session.recordingPath = nil
            let result = try await recorder.stop()
            let fields = [
                "- Duration: \(String(format: "%.1f", result.durationSeconds)) s",
                "- Frames: \(result.frameCount)",
                "- Bytes: \(result.fileSizeBytes)",
            ]
            return Response(ok: true, sections: [.result(result.path), Section("Video", fields.joined(separator: "\n"), format: .fields)])
        default:
            guard let tab = recording else { return Response(ok: true, sections: [.result("not recording")]) }
            return Response(ok: true, sections: [.result("recording tab \(tab.id) to \(tab.session?.recordingPath ?? "a file")")])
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
