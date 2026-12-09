import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import AutowebCore

/// An RGBA pixel for building test images.
private struct RGBA: Equatable {
    var r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255
    static let white = RGBA(r: 255, g: 255, b: 255)
    static let blue = RGBA(r: 0, g: 0, b: 255)
}

/// Encodes a width x height image as PNG; `pixel` gives each pixel's color.
private func png(_ width: Int, _ height: Int, _ pixel: (Int, Int) -> RGBA) -> Data {
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let p = pixel(x, y), i = (y * width + x) * 4
            (bytes[i], bytes[i + 1], bytes[i + 2], bytes[i + 3]) = (p.r, p.g, p.b, p.a)
        }
    }
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let provider = CGDataProvider(data: Data(bytes) as CFData)!
    let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
                        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider, decode: nil,
                        shouldInterpolate: false, intent: .defaultIntent)!
    let out = NSMutableData()
    let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    #expect(CGImageDestinationFinalize(dest))
    return out as Data
}

/// Decodes a PNG to (width, height, pixel reader).
private func decode(_ data: Data) -> (width: Int, height: Int, at: (Int, Int) -> RGBA)? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
    let (w, h) = (image.width, image.height)
    var bytes = [UInt8](repeating: 0, count: w * h * 4)
    let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
        guard let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    guard drawn else { return nil }
    let copy = bytes
    return (w, h, { x, y in
        let i = (y * w + x) * 4
        return RGBA(r: copy[i], g: copy[i + 1], b: copy[i + 2], a: copy[i + 3])
    })
}

@Test func imageDiffIdenticalImagesReportZero() throws {
    let image = png(10, 8) { x, y in RGBA(r: UInt8(x * 20), g: UInt8(y * 30), b: 128) }
    let result = try ImageDiff.compare(baseline: image, current: image)
    #expect(result.totalPixels == 80)
    #expect(result.changedPixels == 0)
    #expect(result.changedPercent == 0)
    #expect(result.baselineSize == ImageDiffResult.Size(width: 10, height: 8))
    #expect(result.currentSize == ImageDiffResult.Size(width: 10, height: 8))
    #expect(!result.sizeMismatch)
    #expect(result.diffPNG == nil)
}

@Test func imageDiffCountsOneChangedRegion() throws {
    let baseline = png(10, 10) { _, _ in .white }
    // A 3x2 blue block at (2, 4).
    let current = png(10, 10) { x, y in (2..<5).contains(x) && (4..<6).contains(y) ? .blue : .white }
    let result = try ImageDiff.compare(baseline: baseline, current: current)
    #expect(result.totalPixels == 100)
    #expect(result.changedPixels == 6)
    #expect(result.changedPercent == 6.0)
    #expect(!result.sizeMismatch)
}

@Test func imageDiffIgnoresChangesWithinTolerance() throws {
    let baseline = png(4, 4) { _, _ in RGBA(r: 100, g: 100, b: 100) }
    let nudged = png(4, 4) { x, _ in x == 0 ? RGBA(r: 104, g: 96, b: 100) : RGBA(r: 100, g: 100, b: 100) }
    let past = png(4, 4) { x, _ in x == 0 ? RGBA(r: 105, g: 100, b: 100) : RGBA(r: 100, g: 100, b: 100) }

    #expect(ImageDiff.defaultTolerance == 4)
    #expect(try ImageDiff.compare(baseline: baseline, current: nudged).changedPixels == 0)
    #expect(try ImageDiff.compare(baseline: baseline, current: past).changedPixels == 4)
    #expect(try ImageDiff.compare(baseline: baseline, current: nudged, tolerance: 0).changedPixels == 4)
    #expect(try ImageDiff.compare(baseline: baseline, current: past, tolerance: 10).changedPixels == 0)
}

@Test func imageDiffCountsAlphaChanges() throws {
    let opaque = png(2, 2) { _, _ in RGBA(r: 0, g: 0, b: 0, a: 255) }
    let clear = png(2, 2) { x, y in x == 0 && y == 0 ? RGBA(r: 0, g: 0, b: 0, a: 0) : RGBA(r: 0, g: 0, b: 0, a: 255) }
    #expect(try ImageDiff.compare(baseline: opaque, current: clear).changedPixels == 1)
}

@Test func imageDiffCountsPixelsOutsideTheSmallerImageAsChanged() throws {
    let baseline = png(10, 10) { _, _ in .white }
    let current = png(12, 10) { _, _ in .white }
    let result = try ImageDiff.compare(baseline: baseline, current: current)
    #expect(result.sizeMismatch)
    #expect(result.baselineSize == ImageDiffResult.Size(width: 10, height: 10))
    #expect(result.currentSize == ImageDiffResult.Size(width: 12, height: 10))
    #expect(result.totalPixels == 120)
    #expect(result.changedPixels == 20)
    #expect(abs(result.changedPercent - 100.0 * 20 / 120) < 1e-9)

    // Both axes differ: 8x12 against 10x10 compares over 10x12; only the 8x10 overlap can match.
    let tall = png(8, 12) { _, _ in .white }
    let both = try ImageDiff.compare(baseline: baseline, current: tall)
    #expect(both.totalPixels == 120)
    #expect(both.changedPixels == 120 - 80)
}

@Test func imageDiffRejectsDataThatIsNotAnImage() {
    let image = png(2, 2) { _, _ in .white }
    #expect(throws: Failure.self) { try ImageDiff.compare(baseline: Data("not an image".utf8), current: image) }
    #expect(throws: Failure.self) { try ImageDiff.compare(baseline: image, current: Data()) }
}

@Test func imageDiffRendersHighlightedDiffPNG() throws {
    let baseline = png(6, 4) { _, _ in .white }
    let current = png(6, 4) { x, y in x == 1 && y == 2 ? .blue : RGBA(r: 0, g: 0, b: 0) }
    let result = try ImageDiff.compare(baseline: baseline, current: current, renderDiff: true)
    let diffData = try #require(result.diffPNG)
    #expect(diffData.starts(with: [0x89, 0x50, 0x4E, 0x47]))
    let diff = try #require(decode(diffData))
    #expect(diff.width == 6 && diff.height == 4)

    // Every pixel changed (black vs white), so every pixel is the highlight color.
    #expect(diff.at(0, 0) == ImageDiff.highlight)
    #expect(diff.at(1, 2) == ImageDiff.highlight)

    // Unchanged pixels show the current image dimmed toward white, not the highlight.
    let same = try ImageDiff.compare(baseline: current, current: current, renderDiff: true)
    let sameData = try #require(same.diffPNG)
    let dimmed = try #require(decode(sameData))
    let black = dimmed.at(0, 0)
    #expect(black != ImageDiff.highlight)
    #expect(black.r == black.g && black.g == black.b && black.r > 150 && black.a == 255)
    let blue = dimmed.at(1, 2)
    #expect(blue.b > blue.r && blue.r > 150)
}

@Test func imageDiffRendersSizeMismatchOnTheLargerCanvas() throws {
    let baseline = png(4, 4) { _, _ in .white }
    let current = png(2, 3) { _, _ in .white }
    let result = try ImageDiff.compare(baseline: baseline, current: current, renderDiff: true)
    let diffData = try #require(result.diffPNG)
    let diff = try #require(decode(diffData))
    #expect(diff.width == 4 && diff.height == 4)
    #expect(diff.at(3, 3) == ImageDiff.highlight)
    #expect(diff.at(0, 0) != ImageDiff.highlight)
}

/// Lets the tests compare a decoded pixel with the public highlight color.
private func == (lhs: RGBA, rhs: (r: UInt8, g: UInt8, b: UInt8)) -> Bool {
    lhs.r == rhs.r && lhs.g == rhs.g && lhs.b == rhs.b && lhs.a == 255
}

private func != (lhs: RGBA, rhs: (r: UInt8, g: UInt8, b: UInt8)) -> Bool { !(lhs == rhs) }

@Test func screenshotBaselineOptionsBecomeAbsolutePaths() throws {
    guard case .run(let invocation) = try CLIParser.parse(["screenshot", "--baseline", "base.png", "--diff-out", "/tmp/d.png"]) else {
        Issue.record("expected a run")
        return
    }
    let cwd = FileManager.default.currentDirectoryPath
    #expect(invocation.options["baseline"] == URL(fileURLWithPath: cwd).appendingPathComponent("base.png").standardizedFileURL.path)
    #expect(invocation.options["diff-out"] == "/tmp/d.png")
}

@Test func baselineOptionsBelongOnlyToScreenshot() {
    #expect(throws: Failure.self) { try CLIParser.parse(["snapshot", "--baseline", "a.png"]) }
    #expect(throws: Failure.self) { try CLIParser.parse(["pdf", "--diff-out", "a.png"]) }
}
