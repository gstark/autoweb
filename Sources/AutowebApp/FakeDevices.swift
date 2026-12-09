import AutowebCore
import Foundation

/// `geo` and `media`: a fake position and a fake camera and microphone for every tab of a workspace.
///
/// Both are page scripts that answer the page's calls themselves, so the real Location Services, camera and
/// microphone are never asked and macOS never shows a permission prompt. Each script goes into every later document
/// (`Page.addScriptToEvaluateOnNewDocument`) and into the page loaded now.
extension Browser {
    /// Installs the workspace's fake devices into a tab whose DevTools session just started.
    func applyFakeDevices(_ workspace: Workspace, to session: TabSession) async {
        if let geo = workspace.geoLocation { await applyGeo(geo, to: session) }
        if let media = workspace.fakeMedia { await applyMedia(media, to: session) }
    }

    func geo(_ request: Request) async throws -> Response {
        let workspace = try existingWorkspace(request)
        switch request.command {
        case "geo set":
            let geo = try GeoLocation.parse(latitude: request.args[0], longitude: request.args[1], accuracy: request.options["accuracy"])
            workspace.geoLocation = geo
            for session in await loadedTabs(workspace) { await applyGeo(geo, to: session) }
            return Response(ok: true, sections: [.result(Self.describe(geo))])
        case "geo clear":
            let had = workspace.geoLocation != nil
            workspace.geoLocation = nil
            for session in await loadedTabs(workspace) { await applyGeo(nil, to: session) }
            return Response(ok: true, sections: [.result(had ? "cleared the position of workspace \(workspace.name)" : "workspace \(workspace.name) had no position set")])
        default:
            return Response(ok: true, sections: [.result(workspace.geoLocation.map(Self.describe) ?? "none")])
        }
    }

    func media(_ request: Request) async throws -> Response {
        let workspace = try existingWorkspace(request)
        switch request.command {
        case "media set":
            let config: FakeMediaConfig
            if request.args[0] == "pattern" {
                if let kind = request.options["kind"], kind != MediaKind.pattern.rawValue {
                    throw Failure("--kind \(kind) needs a file; media set pattern gives a test pattern and a tone")
                }
                config = FakeMediaConfig(kind: .pattern)
            } else {
                // The CLI copied the file into the root's staging folder; the caller's own folders stay closed to the app.
                guard let staged = request.options[MediaFile.stagedOption] else {
                    throw Failure("media set takes pattern or a file path; the file did not arrive")
                }
                let uri = try MediaFile.readStaged(staged, stagingFolder: Autoweb.paths.stagingFolder)
                config = FakeMediaConfig(mediaURL: uri, kind: MediaKind(rawValue: request.options["kind"] ?? "both") ?? .both)
            }
            workspace.fakeMedia = config
            workspace.fakeMediaSource = request.args[0]
            for session in await loadedTabs(workspace) { await applyMedia(config, to: session) }
            return Response(ok: true, sections: [.result(describeMedia(workspace))])
        case "media clear":
            let had = workspace.fakeMedia != nil
            workspace.fakeMedia = nil
            workspace.fakeMediaSource = nil
            for session in await loadedTabs(workspace) { await applyMedia(nil, to: session) }
            return Response(ok: true, sections: [.result(had ? "removed the fake camera and microphone of workspace \(workspace.name)" : "workspace \(workspace.name) had no fake media")])
        default:
            return Response(ok: true, sections: [.result(describeMedia(workspace))])
        }
    }

    /// The sessions of the workspace's attached tabs, with their DevTools session started so the change sticks. An
    /// unloaded tab gets the devices when its DevTools session starts.
    private func loadedTabs(_ workspace: Workspace) async -> [TabSession] {
        let sessions = workspace.tabs.compactMap { $0.isAttached ? $0.session : nil }
        for session in sessions { try? await session.cdp.start() }
        return sessions
    }

    private static func describe(_ geo: GeoLocation) -> String {
        "\(geo.latitude), \(geo.longitude) (accuracy \(geo.accuracy) m)"
    }

    private func describeMedia(_ workspace: Workspace) -> String {
        guard let config = workspace.fakeMedia else { return "none" }
        if config.kind == .pattern { return "pattern: a moving test picture and a tone" }
        return "\(config.kind.rawValue) from \(workspace.fakeMediaSource ?? "a file")"
    }

    private func applyGeo(_ geo: GeoLocation?, to session: TabSession) async {
        if let geo {
            _ = try? await session.cdp.send("Emulation.setGeolocationOverride", geo.cdpParams(), timeout: .seconds(5))
        } else {
            _ = try? await session.cdp.send("Emulation.clearGeolocationOverride", timeout: .seconds(5))
        }
        let shim = GeoLocation.shimScript(for: geo)
        try? await session.cdp.scripts.set(key: "geo", source: geo == nil ? nil : shim, live: shim)
    }

    private func applyMedia(_ config: FakeMediaConfig?, to session: TabSession) async {
        guard let config else {
            try? await session.cdp.scripts.set(key: "media", source: nil,
                                               live: "(() => typeof window.__autowebSetFakeMedia === 'function' ? (window.__autowebSetFakeMedia(null), 1) : 0)()")
            return
        }
        // On a page that has the shim, running it again only swaps the config in.
        let shim = FakeMediaScripts.shimScript(config: config)
        try? await session.cdp.scripts.set(key: "media", source: shim, live: shim)
    }
}
