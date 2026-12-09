// Builds the app icon from Resources/AppIcon.icon, the Icon Composer document that is the only source.
//   Resources/Assets.car  the layered icon that macOS 26 and later show, with its dark, clear and tinted looks.
//   Resources/AppIcon.icns  the icon for macOS 15. Icon Composer renders the default look at full bleed, and this
//                           script puts it on Apple's grid: an 824-point tile with a drop shadow on a 1024 canvas.
// Run from the repository root after a change to Resources/AppIcon.icon: swift scripts/make-icon.swift
// It needs Xcode, for actool and for the ictool inside Icon Composer.
import AppKit
import Foundation

struct IconError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

@discardableResult
func run(_ tool: String, _ arguments: [String]) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do {
        try process.run()
    } catch {
        throw IconError("cannot run \(tool): \(error.localizedDescription)")
    }
    let outputData = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let output = String(decoding: outputData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    guard process.terminationStatus == 0 else {
        let detail = output.isEmpty ? "exit \(process.terminationStatus)" : "exit \(process.terminationStatus)\n\(output)"
        throw IconError("\(tool) failed (\(detail))")
    }
    return output
}

func bitmap(_ pixels: Int, draw: () -> Void) throws -> NSBitmapImageRep {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixels,
        pixelsHigh: pixels,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        throw IconError("could not allocate \(pixels)x\(pixels) bitmap")
    }
    rep.size = NSSize(width: 1024, height: 1024)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.imageInterpolation = .high
    draw()
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

func atomicReplace(from source: URL, to destination: URL) throws {
    let fm = FileManager.default
    let staged = destination
        .deletingLastPathComponent()
        .appendingPathComponent(".\(destination.lastPathComponent).tmp-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: staged) }
    try fm.copyItem(at: source, to: staged)
    _ = try fm.replaceItemAt(destination, withItemAt: staged)
}

func main() throws {
    let fm = FileManager.default
    let root = fm.currentDirectoryPath
    let document = root + "/Resources/AppIcon.icon"
    guard fm.fileExists(atPath: document) else {
        throw IconError("missing icon source at \(document); run from the repository root")
    }

    let work = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("autoweb-icon-\(UUID().uuidString)")
    try fm.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: work) }

    let developer = try run("/usr/bin/xcode-select", ["-p"])
    let ictool = URL(fileURLWithPath: developer)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Contents/Applications/Icon Composer.app/Contents/Executables/ictool").path
    guard fm.isExecutableFile(atPath: ictool) else {
        throw IconError("ictool not found at \(ictool); select a full Xcode installation with Icon Composer")
    }

    let flat = work.appendingPathComponent("flat.png")
    try run(ictool, [
        document, "--export-image", "--output-file", flat.path,
        "--platform", "macOS", "--rendition", "Default",
        "--width", "1024", "--height", "1024", "--scale", "1",
    ])
    guard let tile = NSImage(contentsOf: flat) else {
        throw IconError("ictool wrote no image at \(flat.path)")
    }

    // Drawn once at 1024 and scaled down. The shadow falls 10 points below the tile.
    let master = try bitmap(1024) {
        let shadow = NSShadow()
        shadow.shadowOffset = NSSize(width: 0, height: -10)
        shadow.shadowBlurRadius = 24
        shadow.shadowColor = NSColor(white: 0, alpha: 0.3)
        shadow.set()
        tile.draw(in: NSRect(x: 100, y: 100, width: 824, height: 824))
    }

    let iconset = work.appendingPathComponent("AppIcon.iconset")
    try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
    for size in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let rendered = try bitmap(size * scale) {
                master.draw(in: NSRect(x: 0, y: 0, width: 1024, height: 1024))
            }
            guard let png = rendered.representation(using: .png, properties: [:]) else {
                throw IconError("failed to encode PNG for \(size)x\(size)@\(scale)x")
            }
            let name = "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
            try png.write(to: iconset.appendingPathComponent(name))
        }
    }

    let builtIcns = work.appendingPathComponent("AppIcon.icns")
    try run("/usr/bin/iconutil", ["-c", "icns", iconset.path, "-o", builtIcns.path])
    try atomicReplace(from: builtIcns, to: URL(fileURLWithPath: root + "/Resources/AppIcon.icns"))
    print("wrote Resources/AppIcon.icns")

    // actool also writes an AppIcon.icns that stops at 256 pixels; the one above replaces it.
    let compiled = work.appendingPathComponent("compiled")
    try fm.createDirectory(at: compiled, withIntermediateDirectories: true)
    try run("/usr/bin/xcrun", [
        "actool", document, "--compile", compiled.path,
        "--platform", "macosx", "--target-device", "mac",
        "--minimum-deployment-target", "15.0", "--app-icon", "AppIcon",
        "--output-partial-info-plist", compiled.appendingPathComponent("partial.plist").path,
    ])
    let builtCar = compiled.appendingPathComponent("Assets.car")
    guard fm.fileExists(atPath: builtCar.path) else {
        throw IconError("actool wrote no Assets.car at \(builtCar.path)")
    }
    try atomicReplace(from: builtCar, to: URL(fileURLWithPath: root + "/Resources/Assets.car"))
    print("wrote Resources/Assets.car")
}

do {
    try main()
} catch {
    FileHandle.standardError.write(Data("make-icon: \(error)\n".utf8))
    exit(1)
}
