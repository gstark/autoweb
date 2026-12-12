import CoreGraphics
import Foundation

/// A pointer event seen while recording: wall-clock seconds and a position in frame pixels, top-left origin.
public struct VideoCursorEvent: Sendable, Equatable {
    public enum Kind: String, Sendable { case move, click, down, up }

    public var time: Double
    public var x: Double
    public var y: Double
    public var kind: Kind

    public init(time: Double, x: Double, y: Double, kind: Kind) {
        self.time = time
        self.x = x
        self.y = y
        self.kind = kind
    }

    public var point: CGPoint { CGPoint(x: x, y: y) }
    var startsRing: Bool { kind == .click || kind == .down }
}

/// A click ring at one moment of the video: it grows from the click point and fades out.
public struct ActiveClickRing: Sendable, Equatable {
    public var center: CGPoint
    public var radius: Double
    public var alpha: Double
    /// 0 at the click, 1 when the ring is gone.
    public var progress: Double

    public init(center: CGPoint, radius: Double, alpha: Double, progress: Double) {
        self.center = center
        self.radius = radius
        self.alpha = alpha
        self.progress = progress
    }
}

/// Maps wall-clock capture times to video times for a 30 fps demo video.
///
/// Every frame and pointer event is activity. A gap between two activities that is longer than `maxIdleSeconds`
/// shrinks to `keptIdleSeconds`, so a long agent wait does not show as dead air. Inputs must come in time order; an
/// input older than the last one is clamped to it.
public struct VideoTimeline: Sendable {
    public static let framesPerSecond = 30.0

    public let maxIdleSeconds: Double
    public let keptIdleSeconds: Double
    public let ringSeconds: Double
    public let ringRadius: Double
    private let showCursor: Bool

    /// Video seconds of each added frame, on the 1/30 s grid and strictly increasing.
    public private(set) var frameTimes: [Double] = []
    /// Pointer events with their times moved to video seconds.
    public private(set) var events: [VideoCursorEvent] = []

    /// Each activity as (wall seconds, video seconds), in order.
    private var anchors: [(wall: Double, video: Double)] = []
    private var lastSlot = -1

    public init(maxIdleSeconds: Double = 1.2, keptIdleSeconds: Double = 0.4, ringSeconds: Double = 0.45,
                ringRadius: Double = 24, showCursor: Bool = true, showClicks: Bool = true) {
        self.maxIdleSeconds = maxIdleSeconds
        self.keptIdleSeconds = min(keptIdleSeconds, maxIdleSeconds)
        self.ringSeconds = showClicks ? ringSeconds : 0
        self.ringRadius = ringRadius
        self.showCursor = showCursor
    }

    /// Records a captured frame and returns its video time in seconds. Two frames never share a 1/30 s slot: a frame
    /// that comes early takes the next free one.
    @discardableResult
    public mutating func addFrame(at wall: Double) -> Double {
        let video = record(wall)
        let slot = max(lastSlot + 1, Int((video * Self.framesPerSecond).rounded()))
        lastSlot = slot
        let time = Double(slot) / Self.framesPerSecond
        frameTimes.append(time)
        return time
    }

    /// Hidden input must not interrupt idle trimming. Return true if the overlay needs a frame.
    @discardableResult
    public mutating func add(_ event: VideoCursorEvent) -> Bool {
        guard showCursor || (event.startsRing && ringSeconds > 0) else { return false }
        var moved = event
        moved.time = record(event.time)
        events.append(moved)
        return true
    }

    public mutating func clearPointerEvents() {
        events.removeAll()
    }

    /// The video time of a wall time. Inside a cut gap, the first and the last half of the kept idle time run at real
    /// speed and the middle is skipped. After the last activity the clock runs at real speed up to `maxIdleSeconds`,
    /// because the gap is not known to be idle yet.
    public func videoTime(forWall wall: Double) -> Double {
        guard let first = anchors.first else { return 0 }
        guard wall > first.wall else { return first.video }
        let after = anchors.partitionIndex { $0.wall > wall }
        let a = anchors[after - 1]
        guard after < anchors.count else { return a.video + min(wall - a.wall, maxIdleSeconds) }
        let b = anchors[after]
        let gap = b.wall - a.wall
        guard gap > maxIdleSeconds else { return a.video + (wall - a.wall) }
        let half = keptIdleSeconds / 2
        if wall - a.wall <= half { return a.video + (wall - a.wall) }
        if b.wall - wall <= half { return b.video - (b.wall - wall) }
        return a.video + half
    }

    /// The video length: the last frame lasts one slot.
    public var duration: Double { frameTimes.last.map { $0 + 1 / Self.framesPerSecond } ?? 0 }

    /// The pointer position at a video time, moving in a straight line between events; nil before the first event.
    public func cursor(at video: Double) -> CGPoint? {
        guard showCursor else { return nil }
        let after = events.partitionIndex { $0.time > video }
        guard after > 0 else { return nil }
        let a = events[after - 1]
        guard after < events.count else { return a.point }
        let b = events[after]
        let span = b.time - a.time
        guard span > 0 else { return b.point }
        let u = (video - a.time) / span
        return CGPoint(x: a.x + (b.x - a.x) * u, y: a.y + (b.y - a.y) * u)
    }

    /// The click rings visible at a video time, oldest first. A `.click` or a `.down` starts a ring.
    public func rings(at video: Double) -> [ActiveClickRing] {
        guard ringSeconds > 0, !events.isEmpty else { return [] }
        // `events` is ordered by monotonically non-decreasing video time; binary-search the active window.
        let start = events.partitionIndex { $0.time >= video - ringSeconds }
        let end = events.partitionIndex { $0.time > video }
        guard start < end else { return [] }
        var active: [ActiveClickRing] = []
        for event in events[start..<end] {
            guard event.startsRing else { continue }
            let age = video - event.time
            guard age >= 0, age < ringSeconds else { continue }
            let u = age / ringSeconds
            active.append(ActiveClickRing(center: event.point, radius: ringRadius * u, alpha: 1 - u, progress: u))
        }
        return active
    }

    private mutating func record(_ wall: Double) -> Double {
        guard let last = anchors.last else {
            anchors.append((wall, 0))
            return 0
        }
        let at = max(wall, last.wall)
        let gap = at - last.wall
        let video = last.video + (gap > maxIdleSeconds ? keptIdleSeconds : gap)
        anchors.append((at, video))
        return video
    }
}

/// Draws the pointer and click rings over a video frame.
public enum VideoOverlay {
    /// Draws `rings`, then the arrow with its tip at `cursor`. Points are in pixels from the top left of a frame of
    /// `size`; the context has the CoreGraphics bottom-left origin.
    public static func draw(into context: CGContext, size: CGSize, cursor: CGPoint?, rings: [ActiveClickRing]) {
        func flip(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x, y: size.height - p.y) }
        for ring in rings where ring.alpha > 0 && ring.radius > 0 {
            let c = flip(ring.center), r = ring.radius
            let circle = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
            context.setFillColor(red: 0, green: 0.47, blue: 1, alpha: 0.32 * ring.alpha)
            context.fillEllipse(in: circle)
            context.setStrokeColor(red: 0, green: 0.47, blue: 1, alpha: 0.9 * ring.alpha)
            context.setLineWidth(2)
            context.strokeEllipse(in: circle)
        }
        if let cursor { drawArrow(context, tip: flip(cursor)) }
    }

    /// A black arrow with a white rim and a soft shadow, its tip on the hotspot.
    private static func drawArrow(_ context: CGContext, tip: CGPoint) {
        let outline: [(CGFloat, CGFloat)] = [(2, 1.5), (2, 21), (7, 16), (10.5, 24), (14, 22.5), (10.6, 15), (17.5, 15)]
        let path = CGMutablePath()
        path.addLines(between: outline.map { CGPoint(x: tip.x + $0.0 - 2, y: tip.y - ($0.1 - 1.5)) })
        path.closeSubpath()
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -1), blur: 2, color: CGColor(gray: 0, alpha: 0.4))
        context.addPath(path)
        context.setFillColor(gray: 0.07, alpha: 1)
        context.fillPath()
        context.restoreGState()
        context.saveGState()
        context.addPath(path)
        context.setStrokeColor(gray: 1, alpha: 1)
        context.setLineWidth(1.6)
        context.setLineJoin(.round)
        context.strokePath()
        context.restoreGState()
    }
}

private extension Array {
    /// The first index whose element matches `isAfter`, for an array where every match comes after every non-match.
    func partitionIndex(where isAfter: (Element) -> Bool) -> Int {
        var low = 0, high = count
        while low < high {
            let mid = (low + high) / 2
            if isAfter(self[mid]) { high = mid } else { low = mid + 1 }
        }
        return low
    }
}
