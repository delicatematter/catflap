import CatflapShared
import Foundation

/// The latest isolation check for the Settings window, by category: Mac
/// with its five, then Local network and Internet. No rows while
/// `checking`: no check has ended yet.
public struct Isolation: Sendable, Equatable {
    public struct Row: Sendable, Equatable {
        public var name: String
        /// One word if all passed, else the first failed line; Mac reads Failed.
        public var value: String
        public var ok: Bool
        /// The Mac's categories.
        public var sub: [Row]

        public init(name: String, value: String, ok: Bool, sub: [Row] = []) {
            self.name = name
            self.value = value
            self.ok = ok
            self.sub = sub
        }
    }

    public var rows: [Row]
    public var checking: Bool

    public init(rows: [Row], checking: Bool) {
        self.rows = rows
        self.checking = checking
    }

    static func rows(_ report: CheckReport) -> [Row] {
        func row(_ c: CheckCategory) -> Row {
            let failed =
                report.probes.filter { $0.category == c && !$0.ok }.map { "\($0.kind.rawValue) \($0.target) \($0.result)" }
                + report.otherFailures.filter { $0.category == c }.map(\.line)
            return Row(name: c.rawValue, value: failed.first ?? c.passed, ok: failed.isEmpty)
        }
        let sub = CheckCategory.allCases.filter(\.onMac).map(row)
        // The failed category carries the reason; Mac only says that one failed.
        let ok = sub.allSatisfy(\.ok)
        let mac = Row(name: "Mac", value: ok ? "Isolated" : "Failed", ok: ok, sub: sub)
        return [mac, row(.localNetwork), row(.internet)]
    }

    /// A check that could not run, or a lost VM host.
    static func unchecked(_ line: String) -> [Row] { [Row(name: "Mac", value: line, ok: false)] }
}

extension CheckCategory {
    var passed: String {
        switch self {
        case .sandbox: "Enforced"
        case .mounts, .devices, .leftovers: "None"
        case .network: "Denied"
        case .localNetwork: "Blocked"
        case .internet: "Reachable"
        }
    }
}

/// What the menu bar shows: state, values and actions, as words and numbers.
/// The views draw this and nothing else.
public struct MenuModel: Sendable, Equatable {
    public enum Word: String, Sendable {
        case running = "Running", paused = "Paused", checking = "Checking", blocked = "Blocked", lowOnDisk = "Low on disk"
        case pending = "Pending Configuration", connecting = "Connecting", waiting = "Waiting for jobs"
    }

    public enum Glyph: Sendable, Equatable {
        /// The closed flap: nothing runs.
        case flap
        /// The cat, with the number of jobs.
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

    /// A row that is not yet a running VM shows this word in place of its values.
    public enum RowWord: String, Sendable {
        case queued = "Queued", starting = "Starting", building = "Building"
        case downloading = "Downloading", installing = "Installing", copyingXcode = "Copying Xcode"
        case settingUp = "Setting up", baking = "Baking", failed = "Failed"

        /// A switch, so a new step does not compile without a word: a row with no word draws as a running VM.
        init(_ step: MacBase.Step) {
            self =
                switch step {
                case .queued: .queued
                case .downloading: .downloading
                case .installing: .installing
                case .copyingXcode: .copyingXcode
                case .settingUp: .settingUp
                case .baking: .baking
                case .failed: .failed
                }
        }
    }

    public struct VMRow: Sendable, Equatable, Identifiable {
        public var id: UUID
        public var label: String
        /// After the label: `#2903` or `main`, at most 18 characters.
        public var ref: String? = nil
        /// Nil once the VM runs its job.
        public var word: RowWord?
        /// A running job's run time over its limit, `3m 05s / 30m`; a base's percent, or when a failed one is tried again.
        public var time: String
        /// A VM, starting or running, can be stopped; a queued job or a base disk cannot.
        public var stoppable: Bool
        /// The lines under a starting or running job's row; empty for a queued job or a base.
        public var details: [Detail] = []
    }

    /// One line under a job's row. A line whose value is unknown is left out.
    public struct Detail: Sendable, Equatable {
        public enum Key: String, Sendable, CaseIterable {
            case repo, ref, task, usage, machine
        }

        public var key: Key
        public var value: String
        /// `usage` only: CPU, then memory, each drawn with its meter; `value` joins them with ` & `.
        public var amounts: [Amount] = []

        public init(_ key: Key, _ value: String) {
            self.key = key
            self.value = value
        }

        public init(_ key: Key, amounts: [Amount]) {
            self.init(key, amounts.map(\.text).joined(separator: " & "))
            self.amounts = amounts
        }
    }

    /// The base disk's row.
    public static let baseDiskID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    /// The macOS base's row, while it is built or waits for its next try. Its time is the step's percent, if it has one.
    public static let macBaseID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))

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
        public var ref: String?
        public var note: String?
        public var duration: String
    }

    public enum CheckWord: String, Sendable {
        case checking = "Checking", passed = "Passed", failed = "Failed"
        /// The check could not reach the internet, and runs again by itself.
        case connecting = "Connecting"
    }

    public enum Action: String, Sendable {
        case pause = "Pause", resume = "Resume", startAtLogin = "Start at Login", notifications = "Notifications"
        case checkIsolation = "Check Isolation"
        case logs = "Logs", settings = "Settings…", quit = "Quit Catflap"
    }

    public var word: Word
    /// Under the state while Connecting: the first scheduler's last problem.
    public var problem: String?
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
    public var notifies: Bool
    /// One word beside Start at Login when it did not simply turn on or off.
    public var loginWord: String?

    /// `running` is false while the check has not passed: no scheduler runs.
    /// Until a check has failed, that reads Checking, not Blocked. A VM in
    /// `used` shows its use over what it was given, bounded by that.
    /// `hostCores` is the Mac's core count: the totals' cores never pass it.
    /// `configured` is false while no scheduler could offer a job.
    /// `unstarted` holds the problems of schedulers that could not be made.
    /// `kernel` is the Linux guests' kernel version, `macOS` the macOS base's version.
    public init<C>(
        state: Dispatcher<C>.State, running: Bool, check: CheckWord, checkLines: [String], settings: Settings,
        configured: Bool = true, unstarted: [String] = [], startsAtLogin: Bool, loginWord: String? = nil, notifies: Bool = true,
        used: [UUID: Used] = [:], hostCores: Int = ProcessInfo.processInfo.activeProcessorCount,
        macBase: MacBase.Progress? = nil, kernel: String? = nil, macOS: String? = nil, now: Date
    ) {
        let blocked = !running && check == .failed
        let checking = !running && check != .failed && check != .connecting
        let jobs = state.vms.count + state.queued.count
        // The schedulers not connected, each with its last problem if it has one.
        var down: [String?] = []
        for case .notConnected(let reason) in state.connections { down.append(reason) }
        down += unstarted.map(Optional.some)
        word =
            blocked
            ? .blocked
            : checking
                ? .checking
                : !running
                    ? .connecting
                    : state.paused
                        ? .paused
                        : state.held
                            ? .connecting
                            : state.lowOnDisk
                        ? .lowOnDisk
                        : jobs > 0 ? .running : !configured ? .pending : down.isEmpty ? .waiting : .connecting
        problem = word == .connecting ? down.lazy.compactMap { $0 }.first : nil
        glyph = blocked ? .blocked : jobs == 0 || checking ? .flap : .cat(jobs)
        let base =
            state.building
            ? [
                VMRow(
                    id: Self.baseDiskID, label: "Base disk", word: .building, time: "", stoppable: false)
            ] : []
        let mac = macBase.map { p in
            VMRow(
                id: Self.macBaseID, label: "macOS base", word: RowWord(p.step),
                time: p.next.map { "· again in \(Self.duration($0.timeIntervalSince(now)))" } ?? p.percent.map { "\($0)%" } ?? "",
                stoppable: false)
        }
        let queued = state.queued.map {
            VMRow(
                id: $0.id, label: $0.label, ref: $0.job.shortRef, word: .queued, time: "", stoppable: false)
        }
        // Each VM's use, bounded by what it was given.
        var coresUsed: [UUID: Double] = [:], gibUsed: [UUID: Double] = [:]
        for vm in state.vms {
            guard let u = used[vm.id] else { continue }
            if let c = u.cores { coresUsed[vm.id] = min(max(c, 0), Double(vm.cpus)) }
            gibUsed[vm.id] = min(Double(u.memoryBytes) / Double(1 << 30), Double(vm.memoryGiB))
        }
        vms = base + (mac.map { [$0] } ?? []) + state.vms.map { vm in
            let cores = coresUsed[vm.id], gib = gibUsed[vm.id]
            // With no reading, what was given, with no meter.
            let cpu = Amount(
                text: "\(cores.map { "\(Self.tenths($0))/" } ?? "")\(vm.cpus) cpu", fraction: cores.map { $0 / Double(vm.cpus) })
            let memory = Amount(
                text: "\(gib.map { "\(Self.tenths($0))/" } ?? "")\(vm.memoryGiB) GB memory",
                fraction: gib.map { $0 / Double(vm.memoryGiB) })
            let lines: [Detail?] = [
                vm.job.repository.map { Detail(.repo, $0) }, vm.job.ref.map { Detail(.ref, $0) }, Detail(.task, vm.job.name),
                Detail(.usage, amounts: [cpu, memory]), Detail(.machine, Self.machine(vm, kernel: kernel, macOS: macOS)),
            ]
            // The time limit runs from the job's start, so a starting VM has none yet.
            let limit = Self.duration(Double(vm.jobLimit.components.seconds), whole: true)
            let time = vm.startedAt.map { "\(Self.duration(now.timeIntervalSince($0))) / \(limit)" }
            return VMRow(
                id: vm.id, label: vm.label, ref: vm.job.shortRef, word: vm.startedAt == nil ? .starting : nil,
                time: time ?? "", stoppable: true, details: lines.compactMap { $0 })
        } + queued
        // Cores Catflap can really give: the Mac's, or the caps' total if smaller.
        let cpuCap = min(hostCores, settings.maxVMs * settings.cpus), memoryCap = settings.maxVMs * settings.memoryGiB
        // With no reading yet the use is zero, so the form never changes.
        totals =
            state.vms.isEmpty
            ? nil
            : Totals(
                cpu: Self.total(coresUsed.values.reduce(0, +), of: cpuCap, unit: Self.cores(cpuCap)),
                memory: Self.total(gibUsed.values.reduce(0, +), of: memoryCap, unit: "\(memoryCap) GB"))
        recent = state.recent.map { e in
            let (mark, word) = Self.result(e.ending)
            let note = e.diskFull ? word.map { "\($0), disk full" } ?? "Disk full" : word
            return RecentRow(
                id: e.id, mark: mark, label: e.label, ref: e.job.shortRef, note: note,
                duration: e.startedAt.map { Self.duration(e.endedAt.timeIntervalSince($0)) } ?? "–")
        }
        self.check = check
        self.checkLines = checkLines.map { Offer.cleanLabel($0) }
        actions =
            (running ? [state.paused ? .resume : .pause] : [])
            + [.startAtLogin, .notifications, .checkIsolation, .logs, .settings, .quit]
        self.startsAtLogin = startsAtLogin
        self.notifies = notifies
        self.loginWord = loginWord
    }

    /// `13.7 of 16 cores`, filling its meter by the same use.
    static func total(_ used: Double, of cap: Int, unit: String) -> Amount {
        let shown = min(used, Double(cap))
        return Amount(text: "\(tenths(shown)) of \(unit)", fraction: cap > 0 ? shown / Double(cap) : 0)
    }

    static func cores(_ n: Int) -> String { n == 1 ? "1 core" : "\(n) cores" }

    static func tenths(_ x: Double) -> String { String(format: "%.1f", x) }

    /// `14s`, `2m 14s`, `1h 02m`.
    /// `whole` leaves out zero units and padding, for a time limit: `30m`, `1h 30m`, `6h`.
    static func duration(_ seconds: TimeInterval, whole: Bool = false) -> String {
        let s = max(0, Int(seconds))
        if whole {
            let parts = [(s / 3600, "h"), (s % 3600 / 60, "m"), (s % 60, "s")].filter { $0.0 > 0 }.map { "\($0.0)\($0.1)" }
            return parts.isEmpty ? "0s" : parts.joined(separator: " ")
        }
        if s < 60 { return "\(s)s" }
        if s < 3600 { return String(format: "%dm %02ds", s / 60, s % 60) }
        return String(format: "%dh %02dm", s / 3600, s % 3600 / 60)
    }

    /// `Ubuntu 24.04, Linux 6.18.56`, or `macOS 26.2 +graphics` on the GPU runner.
    static func machine<C>(_ vm: Dispatcher<C>.VM, kernel: String?, macOS: String?) -> String {
        switch vm.guest {
        case .linux:
            let linux = kernel.map { "Linux \($0)" } ?? "Linux"
            return vm.system.map { "\($0), \(linux)" } ?? linux
        case .macOS, .macOSGPU:
            let mac = macOS.map { "macOS \($0)" } ?? "macOS"
            return vm.guest == .macOSGPU ? mac + " +graphics" : mac
        }
    }

    static func result(_ ending: Ending) -> (Mark, String?) {
        switch ending {
        case .outcome(.exited(0)): (.passed, nil)
        case .outcome(.exited(let code)): (.failed, "Exit \(code)")
        case .outcome(.timedOut): (.failed, "Timeout")
        case .outcome(.noExitCode): (.failed, "No exit code")
        case .stopped: (.stopped, "Stopped")
        case .failed, .jobFailed: (.failed, "Failed")
        case .runnerLost: (.failed, "Runner lost")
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
