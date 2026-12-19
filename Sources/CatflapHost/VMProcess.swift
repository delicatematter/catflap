import Darwin
import Foundation

/// The process Virtualization.framework starts to run one VM's guest, read
/// through the Mac's own accounting ([menubar.md](menubar.md)). Inside the
/// sandbox `proc_listpids` and `proc_pid_rusage` are refused, while
/// `sysctl` and `proc_pidinfo` answer.
struct VMProcess: Sendable {
    let pid: pid_t
    /// With the pid, names the process: a reused pid has another start.
    private let start: (UInt64, UInt64)

    /// `proc_pidinfo` cuts names at 31 bytes.
    private static let name = String("com.apple.Virtualization.VirtualMachine".prefix(31))

    /// This user's VM processes now.
    static func all() -> Set<pid_t> {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: getuid())]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0 else { return [] }
        // Room for processes started between the two calls.
        size += 32 * MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride)
        guard sysctl(&mib, 4, &procs, &size, nil, 0) == 0 else { return [] }
        let pids = procs.prefix(size / MemoryLayout<kinfo_proc>.stride).map(\.kp_proc.p_pid)
        return Set(pids.filter { info($0)?.name == name })
    }

    /// The one VM process that is not in `before`. Nil if there is none or
    /// more than one, so another start at the same moment is never taken for ours.
    static func new(since before: Set<pid_t>) -> VMProcess? {
        let added = all().subtracting(before)
        guard added.count == 1, let pid = added.first, let i = info(pid) else { return nil }
        return VMProcess(pid: pid, start: i.start)
    }

    /// CPU time and resident memory, or nil once the process is gone.
    func read() -> (cpuTime: Duration, memoryBytes: UInt64)? {
        guard let i = Self.info(pid), i.start == start, i.name == Self.name else { return nil }
        var task = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, size) == size else { return nil }
        let ticks = task.pti_total_user &+ task.pti_total_system
        let nanos = ticks.multipliedFullWidth(by: UInt64(Self.timebase.numer))
        let (q, _) = UInt64(Self.timebase.denom).dividingFullWidth(nanos)
        return (.nanoseconds(Int64(clamping: q)), task.pti_resident_size)
    }

    /// CPU times come in Mach ticks.
    private static let timebase: mach_timebase_info_data_t = {
        var t = mach_timebase_info_data_t()
        mach_timebase_info(&t)
        return t
    }()

    private static func info(_ pid: pid_t) -> (name: String, start: (UInt64, UInt64))? {
        var bsd = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, size) == size else { return nil }
        let name = withUnsafeBytes(of: bsd.pbi_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return (name, (bsd.pbi_start_tvsec, bsd.pbi_start_tvusec))
    }
}
