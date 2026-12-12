import CoreGraphics
import Foundation
import Testing
import AutowebCore

private let slot = 1.0 / 30

private func close(_ a: Double, _ b: Double, _ tolerance: Double = 1e-9) -> Bool { abs(a - b) <= tolerance }

@Test func videoTimelineFramesSitOnTheGridAndAlwaysIncrease() {
    var timeline = VideoTimeline()
    // Two frames in the same slot, one out of order, one far apart.
    let walls = [100.0, 100.001, 100.002, 99.0, 100.1, 100.5, 100.5]
    let times = walls.map { timeline.addFrame(at: $0) }
    #expect(times == timeline.frameTimes)
    #expect(times.first == 0)
    for (a, b) in zip(times, times.dropFirst()) { #expect(b > a) }
    for t in times { #expect(close((t * 30).rounded(), t * 30)) }
    // 100.1 rounds to slot 3, which the clamped 99.0 frame already took.
    #expect(close(times[4], 4 * slot))
    #expect(close(times[5], 15 * slot))
    #expect(close(times[6], 16 * slot))
    #expect(close(timeline.duration, 17 * slot))
}

@Test func videoTimelineKeepsShortGapsWhole() {
    var timeline = VideoTimeline()
    timeline.addFrame(at: 10)
    let t = timeline.addFrame(at: 11.1)
    #expect(close(t, 33 * slot))
    #expect(close(timeline.videoTime(forWall: 10.5), 0.5))
}

@Test func videoTimelineCutsLongIdleGaps() {
    var timeline = VideoTimeline()
    timeline.addFrame(at: 0)
    let afterWait = timeline.addFrame(at: 30)
    #expect(close(afterWait, 12 * slot))
    let next = timeline.addFrame(at: 30.5)
    #expect(close(next, 27 * slot))
    // The first and last 0.2 s of the gap play at real speed; the middle is skipped.
    #expect(close(timeline.videoTime(forWall: 0.1), 0.1))
    #expect(close(timeline.videoTime(forWall: 15), 0.2))
    #expect(close(timeline.videoTime(forWall: 29.9), 0.3))
    #expect(close(timeline.videoTime(forWall: 30.25), 0.65))
}

@Test func videoTimelineHonorsCustomIdleSettings() {
    var timeline = VideoTimeline(maxIdleSeconds: 3, keptIdleSeconds: 1)
    timeline.addFrame(at: 0)
    #expect(close(timeline.addFrame(at: 2.9), 87 * slot))
    #expect(close(timeline.addFrame(at: 60), 117 * slot))
}

@Test func videoTimelineWallToVideoIsMonotonic() {
    var timeline = VideoTimeline()
    for wall in [0.0, 0.2, 5, 5.1, 9, 20, 20.03] { timeline.addFrame(at: wall) }
    timeline.add(VideoCursorEvent(time: 7, x: 1, y: 1, kind: .move))
    var previous = -1.0
    for step in 0...2600 {
        let t = timeline.videoTime(forWall: -1 + Double(step) * 0.01)
        #expect(t >= previous)
        previous = t
    }
    #expect(timeline.videoTime(forWall: -5) == 0)
}

@Test func videoTimelineEventsCountAsActivity() {
    var timeline = VideoTimeline()
    timeline.addFrame(at: 0)
    timeline.add(VideoCursorEvent(time: 1, x: 0, y: 0, kind: .move))
    timeline.add(VideoCursorEvent(time: 2, x: 0, y: 0, kind: .move))
    // No gap longer than 1.2 s, so nothing is cut.
    #expect(close(timeline.addFrame(at: 3), 3))
    #expect(timeline.events.map(\.time) == [1, 2])
}

@Test func videoOverlaysCanBeHiddenIndependently() {
    let move = VideoCursorEvent(time: 0.5, x: 10, y: 20, kind: .move)
    let click = VideoCursorEvent(time: 1, x: 20, y: 30, kind: .down)
    var ringsOnly = VideoTimeline(showCursor: false)
    ringsOnly.add(move)
    ringsOnly.add(click)
    #expect(ringsOnly.events.map(\.kind) == [.down])
    #expect(ringsOnly.cursor(at: 0.1) == nil)
    #expect(ringsOnly.rings(at: 0.1).first?.center == click.point)

    var cursorOnly = VideoTimeline(showClicks: false)
    cursorOnly.add(move)
    cursorOnly.add(click)
    #expect(cursorOnly.events.map(\.kind) == [.move, .down])
    #expect(cursorOnly.cursor(at: 0.6) == click.point)
    #expect(cursorOnly.rings(at: 0.6).isEmpty)

    var hidden = VideoTimeline(showCursor: false, showClicks: false)
    hidden.addFrame(at: 0)
    hidden.add(move)
    hidden.add(click)
    #expect(hidden.events.isEmpty)
    #expect(close(hidden.addFrame(at: 2), hidden.keptIdleSeconds))
}

@Test func videoResumeDropsOldOverlaysAndKeepsFrameTiming() {
    var timeline = VideoTimeline()
    var clock = ActiveClock(uptime: 10)
    timeline.addFrame(at: clock.elapsed(at: 10))
    timeline.add(VideoCursorEvent(time: clock.elapsed(at: 10.1), x: 10, y: 15, kind: .down))
    clock.pause(at: 10.2)
    clock.resume(at: 80)
    timeline.clearPointerEvents()
    let frame = timeline.addFrame(at: clock.elapsed(at: 80.1))
    #expect(close(frame, 0.3))
    #expect(timeline.cursor(at: frame) == nil)
    #expect(timeline.rings(at: frame).isEmpty)
}

@Test func videoTimelineInterpolatesTheCursor() {
    var timeline = VideoTimeline()
    timeline.addFrame(at: 0)
    #expect(timeline.cursor(at: 0) == nil)
    timeline.add(VideoCursorEvent(time: 0.5, x: 0, y: 0, kind: .move))
    timeline.add(VideoCursorEvent(time: 1, x: 100, y: 50, kind: .move))
    timeline.add(VideoCursorEvent(time: 1, x: 100, y: 50, kind: .click))
    #expect(timeline.cursor(at: 0.25) == nil)
    #expect(timeline.cursor(at: 0.5) == CGPoint(x: 0, y: 0))
    #expect(timeline.cursor(at: 0.75) == CGPoint(x: 50, y: 25))
    #expect(timeline.cursor(at: 1) == CGPoint(x: 100, y: 50))
    #expect(timeline.cursor(at: 9) == CGPoint(x: 100, y: 50))
}

@Test func videoTimelineClickRingsGrowAndFade() {
    var timeline = VideoTimeline()
    timeline.addFrame(at: 0)
    timeline.add(VideoCursorEvent(time: 1, x: 40, y: 30, kind: .click))
    timeline.add(VideoCursorEvent(time: 1.05, x: 40, y: 30, kind: .up))
    #expect(timeline.rings(at: 0.99).isEmpty)
    let start = timeline.rings(at: 1)
    #expect(start.count == 1)
    #expect(start.first?.radius == 0)
    #expect(start.first?.alpha == 1)
    let mid = timeline.rings(at: 1.225)
    #expect(mid.count == 1)
    #expect(close(mid[0].progress, 0.5))
    #expect(close(mid[0].radius, 12))
    #expect(close(mid[0].alpha, 0.5))
    #expect(mid[0].center == CGPoint(x: 40, y: 30))
    var last = 2.0
    for step in 0..<45 {
        let alpha = timeline.rings(at: 1 + Double(step) * 0.01).first?.alpha ?? 0
        #expect(alpha < last)
        last = alpha
    }
    #expect(timeline.rings(at: 1.46).isEmpty)
}

@Test func videoTimelineRingsUseVideoTimeAcrossACut() {
    var timeline = VideoTimeline()
    timeline.addFrame(at: 0)
    timeline.add(VideoCursorEvent(time: 0.1, x: 5, y: 5, kind: .down))
    timeline.add(VideoCursorEvent(time: 60, x: 9, y: 9, kind: .down))
    // The second ring starts 0.4 s of video after the first, so both show for a moment.
    #expect(timeline.events.map(\.time) == [0.1, 0.5])
    #expect(timeline.rings(at: 0.52).map(\.center) == [CGPoint(x: 5, y: 5), CGPoint(x: 9, y: 9)])
    #expect(timeline.rings(at: 0.6).map(\.center) == [CGPoint(x: 9, y: 9)])
}

@Test func videoTimelineRingsBinarySearchMatchesExactWindowInLargeStream() {
    var timeline = VideoTimeline(maxIdleSeconds: 100, keptIdleSeconds: 100, ringSeconds: 0.5, ringRadius: 20)
    timeline.addFrame(at: 0)
    // Populate thousands of move events with clicks at t = 10.0, 10.2, 10.5.
    for i in 1...2000 {
        let t = Double(i) * 0.01
        let kind: VideoCursorEvent.Kind = (i == 1000 || i == 1020 || i == 1050) ? .click : .move
        timeline.add(VideoCursorEvent(time: t, x: Double(i), y: 0, kind: kind))
    }
    #expect(timeline.rings(at: 9.99).isEmpty)
    #expect(timeline.rings(at: 10.0).map(\.center) == [CGPoint(x: 1000, y: 0)])
    #expect(timeline.rings(at: 10.25).map(\.center) == [CGPoint(x: 1000, y: 0), CGPoint(x: 1020, y: 0)])
    // At t = 10.5, the t = 10.0 click has age == ringSeconds (0.5) so it has expired; 10.2 and 10.5 are active.
    #expect(timeline.rings(at: 10.5).map(\.center) == [CGPoint(x: 1020, y: 0), CGPoint(x: 1050, y: 0)])
    #expect(timeline.rings(at: 11.0).isEmpty)
}

// MARK: - Overlay

private struct Bitmap {
    let width: Int, height: Int
    let context: CGContext

    init(width: Int = 120, height: Int = 90) {
        self.width = width
        self.height = height
        context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    }

    var size: CGSize { CGSize(width: width, height: height) }

    /// RGBA at a pixel counted from the top left; bitmap rows start at the top.
    func pixel(_ x: Int, _ y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
        let i = y * context.bytesPerRow + x * 4
        return (bytes[i], bytes[i + 1], bytes[i + 2], bytes[i + 3])
    }

    func opaqueCount(in rect: CGRect? = nil) -> Int {
        let area = rect ?? CGRect(x: 0, y: 0, width: width, height: height)
        var count = 0
        for y in Int(area.minY)..<Int(area.maxY) { for x in Int(area.minX)..<Int(area.maxX) where pixel(x, y).a > 0 { count += 1 } }
        return count
    }
}

@Test func videoOverlayDrawsNothingWithoutCursorOrRings() {
    let bitmap = Bitmap()
    VideoOverlay.draw(into: bitmap.context, size: bitmap.size, cursor: nil, rings: [])
    #expect(bitmap.opaqueCount() == 0)
}

@Test func videoOverlayDrawsTheArrowBelowAndRightOfItsTip() {
    let bitmap = Bitmap()
    VideoOverlay.draw(into: bitmap.context, size: bitmap.size, cursor: CGPoint(x: 20, y: 10), rings: [])
    #expect(bitmap.opaqueCount(in: CGRect(x: 20, y: 10, width: 18, height: 26)) > 100)
    // Top-left origin: nothing far above or left of the tip, apart from a little shadow blur.
    #expect(bitmap.opaqueCount(in: CGRect(x: 0, y: 0, width: 120, height: 6)) == 0)
    #expect(bitmap.opaqueCount(in: CGRect(x: 0, y: 0, width: 14, height: 90)) == 0)
    #expect(bitmap.opaqueCount(in: CGRect(x: 60, y: 50, width: 60, height: 40)) == 0)
    // A dark body inside a light rim.
    let body = bitmap.pixel(23, 20)
    #expect(body.a == 255)
    #expect(body.r < 40)
    let rim = bitmap.pixel(20, 18)
    #expect(rim.a > 0)
    #expect(rim.r > 120)
}

@Test func videoOverlayDrawsABlueRingAroundTheClick() {
    let bitmap = Bitmap()
    let ring = ActiveClickRing(center: CGPoint(x: 60, y: 45), radius: 20, alpha: 1, progress: 0.5)
    VideoOverlay.draw(into: bitmap.context, size: bitmap.size, cursor: nil, rings: [ring])
    let center = bitmap.pixel(60, 45)
    #expect(center.a > 0)
    #expect(center.b > center.r)
    let edge = bitmap.pixel(80, 45)
    #expect(edge.a > center.a)
    #expect(bitmap.pixel(5, 5).a == 0)
    #expect(bitmap.pixel(60, 70).a == 0)
}

@Test func videoOverlayRingFadesWithAlpha() {
    func centerAlpha(_ alpha: Double) -> UInt8 {
        let bitmap = Bitmap()
        let ring = ActiveClickRing(center: CGPoint(x: 60, y: 45), radius: 20, alpha: alpha, progress: 1 - alpha)
        VideoOverlay.draw(into: bitmap.context, size: bitmap.size, cursor: nil, rings: [ring])
        return bitmap.pixel(60, 45).a
    }
    #expect(centerAlpha(1) > centerAlpha(0.5))
    #expect(centerAlpha(0.5) > centerAlpha(0.1))
    #expect(centerAlpha(0) == 0)
}

@Test func videoOverlayDrawsTimelineState() {
    var timeline = VideoTimeline()
    timeline.addFrame(at: 0)
    timeline.add(VideoCursorEvent(time: 0.1, x: 50, y: 40, kind: .click))
    let bitmap = Bitmap()
    let t = 0.3
    VideoOverlay.draw(into: bitmap.context, size: bitmap.size, cursor: timeline.cursor(at: t), rings: timeline.rings(at: t))
    #expect(bitmap.opaqueCount(in: CGRect(x: 50, y: 40, width: 18, height: 26)) > 100)
    // The ring reaches left of the arrow tip, where the arrow never draws.
    #expect(bitmap.opaqueCount(in: CGRect(x: 35, y: 30, width: 10, height: 20)) > 0)
}
