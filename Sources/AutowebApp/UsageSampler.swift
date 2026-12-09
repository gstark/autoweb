import Darwin
import Foundation
import Observation

/// CPU and memory of Autoweb and its CEF helper processes, as Activity Monitor shows them: CPU as a share of one core,
/// memory as the physical footprint. Samples every 5 s while the window can be seen, and not at all otherwise.
@Observable @MainActor
final class UsageSampler {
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

    /// The groups in display order. Every CEF helper that is not a renderer or the GPU process is a utility process,
    /// and the network service is the one that matters among them.
    enum Group: String, CaseIterable, Sendable {
        case app = "App"
        case renderer = "Renderer"
        case gpu = "GPU"
        case network = "Network"
    }

    static let interval: Duration = .seconds(5)

    /// nil until the first sample.
    private(set) var snapshot: UsageSnapshot?

    @ObservationIgnored private var loop: Task<Void, Never>?
    /// CPU time and clock at each process's last sample, both in mach_absolute_time units.
    @ObservationIgnored private var previous: [pid_t: (cpu: UInt64, at: UInt64)] = [:]
    /// Whether each running pid is ours. The answer holds for a process's life; pruned to running pids each sample.
    @ObservationIgnored private var ours: [pid_t: Group?] = [:]

    /// Starts the loop when the window can be seen; cancels it at once when it is hidden, occluded or minimized.
    func setVisible(_ visible: Bool) {
        if visible {
            guard loop == nil else { return }
            loop = Task { @MainActor [weak self] in
                // The first sample only sets the CPU baseline, so the second comes after one second, not five.
                self?.sampleNow()
                try? await Task.sleep(for: .seconds(1))
                while !Task.isCancelled {
                    self?.sampleNow()
                    try? await Task.sleep(for: Self.interval)
                }
            }
        } else {
            loop?.cancel()
            loop = nil
            // CPU over the hidden gap is an average nobody asked for, and a pid can be reused meanwhile.
            previous = [:]
            ours = [:]
        }
    }

    /// Samples every process of ours once and publishes the result.
    func sampleNow() {
        let me = getpid()
        let now = mach_absolute_time()
        var totals: [Group: (count: Int, cpu: Double, memory: UInt64)] = [:]
        var seen: [pid_t: (cpu: UInt64, at: UInt64)] = [:]
        var known: [pid_t: Group?] = [:]
        for pid in Self.runningPIDs() {
            let group = ours[pid] ?? Self.group(of: pid, me: me)
            known[pid] = group
            guard let group, let info = Self.rusage(pid) else { continue }
            let cpu = info.ri_user_time + info.ri_system_time
            seen[pid] = (cpu, now)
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
        ours = known
        previous = seen
        let groups = Group.allCases.compactMap { group in
            totals[group].map { ProcessGroupUsage(label: group.rawValue, count: $0.count, cpuPercent: $0.cpu, memoryBytes: $0.memory) }
        }
        snapshot = UsageSnapshot(totalCPUPercent: groups.reduce(0) { $0 + $1.cpuPercent },
                                 totalMemoryBytes: groups.reduce(0) { $0 + $1.memoryBytes },
                                 groups: groups)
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

    // MARK: Processes

    private static func runningPIDs() -> [pid_t] {
        let capacity = Int(proc_listallpids(nil, 0)) + 64
        var pids = [pid_t](repeating: 0, count: max(capacity, 1024))
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        return pids.prefix(max(0, count)).filter { $0 > 0 }
    }

    /// nil when the process is not ours. CEF's helpers are our children; macOS also counts them as our responsibility.
    private static func group(of pid: pid_t, me: pid_t) -> Group? {
        if pid == me { return .app }
        guard parentPID(of: pid) == me || responsiblePID?(pid) == me else { return nil }
        let name = path(of: pid).map { ($0 as NSString).lastPathComponent } ?? ""
        if name.contains("(Renderer)") { return .renderer }
        if name.contains("(GPU)") { return .gpu }
        return .network
    }

    private static func parentPID(of pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return pid_t(info.pbi_ppid)
    }

    private static func path(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    private static func rusage(_ pid: pid_t) -> rusage_info_v4? {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return status == 0 ? info : nil
    }

    /// A private libquarantine call, looked up at run time so a missing symbol costs only the helper match.
    private static let responsiblePID: (@convention(c) (pid_t) -> pid_t)? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) (pid_t) -> pid_t).self)
    }()
}
