import CatflapShared
import Foundation

/// Turns Start at Login on and off. The app's is `SMAppService.mainApp`.
public protocol LoginSwitch: Sendable {
    var state: LoginState { get }
    func set(_ on: Bool) throws
}

public enum LoginState: Sendable {
    case off, on
    /// Registered, but waiting for the owner in System Settings.
    case approve
}

/// What the menu bar app runs: what `catflap serve` runs, in its own process.
/// The isolation check runs first; until it passes no dispatcher exists, so
/// no scheduler is asked for a job (invariant 6). A check that fails later
/// stops every VM. One that only could not reach the internet stops none,
/// starts no job, and runs again by itself.
@MainActor public final class MenuBar<C: Clock> where C.Duration == Duration {
    public struct Parts: Sendable {
        public var supervisor: Supervisor
        public var clock: C
        /// Calls its argument with what it does now, in a few words.
        public var check: @Sendable (_ phase: @escaping @Sendable (String) -> Void) async throws -> CheckReport
        /// Yields at each change of the Mac's network from the call on.
        public var networkChanges: @Sendable () -> AsyncStream<Void>
        public var makeScheduler:
            @Sendable (
                SchedulerSettings, Guest, _ accepts: [String], FreeSlots, _ token: String?,
                _ log: @escaping @Sendable (String) -> Void
            ) throws -> any Scheduler
        public var loadSetup: @Sendable (String) throws -> SetupScript
        public var settingsFile: SettingsFile
        public var token: any TokenStore
        public var login: any LoginSwitch
        public var notifier: any JobNotifier
        /// Starts a fresh copy of the app and ends this one. `afterLoss`
        /// tells the copy a lost VM host caused it.
        public var relaunch: @MainActor (_ afterLoss: Bool) -> Void
        /// When this copy was started after a lost VM host, if it was.
        public var relaunchedAt: Date?
        public var now: @Sendable () -> Date
        /// The Mac's core count, read when the app starts.
        public var hostCores: Int
        public var macBase: MacBase.Parts?
        /// The Linux guests' kernel version, from the app's Info.plist.
        public var kernel: String?
        /// The Mac's computer name, for the Name a first entry starts with.
        public var computerName: String?

        public init(
            supervisor: Supervisor, clock: C,
            check: @escaping @Sendable (_ phase: @escaping @Sendable (String) -> Void) async throws -> CheckReport,
            networkChanges: @escaping @Sendable () -> AsyncStream<Void>,
            makeScheduler:
                @escaping @Sendable (
                    SchedulerSettings, Guest, [String], FreeSlots, String?, @escaping @Sendable (String) -> Void
                ) throws -> any Scheduler,
            loadSetup: @escaping @Sendable (String) throws -> SetupScript, settingsFile: SettingsFile,
            token: any TokenStore, login: any LoginSwitch, notifier: any JobNotifier,
            relaunch: @escaping @MainActor (Bool) -> Void, relaunchedAt: Date? = nil,
            now: @escaping @Sendable () -> Date = { Date() },
            hostCores: Int = ProcessInfo.processInfo.activeProcessorCount, macBase: MacBase.Parts? = nil,
            kernel: String? = nil, computerName: String? = nil
        ) {
            self.kernel = kernel
            self.computerName = computerName
            self.macBase = macBase
            self.hostCores = hostCores
            self.relaunch = relaunch
            self.relaunchedAt = relaunchedAt
            self.now = now
            self.supervisor = supervisor
            self.clock = clock
            self.check = check
            self.networkChanges = networkChanges
            self.makeScheduler = makeScheduler
            self.loadSetup = loadSetup
            self.settingsFile = settingsFile
            self.token = token
            self.login = login
            self.notifier = notifier
        }
    }

    /// VM consoles and Catflap's own lines, in memory only.
    public let logs: LogBook
    public private(set) var settings: Settings
    /// Why the settings file could not be read; the standard settings run meanwhile.
    public private(set) var settingsProblem: String?
    /// Called after every change the menu shows.
    public var changed: () -> Void = {}
    /// Called when a save has worked: the Settings window closes on it.
    public var closeSettings: () -> Void = {}

    private let parts: Parts
    private let announcer: JobAnnouncer
    /// Built and kept only while `settings.macOS` is on.
    public let macBase: MacBase?
    private var macTurn: Task<Void, Never>?
    private var dispatcher: Dispatcher<C>?
    private var running: Task<Void, Never>?
    private var watching: Task<Void, Never>?
    private var state = Dispatcher<C>.State()
    private var check = MenuModel.CheckWord.checking
    private var checkLines: [String] = []
    private var isolationRows: [Isolation.Row] = []
    private var saving = false
    private var checkTask: Task<Void, Never>?
    /// Waits to run the check again after one that could not reach the internet.
    private var retry: Task<Void, Never>?
    private var paused = false
    private var loginFailed = false
    /// Set by `quit`: a check that ends after it starts nothing.
    private var quitting = false
    /// The VM host was lost again soon after a relaunch.
    private var hostLost = false
    private var usage = UsageMeter()
    private var usageTask: Task<Void, Never>?
    private var usageAsked: C.Instant?
    /// One scheduler to make: an entry, its guest and the guest's labels.
    private struct Runner: Equatable {
        var entry: SchedulerSettings
        var guest: Guest
        var accepts: [String]

        /// Equal when GitHub would see the same scale set: labels match without case or order.
        static func == (a: Runner, b: Runner) -> Bool { a.entry == b.entry && a.guest == b.guest && a.labels == b.labels }

        private var labels: Set<String> { Set(([entry.options["name"] ?? ""] + accepts).map { $0.lowercased() }) }
    }

    /// The schedulers the dispatcher runs, with the runner each was made from.
    private var made: [(runner: Runner, scheduler: any Scheduler)] = []
    /// Why an entry has no scheduler, like `example-org: no token`.
    private var unstarted: [String] = []

    /// The token as last read. Nil until the first read starts.
    private enum TokenRead: Equatable {
        case waiting, stored(String), absent
        /// The problem line, like `keychain: access denied`.
        case refused(String)
    }
    private var token: TokenRead?
    private var tokenTask: Task<Void, Never>?
    private let keychain = KeychainQueue()
    /// The waiting line was logged for the read that waits now.
    private var waitLogged = false

    public static var waitingLine: String { "keychain: waiting for permission" }

    /// The VMs' usage is asked at most this often, and only while the menu is open.
    public static var usageEvery: Duration { .seconds(2) }

    /// A check that could not reach the internet runs again after this, if no
    /// network change came first: a captive portal or an outage elsewhere makes none.
    public static var recheckEvery: Duration { .seconds(120) }

    /// A second loss this soon after a relaunch stops relaunching.
    public static var relaunchWindow: TimeInterval { 600 }
    /// The Blocked row for a lost VM host, in the check's style.
    public static var lostLine: String { "FAIL host   lost" }

    public init(_ parts: Parts) {
        self.parts = parts
        let logs = LogBook(system: OSLogSink())
        self.logs = logs
        do {
            settings = try parts.settingsFile.load()
        } catch {
            settings = .standard
            settingsProblem = Offer.cleanLabel("\(error)")
        }
        announcer = JobAnnouncer(notifier: parts.notifier, enabled: settings.notifications) { logs.note($0) }
        macBase = parts.macBase.map { MacBase($0) { logs.note($0) } }
        // So the menu shows a denial before the first job.
        Task { [announcer] in await announcer.refresh() }
    }

    public func model(now: Date = Date()) -> MenuModel {
        let login = parts.login.state
        return MenuModel(
            state: state, running: dispatcher != nil, check: check, checkLines: checkLines, settings: settings,
            configured: configured, unstarted: dispatcher == nil ? [] : unstarted, startsAtLogin: login != .off,
            loginWord: loginFailed ? "Failed" : login == .approve ? "Approve" : nil,
            notifies: settings.notifications && !announcer.denied, used: usage.used, hostCores: parts.hostCores,
            macBase: macBase?.progress, kernel: parts.kernel, macOS: macBase?.version, now: now)
    }

    /// While the menu is open, asks the VM host for the VMs' usage. A closed
    /// menu drops what was read, so it never shows an old number.
    public func menuOpen(_ open: Bool) {
        usageTask?.cancel()
        usageTask = nil
        usage = UsageMeter()
        guard open else { return }
        usageTask = Task { await askUsage() }
    }

    private func askUsage() async {
        let clock = parts.clock
        while !Task.isCancelled {
            if let last = usageAsked {
                let next = last.advanced(by: Self.usageEvery)
                guard (try? await clock.sleep(until: next, tolerance: nil)) != nil else { return }
            }
            usageAsked = clock.now
            guard dispatcher != nil, !state.vms.isEmpty else { continue }
            let readings = await parts.supervisor.usage()
            guard !readings.isEmpty, !Task.isCancelled else { continue }
            usage.add(readings)
            changed()
        }
    }

    /// The check, then the schedulers if it passed.
    public func start() {
        macBase?.onProgress { [weak self] in Task { @MainActor in await self?.macBaseChanged() } }
        recheck()
    }

    /// Runs the check again, unless it runs now. A pass starts the schedulers
    /// if they are not running; a failure stops them and every VM. One that
    /// only could not reach the internet holds new jobs and runs again.
    public func recheck() {
        guard checkTask == nil, !quitting else { return }
        // Only a new process gets a new VM host.
        if hostLost {
            parts.relaunch(false)
            return
        }
        readToken()
        runCheck()
    }

    /// `recheck` without the token's read: a retry must not bring back a
    /// keychain prompt the owner denied.
    private func runCheck() {
        guard checkTask == nil, !quitting, !hostLost else { return }
        retry?.cancel()
        check = .checking
        checkLines = []
        changed()
        // From before the check, so a network that comes up during it counts.
        let changes = parts.networkChanges()
        checkTask = Task {
            let report: CheckReport?
            do {
                report = try await parts.check { phase in Task { @MainActor [weak self] in self?.checkIs(phase) } }
            } catch {
                report = nil
                checkLines = ["\(error)"]
            }
            if let report {
                checkLines = report.failingLines
            }
            isolationRows = report.map(Isolation.rows) ?? Isolation.unchecked(checkLines.first ?? "")
            if parts.supervisor.loss.isLost {
                checkTask = nil
                lost()
                return
            }
            if let report, report.passed {
                check = .passed
                if let dispatcher {
                    await dispatcher.setHeld(false)
                } else if !quitting {
                    startDispatcher(report)
                }
            } else if let report, report.isOffline {
                check = .connecting
                log("the isolation check could not reach the internet; no new job starts")
                for line in checkLines { log(line) }
                await dispatcher?.setHeld(true)
                retry = Task {
                    await nextTry(changes)
                    if !Task.isCancelled { runCheck() }
                }
            } else {
                check = .failed
                log("the isolation check failed; no job runs")
                for line in checkLines { log(line) }
                await stopDispatcher()
            }
            checkTask = nil
            changed()
        }
    }

    /// Returns at the next network change, or after `recheckEvery`.
    private func nextTry(_ changes: AsyncStream<Void>) async {
        let clock = parts.clock
        await withTaskGroup(of: Void.self) { group in
            group.addTask { for await _ in changes { return } }
            group.addTask { try? await clock.sleep(for: Self.recheckEvery) }
            await group.next()
            group.cancelAll()
        }
    }

    /// The menu shows it while it reads Checking, and the log keeps it.
    private func checkIs(_ phase: String) {
        guard check == .checking else { return }
        checkLines = [phase]
        log("isolation check: \(phase)")
        changed()
    }

    /// Waits for the check started last.
    public func checked() async { await checkTask?.value }

    public func setPaused(_ on: Bool) {
        paused = on
        if let dispatcher { Task { await dispatcher.setPaused(on) } }
    }

    public func stop(_ id: UUID) {
        if let dispatcher { Task { await dispatcher.stop(id) } }
    }

    /// A failure shows as Failed beside the switch.
    public func setStartsAtLogin(_ on: Bool) {
        defer { changed() }
        do {
            try parts.login.set(on)
            loginFailed = false
        } catch {
            loginFailed = true
            log("Start at Login: \(error)")
        }
    }

    /// Kept in the settings file. The menu shows it off while macOS denies
    /// notifications; turned on then, it opens their pane of System Settings.
    /// Returns the check for a denial, which a test may wait for.
    @discardableResult public func setNotifications(_ on: Bool) -> Task<Void, Never> {
        defer { changed() }
        settings.notifications = on
        announcer.enabled = on
        // A file that could not be read is the owner's to fix, not ours to overwrite.
        if settingsProblem == nil {
            do { try parts.settingsFile.save(settings) } catch { log("Notifications: \(error)") }
        }
        guard on else { return Task {} }
        let notifier = parts.notifier, announcer = announcer
        return Task {
            if await announcer.refresh() == .denied { notifier.openSettings() }
            changed()
        }
    }

    public var tokenIsSet: Bool {
        if case .stored = token { true } else { false }
    }

    /// Reads the token off the main thread, unless it is in. A read that
    /// waits is joined, so a person sees one prompt. Only the start, Check
    /// Isolation and a save call this: a refused read is not tried again
    /// on its own. Returns the read, which a test may wait for.
    @discardableResult public func readToken() -> Task<Void, Never> {
        if let tokenTask { return tokenTask }
        if case .stored = token { return Task {} }
        token = .waiting
        waitLogged = false
        let store = parts.token
        let task = Task {
            switch await keychain.run({ try store.token() }) {
            case .success(let t?): token = .stored(t)
            case .success(nil): token = .absent
            case .failure(let error):
                let line = error is KeychainDenied ? "keychain: access denied" : "\(error)"
                token = .refused(line)
                log(line)
            }
            tokenTask = nil
            await tokenAnswered()
        }
        tokenTask = task
        return task
    }

    /// A running dispatcher gets the schedulers the answer allows.
    private func tokenAnswered() async {
        if let dispatcher {
            let (setup, schedulers) = build(settings, keeping: made)
            await dispatcher.apply(settings, setup: setup, schedulers: schedulers)
        }
        changed()
    }

    /// Save does something: the form is complete, differs from what is
    /// saved, and no save is running.
    public func canSave(_ form: SettingsForm) -> Bool { !saving && form.isComplete && form.differs(from: settings) }

    public var isolation: Isolation { Isolation(rows: isolationRows, checking: check == .checking) }

    /// A GitHub scheduler gets no job without the token. One that waits for
    /// the keychain reads Connecting with the reason.
    private var configured: Bool { settings.schedulers.contains { $0.kind != "github" || token != .absent } }

    /// The Settings window's form for what is saved now.
    public func form() -> SettingsForm {
        SettingsForm(settings, tokenStored: tokenIsSet, machine: GitHubTarget.machineName(parts.computerName))
    }

    /// Checks and saves the form, and stores a typed token. Nothing is stored
    /// unless all of it passes. New VMs get the new settings; no VM that runs
    /// or starts is stopped or resized. Only a scheduler whose entry or labels changed
    /// starts again, or every one if the token changed. Returns once the
    /// dispatcher has them, so an offer taken after Save gets them, and only
    /// then asks the window to close.
    public func save(_ form: SettingsForm) async throws {
        saving = true
        defer { saving = false }
        let typed = form.token.typed
        let token = Data(typed.utf8)
        let parsed = typed.isEmpty ? nil : try? readGitHubToken(token)
        if !typed.isEmpty, parsed == nil { throw NotAToken() }
        let new = try form.settings(over: settings)
        try parts.settingsFile.save(new)
        if let parsed {
            // After a read that waits, so its older answer cannot overwrite this one.
            await tokenTask?.value
            let store = parts.token
            try await keychain.run { try store.set(token) }.get()
            self.token = .stored(parsed)
        } else {
            readToken()
        }
        let restart =
            new.schedulers != settings.schedulers || new.macOS != settings.macOS || new.macOSGPU != settings.macOSGPU
            || runners(new) != runners(settings) || !typed.isEmpty
        // Off at once; on only once the check has passed, as at start.
        macBase?.want(xcode: new.macOSXcode)
        if new.macOS != settings.macOS, !new.macOS || dispatcher != nil {
            turnMacBase(new.macOS)
        } else if new.macOS, new.macOSXcode != settings.macOSXcode, dispatcher != nil {
            turnMacBase(true, again: true)
        }
        settings = new
        settingsProblem = nil
        changed()
        if let dispatcher {
            if restart {
                let (setup, schedulers) = build(new, keeping: typed.isEmpty ? made : [])
                await dispatcher.apply(new, setup: setup, schedulers: schedulers)
            } else {
                await dispatcher.apply(new, setup: try? new.setup.map(parts.loadSetup), schedulers: nil)
            }
        }
        closeSettings()
    }

    /// Stops every VM, and returns once all have ended or `limit` has passed,
    /// whichever is first. What is still pending ends with the process: the
    /// VM host stops its VMs when the app goes, and the next start sweeps.
    public func quit(within limit: Duration) async {
        willQuit()
        let done = OneShot<Void>(), stopped = Flag()
        let announcer = announcer, logs = logs
        let macBase = macBase
        Task {
            await macBase?.stop()
            await stopDispatcher()
            await announcer.drain()
            stopped.set()
            done.set(.success(()))
        }
        Task.detached {
            try? await Task.sleep(for: limit)
            if !stopped.isSet { logs.note("quit: \(limit) passed; what has not stopped ends with the app") }
            done.set(.success(()))
        }
        _ = try? await done.value()
    }

    /// Marks the quit at once, before `quit` gets to run: from now nothing
    /// starts and no fresh copy is opened.
    public func willQuit() {
        quitting = true
        checkTask?.cancel()
        retry?.cancel()
    }

    /// What to do once opening a fresh copy has finished.
    public enum RelaunchEnd: Equatable, Sendable {
        /// The fresh copy runs: this one quits.
        case endThisCopy
        /// A person quit meanwhile: the fresh copy is told to quit too.
        case endNewCopy
        /// Nothing opened: this copy stays, Blocked if it was not quitting.
        case stay
    }

    /// `opened` is whether the fresh copy started.
    public func relaunchOpened(_ opened: Bool) -> RelaunchEnd {
        if quitting { return opened ? .endNewCopy : .stay }
        guard opened else {
            log("a fresh copy could not be opened; no job runs")
            blockLost()
            return .stay
        }
        return .endThisCopy
    }

    /// Blocked with the lost-host row. The host's own dead-man ends its VMs.
    private func blockLost() {
        hostLost = true
        check = .failed
        checkLines = [Self.lostLine]
        isolationRows = Isolation.unchecked(Self.lostLine)
        changed()
    }

    private func log(_ line: String) { logs.note(line) }

    /// In the order asked: a save that turns it off and on again ends on.
    /// `again`: a refresh now, for a change in what the base holds.
    private func turnMacBase(_ on: Bool, again: Bool = false) {
        guard let macBase else { return }
        macTurn = Task { [previous = macTurn] in
            await previous?.value
            if again { await macBase.stop() }
            await macBase.turn(on)
        }
    }

    /// A sealed base starts the macOS runners, and none stops them.
    private func macBaseChanged() async {
        if let dispatcher, (macBase?.ready ?? false) != macRunning {
            let (setup, schedulers) = build(settings, keeping: made)
            await dispatcher.apply(settings, setup: setup, schedulers: schedulers)
        }
        changed()
    }

    /// Every dispatcher's, so a scheduler made before it reads its slots.
    private let slots = FreeSlots()

    /// Whether the dispatcher was last given the macOS runners.
    private var macRunning = false

    /// Each entry, and while a macOS base is sealed each GitHub entry's
    /// macOS runners: `<name>-macos`, and `<name>-macos-gpu` if that is on.
    private func runners(_ settings: Settings) -> [Runner] {
        let guests: [Guest] =
            settings.macOS && macBase?.ready == true ? (settings.macOSGPU ? [.macOS, .macOSGPU] : [.macOS]) : []
        return settings.schedulers.flatMap { s -> [Runner] in
            guard s.kind == "github", let name = s.options["name"] else { return [Runner(entry: s, guest: .linux, accepts: [])] }
            return [Runner(entry: s, guest: .linux, accepts: settings.labels.linux)]
                + guests.map { g in
                    var mac = s
                    mac.options["name"] = name + g.suffix
                    return Runner(entry: mac, guest: g, accepts: settings.labels[g])
                }
        }
    }

    /// Waits for the last turn of the macOS base.
    public func macBaseTurned() async { await macTurn?.value }

    /// The Mac has the Xcode a base can copy.
    public var macHasXcode: Bool { macBase?.hasXcode ?? false }

    /// A scheduler in `keeping` made from an equal entry goes on; the rest
    /// are made. One that cannot be made is left out, with a log line and
    /// its problem in `unstarted`.
    private func build(
        _ settings: Settings, keeping: [(runner: Runner, scheduler: any Scheduler)] = []
    ) -> (SetupScript?, [any Scheduler]) {
        made = []
        let setup: SetupScript?
        do { setup = try settings.setup.map(parts.loadSetup) } catch {
            log("no scheduler runs: \(error)")
            unstarted = settings.schedulers.map { "\($0.entryName): no setup script" }
            return (nil, [])
        }
        unstarted = []
        var keeping = keeping
        let logs = logs
        // Until the keychain answers, no GitHub scheduler is made: one line says why.
        let waits: String?
        switch token {
        case .waiting?, nil: waits = Self.waitingLine
        case .refused(let line)?: waits = line
        case .stored?, .absent?: waits = nil
        }
        if let waits, settings.schedulers.contains(where: { $0.kind == "github" }) {
            unstarted.append(waits)
            if waits == Self.waitingLine && !waitLogged {
                waitLogged = true
                log(waits)
            }
        }
        let value: String? = if case .stored(let t) = token { t } else { nil }
        let runners = runners(settings)
        macRunning = runners.contains { $0.guest.isMac }
        for runner in runners {
            let (s, guest) = (runner.entry, runner.guest)
            if let i = keeping.firstIndex(where: { $0.runner == runner }) {
                made.append(keeping.remove(at: i))
                continue
            }
            if s.kind == "github", waits != nil { continue }
            do {
                let scheduler = try parts.makeScheduler(s, guest, runner.accepts, slots, value) { logs.note($0) }
                made.append((runner, guest.isMac ? GuestScheduler(scheduler, guest: guest) : scheduler))
            } catch {
                log("a scheduler was left out: \(error)")
                unstarted.append("\(s.entryName): \(s.kind == "github" && value == nil ? "no token" : "cannot start")")
            }
        }
        return (setup, made.map(\.scheduler))
    }

    private func startDispatcher(_ report: CheckReport) {
        macBase?.want(xcode: settings.macOSXcode)
        if settings.macOS { turnMacBase(true) }
        let (setup, schedulers) = build(settings)
        let logs = logs, announcer = announcer
        let d = Dispatcher(
            supervisor: parts.supervisor, settings: settings, setup: setup, schedulers: schedulers,
            clock: parts.clock, check: { report }, log: { logs.note($0) },
            output: { logs.feed($0, $1) }, ended: { logs.end($0) }, announce: { announcer.announce($0) }, slots: slots)
        dispatcher = d
        let paused = paused
        let loss = parts.supervisor.loss
        running = Task {
            await d.setPaused(paused)
            do { try await d.run() } catch { logs.note("\(error)") }
            // The dispatcher has ended every job on the lost host as failed.
            if loss.isLost { lost() }
        }
        watching = Task {
            for await s in d.states {
                for vm in s.vms { logs.name(vm.id, vm.label) }
                state = s
                changed()
            }
        }
    }

    /// The app cannot end a lost VM host; its own exit does. So it starts a
    /// fresh copy, unless this copy is one started for a loss under
    /// `relaunchWindow` ago: then it shows Blocked and runs nothing.
    private func lost() {
        guard !quitting else { return }
        dispatcher = nil
        running = nil
        clearRows()
        if let at = parts.relaunchedAt, (0..<Self.relaunchWindow).contains(parts.now().timeIntervalSince(at)) {
            log("the VM host was lost again soon after a relaunch; no job runs")
            blockLost()
        } else {
            log("the VM host was lost; starting a fresh copy")
            parts.relaunch(true)
        }
    }

    private func stopDispatcher() async {
        guard let running else { return }
        running.cancel()
        await running.value
        await watching?.value
        dispatcher = nil
        self.running = nil
        clearRows()
        changed()
    }

    private func clearRows() {
        state.vms = []
        state.queued = []
        state.building = false
        state.connections = []
    }
}

/// With no argument, or the `-psn_` one Finder may add, the executable is the
/// menu bar app. Any other argument goes to the tool, so `--help` gets usage.
public func startsMenuBarApp(_ arguments: [String]) -> Bool {
    arguments.first.map { $0.hasPrefix("-psn_") } ?? true
}

/// Tells the next copy of the app that it was started for a lost VM host,
/// and when. macOS drops the arguments of an app a sandboxed app opens, so it
/// is a file in the container's temporary folder that the next copy reads and
/// deletes at launch. It holds only the time.
public struct RelaunchNote: Sendable {
    public var url: URL

    public init(url: URL) { self.url = url }

    public static func inContainer() -> RelaunchNote {
        RelaunchNote(url: FileManager.default.temporaryDirectory.appending(path: "relaunched"))
    }

    /// `afterLoss` false marks a relaunch the owner asked for.
    public func write(afterLoss: Bool, at: Date) throws {
        let seconds = afterLoss ? Int(at.timeIntervalSince1970) : 0
        try Data(String(seconds).utf8).write(to: url, options: .atomic)
    }

    /// Nil if this copy was not relaunched. Deletes the note.
    public func take() -> (afterLoss: Bool, at: Date)? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        try? FileManager.default.removeItem(at: url)
        guard let seconds = Int(String(decoding: data, as: UTF8.self)) else { return nil }
        return (seconds > 0, Date(timeIntervalSince1970: TimeInterval(seconds)))
    }
}

/// Whether a quit first stops the VMs, up to 15 s. Only a person's quit
/// waits. A log out, restart or shutdown, named by the quit event's
/// `kAEQuitReason`, ends at once: the session takes the VM host and its VMs
/// with it, and the next start sweeps.
public func quitWaits(reason: UInt32?) -> Bool {
    guard let reason else { return true }
    return !sessionEnds.contains(reason)
}

/// kAELogOut, kAEReallyLogOut, kAEShowRestartDialog, kAERestart,
/// kAEShowShutdownDialog, kAEShutDown.
private let sessionEnds: Set<UInt32> = Set(["logo", "rlgo", "rrst", "rest", "rsdn", "shut"].map(fourCharCode))

func fourCharCode(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }
