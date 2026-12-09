import AutowebCore
import Foundation

/// Per-workspace FIFO command queue with explicit active/queued states and App Nap activity tracking.
///
/// Each workspace runs one queued command at a time in arrival order; different workspaces run concurrently.
/// Transitions from one active turn to the next queued turn happen synchronously on `@MainActor`, so a workspace
/// with queued work never appears transiently idle between turns. Timed-out or cancelled turns are removed and their
/// closures released immediately instead of retaining chains of pending requests.
@MainActor
final class WorkspaceQueue {
    /// Called whenever a workspace starts or stops running queued work.
    var onWorkingChange: ((String, Bool) -> Void)?

    private struct ActiveTurn {
        let command: String
        let since: ContinuousClock.Instant
    }

    private final class QueuedTurn {
        let command: String
        var work: (() async -> Response)?
        var continuation: CheckedContinuation<Response, Never>?
        var timeoutTask: Task<Void, Never>?

        init(command: String, work: @escaping () async -> Response) {
            self.command = command
            self.work = work
        }

        func finish(_ response: Response) {
            timeoutTask?.cancel()
            timeoutTask = nil
            work = nil
            continuation?.resume(returning: response)
            continuation = nil
        }
    }

    private var active: [String: ActiveTurn] = [:]
    private var queued: [String: [QueuedTurn]] = [:]
    /// Total agent commands (immediate + queued) currently executing per workspace, used for popup attribution.
    private var runningCounts: [String: Int] = [:]
    private var activityCount = 0
    private var activity: NSObjectProtocol?

    /// App Nap would slow the main thread and its timers while autoweb works in the background.
    /// Held only while at least one command waits or runs, so idle pages may still nap.
    func beginActivity() {
        activityCount += 1
        if activityCount == 1 {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "autoweb command"
            )
        }
    }

    func endActivity() {
        activityCount -= 1
        if activityCount == 0, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    func isActive(workspace: String) -> Bool {
        active[workspace] != nil
    }

    func activeCount(workspace: String) -> Int {
        runningCounts[workspace] ?? 0
    }

    func trackCommand<T>(workspace: String, _ body: () async -> T) async -> T {
        runningCounts[workspace, default: 0] += 1
        defer {
            let next = (runningCounts[workspace] ?? 1) - 1
            runningCounts[workspace] = next > 0 ? next : nil
        }
        return await body()
    }

    /// Runs `work` immediately if `workspace` is idle; otherwise queues it in FIFO order up to `timeout` seconds.
    func enqueue(workspace: String, command: String, timeout: Int, work: @escaping () async -> Response) async -> Response {
        // Nothing ahead: it runs at once and bounds its own waits by the timeout.
        if active[workspace] == nil {
            active[workspace] = ActiveTurn(command: command, since: .now)
            onWorkingChange?(workspace, true)
            let response = await work()
            startNext(for: workspace)
            return response
        }

        // Queued behind a running command: fail cleanly if the turn does not start before the CLI's timeout.
        let turn = QueuedTurn(command: command, work: work)
        queued[workspace, default: []].append(turn)
        return await withCheckedContinuation { continuation in
            turn.continuation = continuation
            turn.timeoutTask = Task { @MainActor [weak self, weak turn] in
                try? await Task.sleep(for: .seconds(timeout))
                guard let self, let turn, !Task.isCancelled else { return }
                self.timeoutTurn(turn, in: workspace, timeout: timeout)
            }
        }
    }

    /// Fails every command still queued for `workspace`; the running one ends when its tabs close.
    func cancelQueued(workspace: String, because reason: String) {
        guard let dropped = queued.removeValue(forKey: workspace) else { return }
        for turn in dropped {
            turn.finish(.failure("\(reason), so \(turn.command) did not run"))
        }
    }

    func cancelAllQueued(because reason: String) {
        for workspace in Array(queued.keys) {
            cancelQueued(workspace: workspace, because: reason)
        }
    }

    /// Transitions synchronously from the completed turn to the next queued turn (or idle), leaving no gap where
    /// `active[workspace]` is nil while queued turns remain.
    private func startNext(for workspace: String) {
        guard var queue = queued[workspace], !queue.isEmpty else {
            active[workspace] = nil
            queued[workspace] = nil
            onWorkingChange?(workspace, false)
            return
        }
        let next = queue.removeFirst()
        queued[workspace] = queue.isEmpty ? nil : queue
        next.timeoutTask?.cancel()
        next.timeoutTask = nil
        let work = next.work
        next.work = nil
        active[workspace] = ActiveTurn(command: next.command, since: .now)
        onWorkingChange?(workspace, true)
        Task { @MainActor in
            let response = await work?() ?? .failure("\(next.command) was cancelled")
            self.startNext(for: workspace)
            next.finish(response)
        }
    }

    private func timeoutTurn(_ turn: QueuedTurn, in workspace: String, timeout: Int) {
        guard var queue = queued[workspace], let index = queue.firstIndex(where: { $0 === turn }) else { return }
        let dropped = Array(queue[index...])
        queue.removeSubrange(index...)
        queued[workspace] = queue.isEmpty ? nil : queue

        let what = active[workspace].map { current -> String in
            let elapsed = max(0, Int(current.since.duration(to: .now).components.seconds))
            return "its \(current.command) has run \(elapsed) s"
        } ?? "it is busy"
        let reason = "workspace \(workspace) is busy (\(what)), so \(turn.command) did not run within \(timeout) s: "
            + "a workspace runs one command at a time, in order; run it again after that one ends"
        turn.finish(.failure(reason))
        // The ones queued behind it would run on a page it never prepared.
        for later in dropped.dropFirst() {
            later.finish(.failure("workspace \(workspace) is busy, and \(turn.command) queued before \(later.command) did not run, so neither did it"))
        }
    }
}
