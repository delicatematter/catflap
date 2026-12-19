import CatflapShared
import Foundation

/// What the menu bar shows: state, values and actions, as words and numbers.
/// The views draw this and nothing else.
public struct MenuModel: Sendable, Equatable {
    public enum Word: String, Sendable {
        case idle = "Idle", running = "Running", paused = "Paused", checking = "Checking", blocked = "Blocked"
    }

    public enum Glyph: Sendable, Equatable {
        /// The closed flap: nothing runs.
        case flap
        /// The cat, with the number of running VMs.
        case cat(Int)
        /// The closed flap with the red dot: the check failed.
        case blocked
    }

    /// A number to show. `fraction` fills a meter; nil draws none.
    public struct Amount: Sendable, Equatable {
        public var text: String
        public var fraction: Double?
    }

    /// What a VM's process uses, as the Mac counts it.
    public struct Used: Sendable, Equatable {
        /// Nil until two readings give a time to divide by.
        public var cores: Double?
        public var memoryBytes: UInt64
    }

    public struct VMRow: Sendable, Equatable, Identifiable {
        public var id: UUID
        public var label: String
        public var time: String
        public var cpu: Amount
        public var memory: Amount
    }

    public struct Totals: Sendable, Equatable {
        public var cpu: Amount
        public var memory: Amount
    }

    public enum Mark: Sendable, Equatable {
        case passed, failed, stopped
    }

    public struct RecentRow: Sendable, Equatable, Identifiable {
        public var id: UUID
        public var mark: Mark
        public var label: String
        public var note: String?
        public var duration: String
    }

    public enum CheckWord: String, Sendable {
        case checking = "Checking", passed = "Passed", failed = "Failed"
    }

    public enum Action: String, Sendable {
        case pause = "Pause", resume = "Resume", startAtLogin = "Start at Login", checkIsolation = "Check Isolation"
        case logs = "Logs", settings = "Settings…", quit = "Quit Catflap"
    }

    public var word: Word
    public var glyph: Glyph
    public var vms: [VMRow]
    /// Nil when nothing runs.
    public var totals: Totals?
    public var recent: [RecentRow]
    public var check: CheckWord
    /// The check's failing lines as `catflap check` prints them.
    public var checkLines: [String]
    public var actions: [Action]
    public var startsAtLogin: Bool
    /// One word beside Start at Login when it did not simply turn on or off.
    public var loginWord: String?

    /// `running` is false while the check has not passed: no scheduler runs.
    /// Until a check has failed, that reads Checking, not Blocked. A VM in
    /// `used` shows its use over what it was given, bounded by that.
    public init<C>(
        state: Dispatcher<C>.State, running: Bool, check: CheckWord, checkLines: [String], settings: Settings,
        startsAtLogin: Bool, loginWord: String? = nil, used: [UUID: Used] = [:], now: Date
    ) {
        let blocked = !running && check == .failed
        let checking = !running && !blocked
        word =
            blocked ? .blocked : checking ? .checking : state.paused ? .paused : state.vms.isEmpty ? .idle : .running
        glyph = blocked ? .blocked : state.vms.isEmpty || checking ? .flap : .cat(state.vms.count)
        vms = state.vms.map { vm in
            let u = used[vm.id]
            var cpu = Amount(text: Self.cores(vm.cpus), fraction: nil)
            var memory = Amount(text: "\(vm.memoryGiB) GB", fraction: nil)
            if let cores = u?.cores.map({ min(max($0, 0), Double(vm.cpus)) }) {
                // The meter says it is CPU; the word would not fit.
                cpu = Amount(text: "\(Self.tenths(cores))/\(vm.cpus)", fraction: cores / Double(vm.cpus))
            }
            if let bytes = u?.memoryBytes {
                let gib = min(Double(bytes) / Double(1 << 30), Double(vm.memoryGiB))
                memory.text = "\(Self.tenths(gib))/\(memory.text)"
            }
            return VMRow(
                id: vm.id, label: vm.label, time: Self.clock(vm.startedAt.map { now.timeIntervalSince($0) } ?? 0),
                cpu: cpu, memory: memory)
        }
        let cpuCap = settings.maxVMs * settings.cpus, memoryCap = settings.maxVMs * settings.memoryGiB
        totals =
            state.vms.isEmpty
            ? nil
            : Totals(
                cpu: Amount(
                    text: "\(state.cpusGiven) of \(Self.cores(cpuCap))",
                    fraction: min(1, Double(state.cpusGiven) / Double(cpuCap))),
                memory: Amount(
                    text: "\(state.memoryGiBGiven) of \(memoryCap) GB",
                    fraction: min(1, Double(state.memoryGiBGiven) / Double(memoryCap))))
        recent = state.recent.map { e in
            let (mark, note) = Self.result(e.ending)
            return RecentRow(
                id: e.id, mark: mark, label: e.label, note: note,
                duration: e.startedAt.map { Self.duration(e.endedAt.timeIntervalSince($0)) } ?? "–")
        }
        self.check = check
        self.checkLines = checkLines.map { Offer.cleanLabel($0) }
        actions =
            (running ? [state.paused ? .resume : .pause] : [])
            + [.startAtLogin, .checkIsolation, .logs, .settings, .quit]
        self.startsAtLogin = startsAtLogin
        self.loginWord = loginWord
    }

    static func cores(_ n: Int) -> String { n == 1 ? "1 core" : "\(n) cores" }

    static func tenths(_ x: Double) -> String { String(format: "%.1f", x) }

    /// `3:07`, or `1:02:03` past an hour.
    static func clock(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        let h = s / 3600, m = s % 3600 / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }

    /// `14s`, `2m 14s`, `1h 02m`.
    static func duration(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return String(format: "%dm %02ds", s / 60, s % 60) }
        return String(format: "%dh %02dm", s / 3600, s % 3600 / 60)
    }

    static func result(_ ending: Ending) -> (Mark, String?) {
        switch ending {
        case .outcome(.exited(0)): (.passed, nil)
        case .outcome(.exited(let code)): (.failed, "Exit \(code)")
        case .outcome(.timedOut): (.failed, "Timeout")
        case .outcome(.noExitCode): (.failed, "No exit code")
        case .stopped: (.stopped, "Stopped")
        case .failed: (.failed, "Failed")
        }
    }
}

/// Turns the VM host's readings into what the rows show. Cores in use are the
/// CPU time a VM's process used between two readings over the time between them.
struct UsageMeter {
    private var last: [UUID: VMUsage] = [:]
    private(set) var used: [UUID: MenuModel.Used] = [:]

    mutating func add(_ readings: [UUID: VMUsage]) {
        used = readings.mapValues { r in MenuModel.Used(cores: nil, memoryBytes: r.memoryBytes) }
        for (id, r) in readings {
            // A host clock that did not move gives no time to divide by.
            guard let p = last[id], r.at > p.at else { continue }
            used[id]?.cores = (r.cpuTime - p.cpuTime) / (r.at - p.at)
        }
        last = readings
    }
}
