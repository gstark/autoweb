import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// What `screenshot --baseline` reports: how many pixels changed, and optionally a picture of where.
public struct ImageDiffResult: Sendable, Equatable {
    public struct Size: Sendable, Equatable, CustomStringConvertible {
        public let width: Int
        public let height: Int
        public init(width: Int, height: Int) { (self.width, self.height) = (width, height) }
        public var description: String { "\(width)x\(height)" }
    }

    /// Pixels in the compared area: the larger width by the larger height.
    public let totalPixels: Int
    public let changedPixels: Int
    /// 0 to 100.
    public let changedPercent: Double
    public let baselineSize: Size
    public let currentSize: Size
    public let sizeMismatch: Bool
    /// The current image dimmed, with each changed pixel in `ImageDiff.highlight`. Nil unless requested.
    public let diffPNG: Data?
}

/// Compares two PNG or JPEG images pixel by pixel in 8-bit sRGB.
public enum ImageDiff {
    /// The largest per-channel difference (out of 255) that still counts as the same pixel. It hides anti-aliasing and
    /// JPEG noise.
    public static let defaultTolerance = 4
    /// The color of a changed pixel in the diff image (#ff2d55).
    public static let highlight: (r: UInt8, g: UInt8, b: UInt8) = (255, 45, 85)
    /// How much of the current image shows under the white wash in the diff image.
    static let dimStrength = 0.3

    /// Compares over the larger width and the larger height. A pixel that only one image has counts as changed.
    public static func compare(baseline: Data, current: Data, tolerance: Int = defaultTolerance,
                               renderDiff: Bool = false) throws -> ImageDiffResult {
        let old = try Bitmap(baseline, label: "baseline")
        let new = try Bitmap(current, label: "current")
        let width = max(old.width, new.width), height = max(old.height, new.height)
        var changed = renderDiff ? [Bool](repeating: false, count: width * height) : []
        var count = 0
        for y in 0..<height {
            for x in 0..<width {
                guard let a = old.offset(x, y), let b = new.offset(x, y) else {
                    count += 1
                    if renderDiff { changed[y * width + x] = true }
                    continue
                }
                var delta = 0
                for c in 0..<4 { delta = max(delta, abs(Int(old.bytes[a + c]) - Int(new.bytes[b + c]))) }
                if delta > tolerance {
                    count += 1
                    if renderDiff { changed[y * width + x] = true }
                }
            }
        }
        let total = width * height
        return ImageDiffResult(
            totalPixels: total,
            changedPixels: count,
            changedPercent: Double(count) * 100 / Double(total),
            baselineSize: .init(width: old.width, height: old.height),
            currentSize: .init(width: new.width, height: new.height),
            sizeMismatch: old.width != new.width || old.height != new.height,
            diffPNG: renderDiff ? try render(new, changed: changed, width: width, height: height) : nil
        )
    }

    /// The current image washed toward white, changed pixels in the highlight color, on a white canvas.
    private static func render(_ current: Bitmap, changed: [Bool], width: Int, height: Int) throws -> Data {
        var out = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                if changed[y * width + x] {
                    (out[i], out[i + 1], out[i + 2]) = (highlight.r, highlight.g, highlight.b)
                } else if let s = current.offset(x, y) {
                    for c in 0..<3 {
                        out[i + c] = UInt8((Double(current.bytes[s + c]) * dimStrength + 255 * (1 - dimStrength)).rounded())
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(out) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                  space: Bitmap.colorSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw Failure("could not build the diff image")
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw Failure("could not encode the diff image")
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw Failure("could not encode the diff image") }
        return data as Data
    }
}

/// An image decoded to premultiplied 8-bit RGBA in sRGB, so a PNG and a JPEG of the same picture compare equal.
private struct Bitmap {
    static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    let width: Int
    let height: Int
    let bytes: [UInt8]

    init(_ data: Data, label: String) throws {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw Failure("the \(label) image is not a PNG or JPEG that can be read")
        }
        let (w, h) = (image.width, image.height)
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: Self.colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return false
            }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { throw Failure("could not decode the \(label) image") }
        (self.width, self.height, self.bytes) = (w, h, bytes)
    }

    /// The byte offset of pixel (x, y), or nil when it lies outside the image.
    func offset(_ x: Int, _ y: Int) -> Int? {
        x < width && y < height ? (y * width + x) * 4 : nil
    }
}
