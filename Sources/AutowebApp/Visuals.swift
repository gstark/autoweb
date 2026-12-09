import AppKit
import AutowebCore
import Foundation
import ImageIO

struct ViewportEmulation {
    var width: Int?
    var height: Int?
    var device: String?
    var colorScheme: String?
}

/// `screenshot`, `pdf`, and `viewport` (`get`, `resize`/`set`, `emulate`). All run through CDP so they never
/// activate Autoweb or raise its window.
extension Browser {
    private static let iphoneUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    func screenshot(_ request: Request) async throws -> Response {
        let (workspace, tab) = try currentTab(request)
        let session = try tab.loadedSession()
        try await session.cdp.start()
        let options = request.options
        let target = request.args.first
        let fullPage = options["full-page"] != nil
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
        let clip: JSONObject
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
            clip = [
                "x": metrics.pageX + rect.origin.x,
                "y": metrics.pageY + rect.origin.y,
                "width": rect.width,
                "height": rect.height,
                "scale": scale,
            ]
        } else if fullPage {
            let metrics = try await session.cdp.layoutMetrics()
            beyondViewport = true
            clip = [
                "x": 0.0,
                "y": 0.0,
                "width": max(1.0, metrics.contentWidth),
                "height": max(1.0, metrics.contentHeight),
                "scale": scale,
            ]
        } else {
            let metrics = try await session.cdp.layoutMetrics()
            clip = [
                "x": metrics.pageX,
                "y": metrics.pageY,
                "width": max(1.0, metrics.clientWidth),
                "height": max(1.0, metrics.clientHeight),
                "scale": scale,
            ]
        }

        let data = try await session.cdp.captureScreenshot(format: format, quality: format == "jpeg" ? 85 : nil, clip: clip,
                                                           captureBeyondViewport: beyondViewport)
        try PrivateFile.write(data, toPath: outPath)

        let dims = Self.imageDimensions(data).map { "\($0.width)x\($0.height), " } ?? ""
        var sections: [Section] = [.result("saved \(outPath) (\(dims)\(data.count) bytes)")]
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
            guard request.options["color-scheme"] != nil || request.options["device"] != nil else {
                throw Failure("use: autoweb viewport emulate [--color-scheme dark|light|auto] [--device iphone|off]")
            }
            // Both options are checked before any change, so a bad one leaves the tab as it was.
            let device = try request.options["device"].map { raw -> String in
                let value = raw.lowercased()
                guard ["iphone", "off"].contains(value) else { throw Failure("--device must be iphone or off") }
                return value
            }
            let colorScheme = try request.options["color-scheme"].map { raw -> String in
                let value = raw.lowercased()
                guard ["dark", "light", "auto"].contains(value) else { throw Failure("--color-scheme must be dark, light, or auto") }
                return value
            }
            var actions: [String] = []
            if device == "iphone" {
                _ = try await session.cdp.send("Emulation.setDeviceMetricsOverride", [
                    "width": 390,
                    "height": 844,
                    "deviceScaleFactor": 3,
                    "mobile": true,
                ])
                _ = try await session.cdp.send("Emulation.setTouchEmulationEnabled", [
                    "enabled": true,
                    "maxTouchPoints": 5,
                ])
                _ = try await session.cdp.send("Emulation.setUserAgentOverride", [
                    "userAgent": Self.iphoneUserAgent,
                    "platform": "iPhone",
                ])
                session.emulation.device = "iphone"
                session.emulation.width = 390
                session.emulation.height = 844
                actions.append("device=iphone (390x844 @3x)")
            } else if device == "off" {
                _ = try await session.cdp.send("Emulation.clearDeviceMetricsOverride")
                _ = try await session.cdp.send("Emulation.setTouchEmulationEnabled", ["enabled": false])
                _ = try await session.cdp.send("Emulation.setUserAgentOverride", ["userAgent": ""])
                session.emulation.device = nil
                session.emulation.width = nil
                session.emulation.height = nil
                actions.append("device=off")
            }
            if let colorScheme {
                let features: [JSONObject] = colorScheme == "auto" ? [] : [["name": "prefers-color-scheme", "value": colorScheme]]
                _ = try await session.cdp.send("Emulation.setEmulatedMedia", ["features": features])
                session.emulation.colorScheme = colorScheme == "auto" ? nil : colorScheme
                actions.append("color-scheme=\(colorScheme)")
            }
            return Response(ok: true, sections: [.result("emulating " + actions.joined(separator: ", "))] + (await context(tab, in: workspace)))

        default:
            throw Failure("unknown viewport command '\(request.command)'")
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
