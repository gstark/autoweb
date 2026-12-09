import Foundation

/// Active-running-clock tracker for `close-unused-days`.
///
/// Counts only elapsed time while the app is running and awake.
/// - Defaults to `ProcessInfo.processInfo.systemUptime`, which pauses while macOS sleeps.
/// - Supports explicit `pause(at:)` / `resume(at:)` transitions and deterministic uptime injection for tests.
/// - Carries `accumulatedSeconds` across launches via `Codable` without counting time while the app was stopped.
public struct ActiveClock: Codable, Equatable, Sendable {
    public static let secondsPerDay: TimeInterval = 86_400

    /// Active running seconds accumulated before the current running segment (or total when paused).
    public private(set) var accumulatedSeconds: TimeInterval
    private var runningSinceUptime: TimeInterval?

    public var isRunning: Bool {
        runningSinceUptime != nil
    }

    public init(
        accumulatedSeconds: TimeInterval = 0,
        running: Bool = true,
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        self.accumulatedSeconds = max(0, accumulatedSeconds)
        self.runningSinceUptime = running ? uptime : nil
    }

    /// Total active running seconds elapsed so far.
    public func elapsed(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TimeInterval {
        guard let since = runningSinceUptime else { return accumulatedSeconds }
        return accumulatedSeconds + max(0, uptime - since)
    }

    /// Pauses the clock (for example when entering sleep or shutting down), folding elapsed time into `accumulatedSeconds`.
    public mutating func pause(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let since = runningSinceUptime else { return }
        accumulatedSeconds += max(0, uptime - since)
        runningSinceUptime = nil
    }

    /// Resumes the clock after a pause or launch, ignoring all time spent paused/stopped.
    public mutating func resume(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard runningSinceUptime == nil else { return }
        runningSinceUptime = uptime
    }

    /// Folds the current running segment into `accumulatedSeconds` while keeping the clock running.
    @discardableResult
    public mutating func checkpoint(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TimeInterval {
        if let since = runningSinceUptime {
            accumulatedSeconds += max(0, uptime - since)
            runningSinceUptime = uptime
        }
        return accumulatedSeconds
    }

    /// Returns a paused snapshot suitable for serializing to disk before exit.
    public func persisted(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> ActiveClock {
        ActiveClock(accumulatedSeconds: elapsed(at: uptime), running: false, uptime: uptime)
    }

    /// Creates a running clock resumed from a saved `accumulatedSeconds` count on a new launch.
    public static func resumed(
        from savedSeconds: TimeInterval,
        at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> ActiveClock {
        ActiveClock(accumulatedSeconds: max(0, savedSeconds), running: true, uptime: uptime)
    }

    /// Active running seconds elapsed since an item's recorded `lastActiveAt` timestamp on this clock.
    public func unusedDuration(
        since lastActiveAt: TimeInterval,
        at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> TimeInterval {
        max(0, elapsed(at: uptime) - lastActiveAt)
    }

    /// Whether an item last used at `lastActiveAt` has exceeded `closeUnusedDays` of active running time.
    /// Returns `false` when `closeUnusedDays <= 0` (disabled).
    public func isExpired(
        lastActiveAt: TimeInterval,
        closeUnusedDays: Int,
        at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        guard closeUnusedDays > 0 else { return false }
        let limit = TimeInterval(closeUnusedDays) * Self.secondsPerDay
        return unusedDuration(since: lastActiveAt, at: uptime) >= limit
    }

    private enum CodingKeys: String, CodingKey {
        case accumulatedSeconds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let saved = try container.decode(TimeInterval.self, forKey: .accumulatedSeconds)
        self.accumulatedSeconds = max(0, saved)
        self.runningSinceUptime = nil
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(accumulatedSeconds, forKey: .accumulatedSeconds)
    }
}
