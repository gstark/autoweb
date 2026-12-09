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
            for session in loadedTabs(workspace) { await applyGeo(geo, to: session) }
            return Response(ok: true, sections: [.result(Self.describe(geo))])
        case "geo clear":
            let had = workspace.geoLocation != nil
            workspace.geoLocation = nil
            for session in loadedTabs(workspace) { await applyGeo(nil, to: session) }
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
                // The CLI read the file and sent it as a data URI.
                guard let data = request.options["data"], data.hasPrefix("data:") else {
                    throw Failure("media set takes pattern or a file path; the file did not arrive")
                }
                config = FakeMediaConfig(mediaURL: data, kind: MediaKind(rawValue: request.options["kind"] ?? "both") ?? .both)
            }
            workspace.fakeMedia = config
            workspace.fakeMediaSource = request.args[0]
            for session in loadedTabs(workspace) { await applyMedia(config, to: session) }
            return Response(ok: true, sections: [.result(describeMedia(workspace))])
        case "media clear":
            let had = workspace.fakeMedia != nil
            workspace.fakeMedia = nil
            workspace.fakeMediaSource = nil
            for session in loadedTabs(workspace) { await applyMedia(nil, to: session) }
            return Response(ok: true, sections: [.result(had ? "removed the fake camera and microphone of workspace \(workspace.name)" : "workspace \(workspace.name) had no fake media")])
        default:
            return Response(ok: true, sections: [.result(describeMedia(workspace))])
        }
    }

    /// The sessions of the workspace's attached tabs. An unloaded tab gets the devices when its DevTools session starts.
    private func loadedTabs(_ workspace: Workspace) -> [TabSession] {
        workspace.tabs.compactMap { $0.isAttached ? $0.session : nil }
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
        let json = geo.map { "{\"latitude\":\($0.latitude),\"longitude\":\($0.longitude),\"accuracy\":\($0.accuracy)}" } ?? "null"
        await install("geo", source: geo == nil ? nil : Self.geoShim(json), live: Self.geoShim(json), in: session)
    }

    private func applyMedia(_ config: FakeMediaConfig?, to session: TabSession) async {
        guard let config else {
            await install("media", source: nil,
                          live: "(() => typeof window.__autowebSetFakeMedia === 'function' ? (window.__autowebSetFakeMedia(null), 1) : 0)()", in: session)
            return
        }
        let shim = FakeMediaScripts.shimScript(config: config)
        await install("media", source: shim, live: shim + "\n" + FakeMediaScripts.updateScript(config: config), in: session)
    }

    /// Replaces the tab's script for `key` with `source` (nil removes it), then runs `live` in the page loaded now.
    private func install(_ key: String, source: String?, live: String, in session: TabSession) async {
        if let old = session.deviceScriptIDs.removeValue(forKey: key) {
            _ = try? await session.cdp.send("Page.removeScriptToEvaluateOnNewDocument", ["identifier": old], timeout: .seconds(5))
        }
        if let source, let reply = try? await session.cdp.send("Page.addScriptToEvaluateOnNewDocument", ["source": source], timeout: .seconds(5)),
           let id = reply["identifier"] as? String {
            session.deviceScriptIDs[key] = id
        }
        _ = try? await session.cdp.send("Runtime.evaluate", ["expression": live], timeout: .seconds(5))
    }

    /// Answers `navigator.geolocation` from `__autowebGeo` while it is set, and passes to the real API once cleared.
    /// Running it again only changes the position, and live `watchPosition` callbacks get the new one.
    static func geoShim(_ json: String) -> String {
        """
        (() => {
          const G = globalThis;
          const proto = G.Geolocation && G.Geolocation.prototype;
          if (proto && !G.__autowebSetGeo) {
            const real = { get: proto.getCurrentPosition, watch: proto.watchPosition, clear: proto.clearWatch };
            const watches = new Map();
            let nextID = 1000000;
            const position = (c) => {
              const coords = { latitude: c.latitude, longitude: c.longitude, accuracy: c.accuracy,
                               altitude: null, altitudeAccuracy: null, heading: null, speed: null };
              coords.toJSON = () => ({ latitude: c.latitude, longitude: c.longitude, accuracy: c.accuracy });
              const p = { coords, timestamp: Date.now() };
              p.toJSON = () => ({ coords: coords.toJSON(), timestamp: p.timestamp });
              return p;
            };
            const patch = (name, fn) => Object.defineProperty(proto, name, { configurable: true, writable: true, value: fn });
            patch('getCurrentPosition', function (ok, err, opts) {
              const c = G.__autowebGeo;
              if (!c) return real.get.call(this, ok, err, opts);
              setTimeout(() => ok(position(c)), 0);
            });
            patch('watchPosition', function (ok, err, opts) {
              const c = G.__autowebGeo;
              if (!c) return real.watch.call(this, ok, err, opts);
              const id = nextID++;
              watches.set(id, ok);
              setTimeout(() => ok(position(c)), 0);
              return id;
            });
            patch('clearWatch', function (id) {
              if (watches.delete(id)) return;
              return real.clear.call(this, id);
            });
            Object.defineProperty(G, '__autowebSetGeo', { configurable: true, value: (c) => {
              G.__autowebGeo = c;
              if (c) for (const ok of watches.values()) setTimeout(() => ok(position(c)), 0);
            } });
          }
          if (G.__autowebSetGeo) G.__autowebSetGeo(\(json));
        })();
        """
    }
}
