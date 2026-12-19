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

    /// A number to show. `fraction` fills a meter; nil draws none. CPU and
    /// memory per VM are what it was given, since use is not measured.
    public struct Amount: Sendable, Equatable {
        public var text: String
        public var fraction: Double?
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
    /// Until a check has failed, that reads Checking, not Blocked.
    public init<C>(
        state: Dispatcher<C>.State, running: Bool, check: CheckWord, checkLines: [String], settings: Settings,
        startsAtLogin: Bool, loginWord: String? = nil, now: Date
    ) {
        let blocked = !running && check == .failed
        let checking = !running && !blocked
        word =
            blocked ? .blocked : checking ? .checking : state.paused ? .paused : state.vms.isEmpty ? .idle : .running
        glyph = blocked ? .blocked : state.vms.isEmpty || checking ? .flap : .cat(state.vms.count)
        vms = state.vms.map { vm in
            VMRow(
                id: vm.id, label: vm.label, time: Self.clock(vm.startedAt.map { now.timeIntervalSince($0) } ?? 0),
                cpu: Amount(text: Self.cores(vm.cpus), fraction: nil),
                memory: Amount(text: "\(vm.memoryGiB) GB", fraction: nil))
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
