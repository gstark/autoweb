import AutowebCore
import Darwin
import Foundation
import Observation

/// CPU and memory of Autoweb and its CEF helper processes, as Activity Monitor shows them: CPU as a share of one core,
/// memory as the physical footprint. Samples off `@MainActor` every 5 s while the window can be seen, and not at all
/// otherwise.
@Observable @MainActor
final class UsageSampler {
    typealias Group = UsageProcessGroup

    struct ProcessGroupUsage: Equatable, Sendable {
        let label: String
        let count: Int
        let cpuPercent: Double
        let memoryBytes: UInt64
    }

    struct UsageSnapshot: Equatable, Sendable {
        let totalCPUPercent: Double
        let totalMemoryBytes: UInt64
        let groups: [ProcessGroupUsage]
    }

    static let interval: Duration = .seconds(5)

    /// nil until the first sample.
    private(set) var snapshot: UsageSnapshot?

    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private let collector = Collector()

    /// Starts the loop when the window can be seen; cancels it at once when it is hidden, occluded or minimized.
    func setVisible(_ visible: Bool) {
        if visible {
            guard loop == nil else { return }
            let collector = self.collector
            loop = Task { @MainActor [weak self] in
                // The first sample only sets the CPU baseline, so the second comes after one second, not five.
                let first = await collector.sample()
                guard !Task.isCancelled, let self else { return }
                self.snapshot = first
                try? await Task.sleep(for: .seconds(1))
                while !Task.isCancelled {
                    let next = await collector.sample()
                    guard !Task.isCancelled else { break }
                    self.snapshot = next
                    try? await Task.sleep(for: Self.interval)
                }
            }
        } else {
            loop?.cancel()
            loop = nil
            // CPU over the hidden gap is an average nobody asked for.
            let collector = self.collector
            Task { await collector.resetCPU() }
        }
    }

    // MARK: Text

    /// One line for the sidebar or the dashboard, such as `CPU 3.2% · 512 MB`.
    var summary: String? {
        snapshot.map { Self.line(cpu: $0.totalCPUPercent, memory: $0.totalMemoryBytes) }
    }

    /// One line per group, such as `Renderer (3): CPU 1.0% · 300 MB`.
    var tooltip: String? {
        snapshot.map { snapshot in
            snapshot.groups.map { group in
                let count = group.count > 1 ? " (\(group.count))" : ""
                return "\(group.label)\(count): \(Self.line(cpu: group.cpuPercent, memory: group.memoryBytes))"
            }.joined(separator: "\n")
        }
    }

    static func line(cpu: Double, memory: UInt64) -> String {
        let memory = ByteCountFormatter.string(fromByteCount: Int64(clamping: memory), countStyle: .memory)
        return String(format: "CPU %.1f%% · %@", cpu, memory)
    }

    // MARK: Background collector

    /// Performs all Darwin process-tree syscalls and CPU delta bookkeeping off `@MainActor`.
    private actor Collector {
        private static let maxProcessCount = 256

        /// Canonical `Contents/Frameworks` path of our `.app` bundle, or nil if not running from one.
        private let appFrameworksPath: String?
        /// CPU time and clock at each process's last sample, both in `mach_absolute_time` units.
        private var previous: [pid_t: (cpu: UInt64, at: UInt64)] = [:]
        /// Classification cache for PIDs in our tree (`nil` value = inspected non-CEF child); pruned every sample.
        private var known: [pid_t: Group?] = [:]

        init() {
            let candidate = Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks").path
            var resolved = [CChar](repeating: 0, count: Int(PATH_MAX))
            if realpath(candidate, &resolved) != nil {
                appFrameworksPath = String(cString: resolved)
            } else {
                appFrameworksPath = nil
            }
        }

        func resetCPU() {
            previous = [:]
        }

        func sample() -> UsageSnapshot {
            let me = getpid()
            let now = mach_absolute_time()
            let tree = Self.processTree(root: me, limit: Self.maxProcessCount)

            var totals: [Group: (count: Int, cpu: Double, memory: UInt64)] = [:]
            var nextPrevious: [pid_t: (cpu: UInt64, at: UInt64)] = [:]
            var nextKnown: [pid_t: Group?] = [:]

            for pid in tree {
                let group: Group?
                if pid == me {
                    group = .app
                    nextKnown[pid] = .app
                } else if let cached = known[pid] {
                    group = cached
                    nextKnown[pid] = cached
                } else {
                    guard let execPath = Self.path(of: pid) else { continue }
                    let basename = (execPath as NSString).lastPathComponent
                    // Only the generic utility helper needs argv inspection to distinguish the network service.
                    let args = basename == "Autoweb Helper" ? Self.arguments(of: pid) : []
                    group = ProcessUsageClassifier.classify(
                        executablePath: execPath,
                        arguments: args,
                        appFrameworksPath: appFrameworksPath
                    )
                    nextKnown[pid] = group
                }

                guard let group, let info = Self.rusage(pid) else { continue }
                let cpu = info.ri_user_time + info.ri_system_time
                nextPrevious[pid] = (cpu, now)
                var share = 0.0
                if let last = previous[pid], now > last.at, cpu >= last.cpu {
                    // ri_*_time counts in mach_absolute_time units like the clock, so the ratio needs no timebase.
                    share = Double(cpu - last.cpu) / Double(now - last.at) * 100
                }
                var total = totals[group] ?? (0, 0, 0)
                total.count += 1
                total.cpu += share
                total.memory += info.ri_phys_footprint
                totals[group] = total
            }

            known = nextKnown
            previous = nextPrevious

            let groups = Group.allCases.compactMap { group in
                totals[group].map {
                    ProcessGroupUsage(label: group.rawValue, count: $0.count, cpuPercent: $0.cpu, memoryBytes: $0.memory)
                }
            }
            return UsageSnapshot(
                totalCPUPercent: groups.reduce(0) { $0 + $1.cpuPercent },
                totalMemoryBytes: groups.reduce(0) { $0 + $1.memoryBytes },
                groups: groups
            )
        }

        private static func processTree(root: pid_t, limit: Int) -> [pid_t] {
            var visited: Set<pid_t> = [root]
            var queue: [pid_t] = [root]
            var head = 0
            while head < queue.count, queue.count < limit {
                let current = queue[head]
                head += 1
                for child in childPIDs(of: current) where visited.insert(child).inserted {
                    queue.append(child)
                    if queue.count >= limit { break }
                }
            }
            return queue
        }

        private static func childPIDs(of pid: pid_t) -> [pid_t] {
            // proc_listchildpids returns a PID count, not a byte count.
            let estimated = Int(proc_listchildpids(pid, nil, 0))
            guard estimated > 0 else { return [] }
            var buffer = [pid_t](repeating: 0, count: estimated + 16)
            let count = Int(proc_listchildpids(pid, &buffer, Int32(buffer.count * MemoryLayout<pid_t>.size)))
            guard count > 0 else { return [] }
            return buffer.prefix(min(count, buffer.count)).filter { $0 > 0 }
        }

        private static func path(of pid: pid_t) -> String? {
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
            guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
            return String(cString: buffer)
        }

        private static func arguments(of pid: pid_t) -> [String] {
            var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
            var size = 0
            guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return [] }
            size = min(size, 1024 * 1024)
            var buffer = Data(count: size)
            let status: Int32 = buffer.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return -1 }
                return sysctl(&mib, UInt32(mib.count), base, &size, nil, 0)
            }
            guard status == 0, size > 0 else { return [] }
            return ProcessUsageClassifier.parseProcArgs(buffer.prefix(size))
        }

        private static func rusage(_ pid: pid_t) -> rusage_info_v4? {
            var info = rusage_info_v4()
            let status = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            return status == 0 ? info : nil
        }
    }
}
