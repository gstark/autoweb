import AppKit
import AutowebCore
import Foundation
import ImageIO

struct ViewportEmulation {
    var width: Int?
    var height: Int?
    var device: String?
    var colorScheme: String?
    var reducedMotion: String?
    var timezone: String?
    var locale: String?
    var userAgent: String?
}

/// `screenshot`, `pdf`, `viewport` (`get`, `resize`/`set`, `emulate`), and `permissions` (`grant`, `reset`).
/// All run through CDP so they never activate Autoweb or raise its window.
extension Browser {

    func screenshot(_ request: Request) async throws -> Response {
        let (workspace, tab) = try currentTab(request)
        let session = try tab.loadedSession()
        try await session.cdp.start()
        let options = request.options
        let target = request.args.first
        let fullPage = options["full-page"] != nil
        let annotate = options["annotate"] != nil
        if target != nil && fullPage {
            throw Failure("use either a target or --full-page, not both")
        }

        // The baseline is read and the diff target checked before the capture, so a bad path costs no screenshot.
        let diffOut = options["diff-out"]
        if diffOut != nil && options["baseline"] == nil {
            throw Failure("--diff-out needs --baseline")
        }
        let baseline = try options["baseline"].map { try PrivateFile.read($0, maxBytes: Self.maxBaselineBytes, followLinks: true) }
        if let diffOut { _ = try PrivateFile.validateTarget(diffOut) }

        let format = try Self.screenshotFormat(option: options["format"], out: options["out"])
        let ext = format == "jpeg" ? "jpg" : "png"
        let outPath: String
        if let rawOut = options["out"] {
            _ = try PrivateFile.validateTarget(rawOut)
            outPath = rawOut
        } else {
            outPath = try Self.managedOutputPath(folder: "screenshots", prefix: "screenshot", ext: ext)
        }

        let scale: Double = options["2x"] != nil ? 2.0 : 1.0
        let clipRect: (x: Double, y: Double, width: Double, height: Double)
        var beyondViewport = false
        if let target {
            let located = try await present(tab, target, request)
            _ = try? await pageScript(tab, PageScripts.revealBody, ["target": located.ref], in: located.frame)
            let updated = try await inspect(tab, target)
            let rect = updated.clickRect
            guard rect.width > 0, rect.height > 0 else {
                throw Failure("\(target) has zero size and cannot be screenshotted")
            }
            let metrics = try await session.cdp.layoutMetrics()
            beyondViewport = true
            clipRect = (metrics.pageX + rect.origin.x, metrics.pageY + rect.origin.y, rect.width, rect.height)
        } else if fullPage {
            let metrics = try await session.cdp.layoutMetrics()
            beyondViewport = true
            clipRect = (0.0, 0.0, max(1.0, metrics.contentWidth), max(1.0, metrics.contentHeight))
        } else {
            let metrics = try await session.cdp.layoutMetrics()
            clipRect = (metrics.pageX, metrics.pageY, max(1.0, metrics.clientWidth), max(1.0, metrics.clientHeight))
        }
        let clip: JSONObject = [
            "x": clipRect.x,
            "y": clipRect.y,
            "width": clipRect.width,
            "height": clipRect.height,
            "scale": scale,
        ]

        var annotatedCount: Int?
        let data: Data
        if annotate {
            _ = try await snapshotTree(tab, target: nil, limit: 0)
            let extraBoxes = await collectCrossOriginAnnotationBoxes(tab)
            do {
                let script = PageScripts.annotate(clip: clipRect, fullPage: fullPage, extra: extraBoxes, refSeed: session.refSeed)
                let reply = try await evalPageScript(tab, script, as: AnnotateReply.self, in: nil, ref: nil)
                annotatedCount = reply.count
                data = try await session.cdp.captureScreenshot(format: format, quality: format == "jpeg" ? 85 : nil, clip: clip,
                                                               captureBeyondViewport: beyondViewport)
            } catch {
                await removeAnnotationOverlay(tab)
                throw error
            }
            await removeAnnotationOverlay(tab)
        } else {
            data = try await session.cdp.captureScreenshot(format: format, quality: format == "jpeg" ? 85 : nil, clip: clip,
                                                           captureBeyondViewport: beyondViewport)
        }
        try PrivateFile.write(data, toPath: outPath)

        let dims = Self.imageDimensions(data).map { "\($0.width)x\($0.height), " } ?? ""
        let annotated = annotatedCount.map { ", \($0) \($0 == 1 ? "ref" : "refs") annotated" } ?? ""
        var sections: [Section] = [.result("saved \(outPath) (\(dims)\(data.count) bytes\(annotated))")]
        if let baseline {
            sections.append(try Self.diffSection(baseline: baseline, current: data, diffOut: diffOut))
        }
        return Response(ok: true, sections: sections + (await context(tab, in: workspace)), artifactPath: outPath)
    }

    /// A baseline larger than this is not a screenshot.
    private static let maxBaselineBytes = 64 << 20

    /// The `Diff` section of `screenshot --baseline`, after writing the diff image when `diffOut` names one.
    private static func diffSection(baseline: Data, current: Data, diffOut: String?) throws -> Section {
        let diff = try ImageDiff.compare(baseline: baseline, current: current, renderDiff: diffOut != nil)
        var lines = [
            "- Changed: \(diff.changedPixels)/\(diff.totalPixels) pixels (\(String(format: "%.2f", diff.changedPercent))%)",
            "- Baseline: \(diff.baselineSize)",
            "- Current: \(diff.currentSize)",
        ]
        if diff.sizeMismatch { lines.append("- Size mismatch: pixels outside the smaller image count as changed") }
        if let diffOut, let png = diff.diffPNG {
            try PrivateFile.write(png, toPath: diffOut)
            lines.append("- Diff image: \(diffOut)")
        }
        return Section("Diff", lines.joined(separator: "\n"), format: .fields)
    }

    /// Collects interactive ref boxes from cross-origin iframes in top-viewport coordinates so they can be rendered
    /// inside the main document's single overlay container.
    private func collectCrossOriginAnnotationBoxes(_ tab: Tab) async -> [[String: Any]] {
        guard let session = tab.session, !session.frameRefs.isEmpty else { return [] }
        let frames = Set(session.frameRefs.values)
        var boxes: [[String: Any]] = []
        for frame in frames {
            guard let items = try? await evalPageScript(
                tab,
                PageScripts.collectAnnotations(refSeed: session.refSeed),
                as: [AnnotationBox].self,
                in: frame,
                ref: nil,
                timeout: .seconds(5)
            ), !items.isEmpty else { continue }
            let origin = await frameOrigin(tab, frame)
            for item in items {
                boxes.append([
                    "ref": item.ref,
                    "x": item.x + origin.x,
                    "y": item.y + origin.y,
                    "width": item.width,
                    "height": item.height,
                ])
            }
        }
        return boxes
    }

    private func removeAnnotationOverlay(_ tab: Tab) async {
        guard let session = tab.session else { return }
        // Run cleanup in a non-cancelled task so task cancellation during capture still removes the overlay.
        await Task { @MainActor in
            _ = try? await session.cdp.evaluate(PageScripts.removeAnnotations(), in: nil, timeout: .seconds(5))
        }.value
    }

    func pdf(_ request: Request) async throws -> Response {
        let (workspace, tab) = try currentTab(request)
        let session = try tab.loadedSession()
        try await session.cdp.start()
        let options = request.options

        let (paperWidth, paperHeight) = try Self.pdfPaperSize(options["format"])
        let outPath: String
        if let rawOut = options["out"] {
            _ = try PrivateFile.validateTarget(rawOut)
            outPath = rawOut
        } else {
            outPath = try Self.managedOutputPath(folder: "pdfs", prefix: "page", ext: "pdf")
        }

        var params: JSONObject = [
            "printBackground": true,
            "paperWidth": paperWidth,
            "paperHeight": paperHeight,
        ]
        if options["single-page"] != nil {
            let metrics = try await session.cdp.layoutMetrics()
            // Add margin allowance so print pagination keeps the entire document on one page.
            let contentInches = max(2.0, (metrics.contentHeight / 96.0) + 1.0)
            params["paperHeight"] = contentInches
            params["marginTop"] = 0.3
            params["marginBottom"] = 0.3
            params["marginLeft"] = 0.3
            params["marginRight"] = 0.3
        }

        let reply = try await session.cdp.send("Page.printToPDF", params, timeout: .seconds(60))
        guard let encoded = reply["data"] as? String, let data = Data(base64Encoded: encoded) else {
            throw Failure("Page.printToPDF returned no PDF data")
        }
        try PrivateFile.write(data, toPath: outPath)
        return Response(ok: true, sections: [.result("saved \(outPath) (\(data.count) bytes)")] + (await context(tab, in: workspace)),
                        artifactPath: outPath)
    }

    func viewport(_ request: Request) async throws -> Response {
        let (workspace, tab) = try currentTab(request)
        let session = try tab.loadedSession()
        try await session.cdp.start()

        switch request.command {
        case "viewport get":
            let shown = try await session.cdp.evaluate(
                "JSON.stringify({ width: window.innerWidth, height: window.innerHeight, dpr: window.devicePixelRatio, dark: window.matchMedia('(prefers-color-scheme: dark)').matches })",
                as: ShownViewport.self
            )
            var lines = [
                "- Width: \(shown.width)",
                "- Height: \(shown.height)",
                "- Scale: \(Self.number(shown.dpr))",
                "- Color scheme: \(session.emulation.colorScheme ?? (shown.dark ? "dark (auto)" : "light (auto)"))",
            ]
            if let device = session.emulation.device {
                lines.append("- Device: \(device)")
            }
            if let reducedMotion = session.emulation.reducedMotion {
                lines.append("- Reduced motion: \(reducedMotion)")
            }
            if let timezone = session.emulation.timezone {
                lines.append("- Timezone: \(timezone)")
            }
            if let locale = session.emulation.locale {
                lines.append("- Locale: \(locale)")
            }
            if let userAgent = session.emulation.userAgent {
                lines.append("- User agent: \(userAgent)")
            }
            return Response(ok: true, sections: [Section("Viewport", lines.joined(separator: "\n"), format: .fields)] + (await context(tab, in: workspace)))

        case "viewport resize":
            guard let width = Int(request.args[0]), let height = Int(request.args[1]),
                  (1...10_000).contains(width), (1...10_000).contains(height) else {
                throw Failure("viewport width and height must be whole numbers between 1 and 10000")
            }
            _ = try await session.cdp.send("Emulation.setDeviceMetricsOverride", [
                "width": width,
                "height": height,
                "deviceScaleFactor": 0,
                "mobile": false,
            ])
            session.emulation.width = width
            session.emulation.height = height
            session.emulation.device = nil
            return Response(ok: true, sections: [.result("resized viewport to \(width)x\(height)")] + (await context(tab, in: workspace)))

        case "viewport emulate":
            let hasAny = request.options["color-scheme"] != nil
                || request.options["device"] != nil
                || request.options["timezone"] != nil
                || request.options["locale"] != nil
                || request.options["reduced-motion"] != nil
                || request.options["user-agent"] != nil
            guard hasAny else {
                throw Failure("use: autoweb viewport emulate [--device iphone|ipad|pixel|desktop|off] [--color-scheme dark|light|auto] [--reduced-motion reduce|no-preference|auto] [--timezone <iana|auto>] [--locale <bcp47|auto>] [--user-agent <ua|auto>]")
            }
            // All options are checked before any change, so a bad one leaves the tab as it was.
            let device = try request.options["device"].map(EmulationPresets.device)
            let colorScheme = try request.options["color-scheme"].map(EmulationPresets.colorScheme)
            let reducedMotion = try request.options["reduced-motion"].map(EmulationPresets.reducedMotion)
            let timezone: String?? = try request.options["timezone"].map(EmulationPresets.timezone)
            let locale: String?? = try request.options["locale"].map(EmulationPresets.locale)
            let userAgent: String?? = try request.options["user-agent"].map(EmulationPresets.userAgent)

            var actions: [String] = []
            if case .preset(let preset) = device {
                _ = try await session.cdp.send("Emulation.setDeviceMetricsOverride", [
                    "width": preset.width,
                    "height": preset.height,
                    "deviceScaleFactor": preset.deviceScaleFactor,
                    "mobile": preset.mobile,
                ])
                if preset.touch {
                    _ = try await session.cdp.send("Emulation.setTouchEmulationEnabled", [
                        "enabled": true,
                        "maxTouchPoints": preset.maxTouchPoints,
                    ])
                } else {
                    _ = try await session.cdp.send("Emulation.setTouchEmulationEnabled", ["enabled": false])
                }
                if userAgent == nil {
                    var uaParams: JSONObject = ["userAgent": preset.userAgent]
                    if let platform = preset.platform {
                        uaParams["platform"] = platform
                    }
                    _ = try await session.cdp.send("Emulation.setUserAgentOverride", uaParams)
                    session.emulation.userAgent = nil
                }
                session.emulation.device = preset.name
                session.emulation.width = preset.width
                session.emulation.height = preset.height
                actions.append("device=\(preset.name) (\(preset.width)x\(preset.height) @\(Self.number(preset.deviceScaleFactor))x)")
            } else if case .off = device {
                _ = try await session.cdp.send("Emulation.clearDeviceMetricsOverride")
                _ = try await session.cdp.send("Emulation.setTouchEmulationEnabled", ["enabled": false])
                if userAgent == nil {
                    _ = try await session.cdp.send("Emulation.setUserAgentOverride", ["userAgent": ""])
                    session.emulation.userAgent = nil
                }
                session.emulation.device = nil
                session.emulation.width = nil
                session.emulation.height = nil
                actions.append("device=off")
            }
            if colorScheme != nil || reducedMotion != nil {
                let nextColorScheme = colorScheme != nil ? colorScheme?.cdpValue : session.emulation.colorScheme
                let nextReducedMotion = reducedMotion != nil ? reducedMotion?.cdpValue : session.emulation.reducedMotion
                let features: [JSONObject] = EmulationPresets.emulatedMediaFeatures(
                    colorScheme: nextColorScheme,
                    reducedMotion: nextReducedMotion
                ).map { $0 as JSONObject }
                _ = try await session.cdp.send("Emulation.setEmulatedMedia", ["features": features])
                session.emulation.colorScheme = nextColorScheme
                session.emulation.reducedMotion = nextReducedMotion
                if let colorScheme { actions.append("color-scheme=\(colorScheme.rawValue)") }
                if let reducedMotion { actions.append("reduced-motion=\(reducedMotion.rawValue)") }
            }
            if let tzOverride = timezone {
                _ = try await session.cdp.send("Emulation.setTimezoneOverride", ["timezoneId": tzOverride ?? ""])
                session.emulation.timezone = tzOverride
                actions.append("timezone=\(tzOverride ?? "auto")")
            }
            if let locOverride = locale {
                _ = try await session.cdp.send("Emulation.setLocaleOverride", ["locale": locOverride ?? ""])
                session.emulation.locale = locOverride
                actions.append("locale=\(locOverride ?? "auto")")
            }
            if let uaOverride = userAgent {
                _ = try await session.cdp.send("Emulation.setUserAgentOverride", ["userAgent": uaOverride ?? ""])
                session.emulation.userAgent = uaOverride
                actions.append("user-agent=\(uaOverride ?? "auto")")
            }
            return Response(ok: true, sections: [.result("emulating " + actions.joined(separator: ", "))] + (await context(tab, in: workspace)))

        default:
            throw Failure("unknown viewport command '\(request.command)'")
        }
    }

    func permissions(_ request: Request) async throws -> Response {
        let (workspace, tab) = try currentTab(request)
        let session = try tab.loadedSession()
        try await session.cdp.start()

        switch request.command {
        case "permissions grant":
            let cdpPermissions = try EmulationPresets.cdpPermissions(request.args)
            let origin: String
            if let rawOrigin = request.options["origin"] {
                origin = try EmulationPresets.origin(from: rawOrigin)
            } else {
                do {
                    origin = try EmulationPresets.origin(from: tab.url)
                } catch {
                    throw Failure("no page origin to grant permissions to; pass --origin <url> or open a page first")
                }
            }
            _ = try await session.cdp.send("Browser.grantPermissions", [
                "permissions": cdpPermissions,
                "origin": origin,
            ])
            var seen: Set<String> = []
            let granted = request.args.compactMap { raw -> String? in
                let normalized = raw
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                    .replacingOccurrences(of: "_", with: "-")
                return seen.insert(normalized).inserted ? normalized : nil
            }
            return Response(ok: true, sections: [.result("granted \(granted.joined(separator: ", ")) for \(origin)")] + (await context(tab, in: workspace)))

        case "permissions reset":
            _ = try await session.cdp.send("Browser.resetPermissions")
            return Response(ok: true, sections: [.result("reset permissions for profile \(workspace.profileLabel)")] + (await context(tab, in: workspace)))

        default:
            throw Failure("unknown permissions command '\(request.command)'")
        }
    }

    private static func screenshotFormat(option: String?, out: String?) throws -> String {
        if let option {
            switch option.lowercased() {
            case "png": return "png"
            case "jpeg", "jpg": return "jpeg"
            default: throw Failure("--format for screenshot must be png or jpeg")
            }
        }
        if let out {
            let ext = URL(fileURLWithPath: out).pathExtension.lowercased()
            if ext == "jpg" || ext == "jpeg" { return "jpeg" }
        }
        return "png"
    }

    private static func pdfPaperSize(_ option: String?) throws -> (width: Double, height: Double) {
        switch (option ?? "Letter").lowercased() {
        case "letter": return (8.5, 11.0)
        case "a4": return (8.27, 11.69)
        case "legal": return (8.5, 14.0)
        default: throw Failure("--format for pdf must be A4, Letter, or Legal")
        }
    }

    static func managedOutputPath(folder: String, prefix: String, ext: String) throws -> String {
        try ManagedOutput.path(in: Autoweb.paths.root, folder: folder, prefix: prefix, ext: ext)
    }

    private static func imageDimensions(_ data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (w, h)
    }
}

/// What `viewport get` reads from the page.
private struct ShownViewport: Decodable {
    let width: Int
    let height: Int
    let dpr: Double
    let dark: Bool
}

private struct AnnotateReply: Decodable {
    let count: Int
}

private struct AnnotationBox: Decodable {
    let ref: String
    let x: Double
    let y: Double
    let width: Double
    let height: Double
}
