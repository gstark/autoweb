import AutowebCore
import Foundation

/// The workspace records one tab, even when the agent selects another tab. Screenshots come
/// through DevTools, so recording never shows, raises or focuses the window.
extension Browser {
    func video(_ request: Request) async throws -> Response {
        let workspace = try existingWorkspace(request)
        let recording = workspace.tabs.first { $0.session?.recorder != nil }
        if request.command == "video start" {
            if let recording {
                throw Failure("workspace \(workspace.name) already records tab \(recording.id) to \(recording.session?.recordingPath ?? "a file"); "
                    + "run autoweb video stop first")
            }
            let (_, tab) = try currentTab(request)
            let session = try tab.loadedSession()
            let path = try request.options["out"] ?? Self.managedOutputPath(folder: "videos", prefix: "demo", ext: "mp4")
            // The CLI makes the path absolute; the app's own working directory means nothing to the caller.
            guard path.hasPrefix("/") else { throw Failure("video start needs an absolute path, not '\(path)'") }
            let recorder = VideoRecorder(
                session: session, outputURL: URL(fileURLWithPath: path),
                showCursor: request.options["no-cursor"] == nil,
                showClicks: request.options["no-clicks"] == nil
            )
            try recorder.start()
            session.recorder = recorder
            session.recordingPath = path
            return await tabReply("recording tab \(tab.id) to \(path)", tab: tab, in: workspace)
        }

        guard let tab = recording, let session = tab.session, let recorder = session.recorder else {
            if request.command == "video status" {
                return Response(ok: true, sections: [.result("not recording")])
            }
            throw Failure("workspace \(workspace.name) is not recording; start with autoweb video start")
        }
        switch request.command {
        case "video pause":
            try await recorder.pause()
            return Response(ok: true, sections: [.result("paused recording tab \(tab.id)")])
        case "video resume":
            try recorder.resume()
            return Response(ok: true, sections: [.result("resumed recording tab \(tab.id)")])
        case "video stop":
            session.recorder = nil
            session.recordingPath = nil
            let result = try await recorder.stop()
            let fields = [
                "- Duration: \(String(format: "%.1f", result.durationSeconds)) s",
                "- Frames: \(result.frameCount)",
                "- Bytes: \(result.fileSizeBytes)",
            ]
            return Response(ok: true, sections: [.result(result.path), Section("Video", fields.joined(separator: "\n"), format: .fields, context: true)])
        default:
            let state = recorder.isPaused ? "paused" : "recording"
            let path = session.recordingPath ?? "a file"
            return Response(ok: true, sections: [.result("\(state) tab \(tab.id) to \(path)")])
        }
    }
}
