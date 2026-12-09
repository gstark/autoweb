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
        var params: JSONObject = ["format": format, "fromSurface": true]
        if format == "jpeg" { params["quality"] = 85 }

        if let target {
            let located = try await present(tab, target, request)
            _ = try? await pageScript(tab, PageScripts.revealBody, ["target": located.ref], in: located.frame)
            let updated = try await inspect(tab, target)
            let rect = updated.clickRect
            guard rect.width > 0, rect.height > 0 else {
                throw Failure("\(target) has zero size and cannot be screenshotted")
            }
            let metrics = try await layoutMetrics(tab)
            params["captureBeyondViewport"] = true
            params["clip"] = [
                "x": metrics.pageX + rect.origin.x,
                "y": metrics.pageY + rect.origin.y,
                "width": rect.width,
                "height": rect.height,
                "scale": scale,
            ]
        } else if fullPage {
            let metrics = try await layoutMetrics(tab)
            params["captureBeyondViewport"] = true
            params["clip"] = [
                "x": 0.0,
                "y": 0.0,
                "width": max(1.0, metrics.contentWidth),
                "height": max(1.0, metrics.contentHeight),
                "scale": scale,
            ]
        } else {
            let metrics = try await layoutMetrics(tab)
            params["clip"] = [
                "x": metrics.pageX,
                "y": metrics.pageY,
                "width": max(1.0, metrics.clientWidth),
                "height": max(1.0, metrics.clientHeight),
                "scale": scale,
            ]
        }

        let reply = try await session.cdp.send("Page.captureScreenshot", params, timeout: .seconds(30))
        guard let encoded = reply["data"] as? String, let data = Data(base64Encoded: encoded) else {
            throw Failure("Page.captureScreenshot returned no image data")
        }
        try PrivateFile.write(data, toPath: outPath)

        let dims = Self.imageDimensions(data).map { "\($0.width)x\($0.height), " } ?? ""
        return Response(ok: true, sections: [.result("saved \(outPath) (\(dims)\(data.count) bytes)")] + (await context(tab, in: workspace)))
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
            let metrics = try await layoutMetrics(tab)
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
        return Response(ok: true, sections: [.result("saved \(outPath) (\(data.count) bytes)")] + (await context(tab, in: workspace)))
    }

    func viewport(_ request: Request) async throws -> Response {
        let (workspace, tab) = try currentTab(request)
        let session = try tab.loadedSession()
        try await session.cdp.start()

        switch request.command {
        case "viewport get":
            let json = try await session.cdp.evaluate(
                "JSON.stringify({ width: window.innerWidth, height: window.innerHeight, dpr: window.devicePixelRatio, dark: window.matchMedia('(prefers-color-scheme: dark)').matches })"
            )
            let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? JSONObject) ?? [:]
            let width = (obj["width"] as? NSNumber)?.intValue ?? 0
            let height = (obj["height"] as? NSNumber)?.intValue ?? 0
            let dpr = (obj["dpr"] as? NSNumber)?.doubleValue ?? 1
            let isDark = (obj["dark"] as? Bool) == true
            var lines = [
                "- Width: \(width)",
                "- Height: \(height)",
                "- Scale: \(Self.number(dpr))",
                "- Color scheme: \(session.emulation.colorScheme ?? (isDark ? "dark (auto)" : "light (auto)"))",
            ]
            if let device = session.emulation.device {
                lines.append("- Device: \(device)")
            }
            return Response(ok: true, sections: [Section("Viewport", lines.joined(separator: "\n"), format: .fields)] + (await context(tab, in: workspace)))

        case "viewport resize", "viewport set":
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
            let colorScheme = request.options["color-scheme"]
            let device = request.options["device"]
            guard colorScheme != nil || device != nil else {
                throw Failure("use: autoweb viewport emulate [--color-scheme dark|light|auto] [--device iphone|off]")
            }
            var actions: [String] = []
            if let device {
                switch device.lowercased() {
                case "iphone":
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
                case "off":
                    _ = try await session.cdp.send("Emulation.clearDeviceMetricsOverride")
                    _ = try await session.cdp.send("Emulation.setTouchEmulationEnabled", ["enabled": false])
                    _ = try await session.cdp.send("Emulation.setUserAgentOverride", ["userAgent": ""])
                    session.emulation.device = nil
                    session.emulation.width = nil
                    session.emulation.height = nil
                    actions.append("device=off")
                default:
                    throw Failure("--device must be iphone or off")
                }
            }
            if let colorScheme {
                switch colorScheme.lowercased() {
                case "dark", "light":
                    let value = colorScheme.lowercased()
                    _ = try await session.cdp.send("Emulation.setEmulatedMedia", [
                        "features": [["name": "prefers-color-scheme", "value": value]],
                    ])
                    session.emulation.colorScheme = value
                    actions.append("color-scheme=\(value)")
                case "auto":
                    _ = try await session.cdp.send("Emulation.setEmulatedMedia", ["features": [JSONObject]()])
                    session.emulation.colorScheme = nil
                    actions.append("color-scheme=auto")
                default:
                    throw Failure("--color-scheme must be dark, light, or auto")
                }
            }
            return Response(ok: true, sections: [.result("emulating " + actions.joined(separator: ", "))] + (await context(tab, in: workspace)))

        default:
            throw Failure("unknown viewport command '\(request.command)'")
        }
    }

    private struct LayoutMetrics {
        let pageX: Double
        let pageY: Double
        let clientWidth: Double
        let clientHeight: Double
        let contentWidth: Double
        let contentHeight: Double
    }

    private func layoutMetrics(_ tab: Tab) async throws -> LayoutMetrics {
        let session = try tab.loadedSession()
        let reply = try await session.cdp.send("Page.getLayoutMetrics")
        let viewport = (reply["cssVisualViewport"] as? JSONObject) ?? (reply["visualViewport"] as? JSONObject) ?? [:]
        let content = (reply["cssContentSize"] as? JSONObject) ?? (reply["contentSize"] as? JSONObject) ?? [:]
        return LayoutMetrics(
            pageX: (viewport["pageX"] as? NSNumber)?.doubleValue ?? 0,
            pageY: (viewport["pageY"] as? NSNumber)?.doubleValue ?? 0,
            clientWidth: (viewport["clientWidth"] as? NSNumber)?.doubleValue ?? 1280,
            clientHeight: (viewport["clientHeight"] as? NSNumber)?.doubleValue ?? 800,
            contentWidth: (content["width"] as? NSNumber)?.doubleValue ?? 1280,
            contentHeight: (content["height"] as? NSNumber)?.doubleValue ?? 800
        )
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

    private static func managedOutputPath(folder: String, prefix: String, ext: String) throws -> String {
        let dir = Autoweb.paths.root.appendingPathComponent(folder)
        try PrivateFile.createDirectory(dir)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let stamp = formatter.string(from: Date())
        return dir.appendingPathComponent("\(prefix)-\(stamp).\(ext)").path
    }

    private static func imageDimensions(_ data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (w, h)
    }
}
