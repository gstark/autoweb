// Builds the app icon from Resources/AppIcon.icon, the Icon Composer document that is the only source.
//   Resources/Assets.car  the layered icon that macOS 26 and later show, with its dark, clear and tinted looks.
//   Resources/AppIcon.icns  the icon for macOS 15. Icon Composer renders the default look at full bleed, and this
//                           script puts it on Apple's grid: an 824-point tile with a drop shadow on a 1024 canvas.
// Run from the repository root after a change to Resources/AppIcon.icon: swift scripts/make-icon.swift
// It needs Xcode, for actool and for the ictool inside Icon Composer.
import AppKit

let root = FileManager.default.currentDirectoryPath
let document = root + "/Resources/AppIcon.icon"
let work = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("autoweb-icon")
try? FileManager.default.removeItem(at: work)
try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

func run(_ tool: String, _ arguments: [String]) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    do { try process.run() } catch { fatalError("make-icon: cannot run \(tool): \(error)") }
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { fatalError("make-icon: \(tool) failed") }
}

let xcode = URL(fileURLWithPath: "/usr/bin/xcode-select")
let developer: String = {
    let process = Process(), pipe = Pipe()
    process.executableURL = xcode
    process.arguments = ["-p"]
    process.standardOutput = pipe
    try! process.run()
    process.waitUntilExit()
    return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}()
let ictool = URL(fileURLWithPath: developer).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Contents/Applications/Icon Composer.app/Contents/Executables/ictool").path

let flat = work.appendingPathComponent("flat.png")
run(ictool, [document, "--export-image", "--output-file", flat.path, "--platform", "macOS", "--rendition", "Default",
             "--width", "1024", "--height", "1024", "--scale", "1"])
guard let tile = NSImage(contentsOf: flat) else { fatalError("make-icon: ictool wrote no image") }

func bitmap(_ pixels: Int, draw: () -> Void) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: 1024, height: 1024)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.imageInterpolation = .high
    draw()
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

// Drawn once at 1024 and scaled down. The shadow falls 10 points below the tile.
let master = bitmap(1024) {
    let shadow = NSShadow()
    shadow.shadowOffset = NSSize(width: 0, height: -10)
    shadow.shadowBlurRadius = 24
    shadow.shadowColor = NSColor(white: 0, alpha: 0.3)
    shadow.set()
    tile.draw(in: NSRect(x: 100, y: 100, width: 824, height: 824))
}

let iconset = work.appendingPathComponent("AppIcon.iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let png = bitmap(size * scale) { master.draw(in: NSRect(x: 0, y: 0, width: 1024, height: 1024)) }
            .representation(using: .png, properties: [:])!
        try png.write(to: iconset.appendingPathComponent("icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"))
    }
}
run("/usr/bin/iconutil", ["-c", "icns", iconset.path, "-o", root + "/Resources/AppIcon.icns"])
print("wrote Resources/AppIcon.icns")

// actool also writes an AppIcon.icns that stops at 256 pixels; the one above replaces it.
let compiled = work.appendingPathComponent("compiled")
try FileManager.default.createDirectory(at: compiled, withIntermediateDirectories: true)
run("/usr/bin/xcrun", ["actool", document, "--compile", compiled.path, "--platform", "macosx", "--target-device", "mac",
                       "--minimum-deployment-target", "15.0", "--app-icon", "AppIcon",
                       "--output-partial-info-plist", compiled.appendingPathComponent("partial.plist").path])
try? FileManager.default.removeItem(atPath: root + "/Resources/Assets.car")
try FileManager.default.copyItem(at: compiled.appendingPathComponent("Assets.car"), to: URL(fileURLWithPath: root + "/Resources/Assets.car"))
print("wrote Resources/Assets.car")
