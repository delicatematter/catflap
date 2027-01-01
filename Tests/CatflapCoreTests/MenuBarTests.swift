import AppKit
import Foundation
import os
import Testing

@testable import CatflapCore
@testable import CatflapHost
@testable import CatflapShared
@testable import CatflapMenu

let fakeToken = "ghp_" + String(repeating: "Fake0", count: 8)

/// A token store in memory: no test touches the keychain. It can hold a
/// read, as an unanswered keychain prompt does, or refuse it, as Deny does.
final class MemoryToken: TokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    private var gate: DispatchSemaphore?
    private var count = 0
    private var onMain = false
    private var refusing = false
    var stored: String? { lock.withLock { value } }
    /// Reads started so far.
    var reads: Int { lock.withLock { count } }
    /// Whether a read ran on the main thread.
    var readOnMain: Bool { lock.withLock { onMain } }
    var refuses: Bool {
        get { lock.withLock { refusing } }
        set { lock.withLock { refusing = newValue } }
    }

    /// Reads from now wait until `release`.
    func hold() { lock.withLock { gate = DispatchSemaphore(value: 0) } }

    /// Answers the read that waits; later reads answer at once.
    func release() { lock.withLock { defer { gate = nil }; return gate }?.signal() }

    func token() throws -> String? {
        let gate = lock.withLock {
            count += 1
            onMain = onMain || Thread.isMainThread
            return gate
        }
        gate?.wait()
        return try lock.withLock {
            if refusing { throw KeychainDenied() }
            return value
        }
    }

    func set(_ input: Data) throws {
        let t = try readGitHubToken(input)
        lock.withLock { value = t }
    }
    func remove() throws -> Bool { lock.withLock { defer { value = nil }; return value != nil } }
}

/// A notifier that posts nothing real: it records the bodies, and plays
/// macOS's permission with `status` and the owner's answer with `answer`.
final class FakeNotifier: JobNotifier, @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [String] = []
    private var current = NotificationPermission.allowed
    private var allows = true
    private var asked = 0
    private var refusing = false
    private var opens = 0
    var posted: [String] { lock.withLock { bodies } }
    var settingsOpened: Int { lock.withLock { opens } }
    var asks: Int { lock.withLock { asked } }
    var status: NotificationPermission {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
    /// What the owner picks when asked.
    var answer: Bool {
        get { lock.withLock { allows } }
        set { lock.withLock { allows = newValue } }
    }
    /// Every post throws, as macOS can.
    var refuses: Bool {
        get { lock.withLock { refusing } }
        set { lock.withLock { refusing = newValue } }
    }
    private var delay: Duration = .zero
    /// How long each post takes, so a test can see quit wait for the posts.
    var postTime: Duration {
        get { lock.withLock { delay } }
        set { lock.withLock { delay = newValue } }
    }
    func permission() async -> NotificationPermission { status }
    func ask() async throws -> Bool {
        lock.withLock {
            asked += 1
            current = allows ? .allowed : .denied
            return allows
        }
    }
    func post(_ body: String) async throws {
        try? await Task.sleep(for: postTime)
        if refuses { throw NSError(domain: "UNErrorDomain", code: 1, userInfo: [NSLocalizedDescriptionKey: "not allowed"]) }
        lock.withLock { bodies.append(body) }
    }
    func openSettings() { lock.withLock { opens += 1 } }
}

/// Log lines a test collects.
final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    var all: [String] { lock.withLock { lines } }
    func add(_ line: String) { lock.withLock { lines.append(line) } }
}

final class FakeLogin: LoginSwitch, @unchecked Sendable {
    private let lock = NSLock()
    private var current = LoginState.off
    /// What `set(true)` leads to; nil throws.
    var onTurnsTo: LoginState? = .on
    var state: LoginState { lock.withLock { current } }
    func set(_ on: Bool) throws {
        guard let next = on ? onTurnsTo : .off else { throw CatflapError("not allowed") }
        lock.withLock { current = next }
    }
}

/// Check results a test hands out one at a time; with none left, `check` waits.
final class Checks: @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [CheckReport] = []
    private var waiter: CheckedContinuation<CheckReport, Never>?
    private var error: (any Error)?
    /// The next check throws it.
    func fail(_ e: any Error) { lock.withLock { error = e } }
    func throwIfFailing() throws {
        if let e = lock.withLock({ defer { error = nil }; return error }) { throw e }
    }
    /// A check is running and waits for its report.
    var waiting: Bool { lock.withLock { waiter != nil } }

    func add(_ report: CheckReport) {
        let w = lock.withLock { () -> CheckedContinuation<CheckReport, Never>? in
            if let w = waiter {
                waiter = nil
                return w
            }
            queue.append(report)
            return nil
        }
        w?.resume(returning: report)
    }

    func next() async -> CheckReport {
        await withCheckedContinuation { c in
            let ready = lock.withLock { () -> CheckReport? in
                if !queue.isEmpty { return queue.removeFirst() }
                waiter = c
                return nil
            }
            if let ready { c.resume(returning: ready) }
        }
    }
}

/// A Mac's network that changes when a test says so.
final class FakeNetwork: Sendable {
    private let open = OSAllocatedUnfairLock(initialState: [AsyncStream<Void>.Continuation]())
    func changes() -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { c in open.withLock { $0.append(c) } }
    }
    func change() { open.withLock { $0 }.forEach { $0.yield() } }
}

/// A menu bar app over the fake engine, with one stand-in scheduler made
/// fresh each time the settings start one.
@MainActor final class Bar {
    /// Every scheduler the settings started, in order.
    final class Made: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [FakeScheduler] = []
        private var _names: [String] = []
        private var _accepts: [[String]] = []
        private var _groups: [String?] = []
        var all: [FakeScheduler] { lock.withLock { list } }
        /// Each made scheduler's labels besides its name.
        var accepts: [[String]] { lock.withLock { _accepts } }
        /// Each made scheduler's `group` option.
        var groups: [String?] { lock.withLock { _groups } }
        /// Each made scheduler's runner name and guest, as "name guest".
        var names: [String] { lock.withLock { _names } }
        func add(_ s: FakeScheduler, _ entry: SchedulerSettings, guest: Guest, accepts: [String]) {
            lock.withLock {
                list.append(s)
                _accepts.append(accepts)
                _groups.append(entry.options["group"])
                _names.append("\(entry.options["name"] ?? "") \(guest.rawValue)")
            }
        }
    }

    @MainActor final class Relaunches {
        var afterLoss: [Bool] = []
    }

    let fixture: Fixture
    let engine: FakeEngine
    let macEngine = FakeMacEngine()
    let macSource = FakeSource()
    let xcode = FakeXcode()
    let baker: FakeBaker
    let supervisor: Supervisor
    let relaunches = Relaunches()
    let clock = ManualClock()
    let checks = Checks()
    let network = FakeNetwork()
    let token = MemoryToken()
    let login = FakeLogin()
    let notifier = FakeNotifier()
    let file: SettingsFile
    let bar: MenuBar<ManualClock>
    private let schedulers = Made()
    var made: [FakeScheduler] { schedulers.all }
    var madeNames: [String] { schedulers.names }
    var madeAccepts: [[String]] { schedulers.accepts }
    var madeGroups: [String?] { schedulers.groups }
    var scheduler: FakeScheduler { made.last! }

    init(
        engine: FakeEngine = FakeEngine(hang: true), maxVMs: Int = 2,
        grace: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        relaunchedAt: Date? = nil, hostNow: @escaping @Sendable () -> Duration = Deadlines.uptime,
        host: (any VMHost)? = nil, checkLeftovers: Bool = false, connects: Bool = true, github: StandInGitHub? = nil,
        macOS: Bool = false, computerName: String? = nil
    ) throws {
        let fixture = try Fixture()
        self.fixture = fixture
        self.engine = engine
        baker = FakeBaker(engine: macEngine)
        supervisor =
            host.map {
                var s = Supervisor(host: $0, relay: fixture.relay, hostBundle: fixture.root, grace: grace)
                s.freeDisk = { Space.plenty }
                return s
            } ?? fixture.supervisor(engine, mac: macEngine, grace: grace, now: hostNow)
        file = SettingsFile(url: fixture.root.appending(path: "settings.json"))
        try file.save(
            Settings(
                image: "alpine:3", command: ["true"], cpus: 3, memoryGiB: 5, diskGiB: 1, maxVMs: maxVMs,
                schedulers: [SchedulerSettings(kind: "github", options: ["organization": "example", "name": "cats"])],
                macOS: macOS))
        let checks = checks, schedulers = schedulers, relaunches = relaunches, supervisor = supervisor, notifier = notifier
        let clock = clock, network = network
        // With a stand-in GitHub, the settings' entry is a real GitHub scheduler against it.
        let target = try github?.target(name: "cats")
        bar = MenuBar(
            .init(
                supervisor: supervisor, clock: clock,
                check: { phase in
                    phase("Testing a Linux VM")
                    try checks.throwIfFailing()
                    var report = await checks.next()
                    // As the real check reads them, after its own VM.
                    if checkLeftovers { report.leftovers = try await supervisor.leftovers() }
                    return report
                },
                networkChanges: { network.changes() },
                makeScheduler: { entry, guest, accepts, slots, _, log in
                    if let github, let target {
                        return GitHubScheduler(
                            target: target, token: github.pat, freeSlots: { slots.free(guest) }, clock: clock,
                            pollGap: .zero, memory: ScaleSetMemory(file: nil), log: log)
                    }
                    let s = FakeScheduler(connects: connects)
                    schedulers.add(s, entry, guest: guest, accepts: accepts)
                    return s
                },
                loadSetup: { _ in throw CatflapError("no setup scripts here") }, settingsFile: file, token: token,
                login: login, notifier: notifier, relaunch: { relaunches.afterLoss.append($0) }, relaunchedAt: relaunchedAt, hostCores: 16,
                macBase: MacBase.Parts(
                    supervisor: supervisor, source: macSource, baker: baker, script: "bake",
                    sleep: { try await Task.sleep(for: $0) }, xcode: xcode, probe: { _ in [] }), computerName: computerName))
    }

    func model() -> MenuModel { bar.model() }

    /// The VM host's macOS store.
    var macFiles: [String] {
        [fixture.root.appending(path: "macos"), fixture.macImages]
            .flatMap { (try? FileManager.default.contentsOfDirectory(atPath: $0.path)) ?? [] }.sorted()
    }

    /// The VM host stops answering, as its grace would decide.
    func loseHost() { supervisor.loss.lose(supervisor.host) }

    var jobBoots: [FakeEngine.Boot] { engine.boots.filter { $0.mode == "run" } }

    /// Catflap's own lines.
    var noted: [String] { bar.logs.entries.first { $0.id == LogBook.catflap }?.lines ?? [] }

    func shutDown() async {
        await bar.quit(within: .seconds(30))
        fixture.remove()
    }
}

/// The two amounts of a job's `usage` line.
extension MenuModel.VMRow {
    var cpu: MenuModel.Amount? { details.first { $0.key == .usage }?.amounts.first }
    var memory: MenuModel.Amount? { details.first { $0.key == .usage }?.amounts.last }
}

@MainActor func until(sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async throws {
    for _ in 0..<150 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(100))
    }
    Issue.record("condition not met in 15s", sourceLocation: sourceLocation)
}

extension VMSuites {
    @MainActor @Suite struct MenuBarTests {
        @Test func theMenuShowsWaitingForJobsRunningVMsTheirTotalsAndRecentJobs() async throws {
            let b = try Bar()
            try b.token.set(Data(fakeToken.utf8))
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 && b.scheduler.asked == 1 }
            var m = b.model()
            try await until { b.model().word == .waiting }
            m = b.model()
            #expect(m.glyph == .flap)
            #expect(m.vms.isEmpty && m.totals == nil && m.recent.isEmpty)
            #expect(m.check == .passed)
            #expect(m.actions.map(\.rawValue) == ["Pause", "Start at Login", "Notifications", "Check Isolation", "Logs", "Settings…", "Quit Catflap"])

            b.scheduler.add("1", label: "repo · build")
            b.scheduler.add("2", label: "repo · test")
            try await until { b.model().vms.count == 2 }
            m = b.model()
            #expect(m.word == .running)
            #expect(m.glyph == .cat(2))
            #expect(m.vms.map(\.label) == ["repo · build", "repo · test"])
            #expect(m.vms.allSatisfy { $0.cpu == .init(text: "3 cpu", fraction: nil) && $0.memory?.text == "5 GB memory" })
            #expect(m.totals?.cpu == .init(text: "0.0 of 6 cores", fraction: 0), "no reading yet: zero used, empty meter")
            #expect(m.totals?.memory == .init(text: "0.0 of 10 GB", fraction: 0))

            b.bar.stop(m.vms[0].id)
            try await until { b.model().vms.count == 1 }
            m = b.model()
            #expect(m.glyph == .cat(1))
            #expect(m.totals?.cpu.text == "0.0 of 6 cores")
            #expect(m.recent.map(\.label) == ["repo · build"])
            #expect(m.recent.first?.mark == .stopped && m.recent.first?.note == "Stopped")
            #expect(b.scheduler.ending("1") == .stopped)
            await b.shutDown()
        }

        @Test func anOpenMenuShowsUseOverGivenAskedAtMostEveryTwoSeconds() async throws {
            let hostClock = OSAllocatedUnfairLock(initialState: Duration.zero)
            let b = try Bar(hostNow: { hostClock.withLock { $0 } })
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            b.scheduler.add("1", label: "repo · build")
            // Running: its two limits sleep on the clock.
            try await until { b.jobBoots.count == 1 && b.clock.sleeping == 2 }
            let vm = b.engine.machines.last!
            let sleepers = b.clock.sleeping
            #expect(vm.usageReads == 0, "nothing is asked while the menu is closed")
            #expect(b.model().vms[0].cpu == .init(text: "3 cpu", fraction: nil))

            vm.counted = (.seconds(4), 1 << 30)
            b.bar.menuOpen(true)
            try await until { b.model().vms[0].memory?.text == "1.0/5 GB memory" }
            #expect(b.model().vms[0].cpu?.text == "3 cpu", "one reading gives no time to divide by")

            vm.counted = (.seconds(7), 3 << 29)
            try await until { b.clock.sleeping == sleepers + 1 }
            b.clock.advance(by: .seconds(1))
            try await until { b.clock.sleeping == sleepers + 1 }
            #expect(vm.usageReads == 1, "no second ask before two seconds have passed")
            b.clock.advance(by: .seconds(1))
            try await until { b.model().vms[0].memory?.text == "1.5/5 GB memory" }
            #expect(b.model().vms[0].cpu?.text == "3 cpu", "the host's clock did not move: no time to divide by")

            vm.counted = (.seconds(10), 3 << 29)
            hostClock.withLock { $0 = .seconds(2) }
            b.clock.advance(by: .seconds(2))
            try await until { b.model().vms[0].cpu?.text == "1.5/3 cpu" }
            #expect(b.model().vms[0].cpu?.fraction == 0.5)
            #expect(b.model().vms[0].memory == .init(text: "1.5/5 GB memory", fraction: 0.3))

            vm.counted = (.seconds(30), 6 << 30)
            hostClock.withLock { $0 = .seconds(4) }
            b.clock.advance(by: .seconds(2))
            try await until { b.model().vms[0].cpu?.text == "3.0/3 cpu" }
            #expect(b.model().vms[0].memory?.text == "5.0/5 GB memory", "use is bounded by what was given")

            b.bar.menuOpen(false)
            #expect(b.model().vms[0].cpu?.text == "3 cpu", "a closed menu keeps no reading")
            let reads = vm.usageReads
            b.bar.menuOpen(true)
            try await until { b.clock.sleeping == sleepers + 1 }
            #expect(vm.usageReads == reads, "reopening does not ask sooner")
            b.bar.menuOpen(false)
            // Lets a task the close started run to its first wait.
            await Task.yield()
            #expect(b.clock.sleeping == sleepers, "a closed menu has no ask waiting")
            b.clock.advance(by: .seconds(2))
            await Task.yield()
            #expect(vm.usageReads == reads, "nothing asks once the menu is closed")
            await b.shutDown()
        }

        @Test func aUsageAskTheHostNeverAnswersKeepsTheGivenAmountsAndTheHost() async throws {
            let host = StuckHost(stuck: [.usage])
            let b = try Bar(host: host)
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            b.scheduler.add("1")
            try await until { host.boots == 1 && b.clock.sleeping == 2 }
            b.bar.menuOpen(true)
            // Given up within the bound, the menu waits for its next ask.
            try await until { host.usageAsks == 1 && b.clock.sleeping == 3 }
            #expect(b.model().vms.map(\.cpu?.text) == ["3 cpu"])
            #expect(!b.supervisor.loss.isLost && host.abandoned == 0)
            #expect(b.relaunches.afterLoss.isEmpty && b.scheduler.ending("1") == nil, "the job still runs")
            b.bar.menuOpen(false)
            await b.shutDown()
        }

        @Test func aJobThatHitsItsLimitShowsTimeoutAndOneThatExitsZeroShowsNoNote() async throws {
            let b = try Bar()
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            b.scheduler.add("1", label: "slow")
            try await until { b.jobBoots.count == 1 && b.clock.sleeping == 2 }
            b.clock.advance(by: .seconds(5 * 60))
            try await until { !b.model().recent.isEmpty }
            #expect(b.model().recent.first?.note == "Timeout")
            #expect(b.model().recent.first?.mark == .failed)
            await b.shutDown()

            let ok = try Bar(engine: FakeEngine(console: "catflap-exit 0\n"))
            ok.checks.add(.fake(passing: true))
            ok.bar.start()
            try await until { ok.made.count == 1 }
            ok.scheduler.givesResults = false
            ok.scheduler.add("1", label: "quick")
            try await until { !ok.model().recent.isEmpty }
            #expect(ok.model().recent.first?.mark == .passed)
            #expect(ok.model().recent.first?.note == nil)
            await ok.shutDown()
        }

        @Test func pauseTakesNoNewOfferAndRunningVMsGoOn() async throws {
            let b = try Bar()
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            b.scheduler.add("1")
            try await until { b.model().vms.count == 1 && b.scheduler.asked == 2 }
            b.bar.setPaused(true)
            try await until { b.model().word == .paused }
            #expect(b.model().actions.first == .resume)
            #expect(b.model().glyph == .cat(1))
            b.scheduler.add("2")
            try await Task.sleep(for: .milliseconds(300))
            #expect(b.jobBoots.count == 1, "no new offer is taken while paused")
            #expect(b.model().vms.count == 1 && b.scheduler.ending("1") == nil, "the running VM goes on")

            b.bar.setPaused(false)
            try await until { b.jobBoots.count == 2 }
            #expect(b.model().word == .running)
            await b.shutDown()
        }

        @Test func whileTheCheckHasNotPassedNoSchedulerStartsAndTheMenuShowsWhatAnswered() async throws {
            let b = try Bar()
            b.bar.start()
            try await Task.sleep(for: .milliseconds(200))
            #expect(b.model().word == .checking && b.model().check == .checking)
            #expect(b.model().glyph == .flap, "no dot until the check has failed")
            #expect(!b.model().actions.contains(.pause))
            #expect(b.made.isEmpty)

            b.checks.add(.fake(passing: false))
            try await until { b.model().check == .failed }
            try await until { b.model().word == .blocked && b.noted.contains("the isolation check failed; no job runs") }
            // Room for a scheduler or VM that must not start.
            try await Task.sleep(for: .milliseconds(300))
            let m = b.model()
            #expect(m.word == .blocked)
            #expect(m.glyph == .blocked)
            #expect(m.checkLines == ["FAIL guest  config:write accepted"], "as catflap check prints it")
            #expect(b.noted.contains("the isolation check failed; no job runs"))
            #expect(!m.actions.contains(.pause))
            #expect(b.made.isEmpty, "no scheduler was made")
            #expect(b.engine.boots.isEmpty, "no VM started, not even a prep VM")
            await b.shutDown()
        }

        @Test func checkIsolationDuringAJobDoesNotCallItsRelayALeftover() async throws {
            let b = try Bar(checkLeftovers: true)
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            b.scheduler.add("1")
            try await until { b.jobBoots.count == 1 && b.clock.sleeping == 2 }
            b.checks.add(.fake(passing: true))
            b.bar.recheck()
            await b.bar.checked()
            #expect(b.model().check == .passed)
            #expect(b.model().vms.count == 1 && b.scheduler.ending("1") == nil, "the job still runs")
            await b.shutDown()
        }

        @Test func aCheckThatFailsLaterStopsEveryVM() async throws {
            let b = try Bar()
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            b.scheduler.add("1")
            b.scheduler.add("2")
            try await until { b.jobBoots.count == 2 }
            b.checks.add(.fake(passing: false))
            b.bar.recheck()
            try await until { b.model().word == .blocked && b.scheduler.ended.count == 2 }
            #expect(b.scheduler.ending("1") == .stopped && b.scheduler.ending("2") == .stopped)
            #expect(b.model().vms.isEmpty)
            #expect(b.model().glyph == .blocked)
            await b.shutDown()
        }

        @Test func aCheckThatCannotReachTheInternetStopsNoJobStartsNoneAndRunsAgain() async throws {
            let b = try Bar(maxVMs: 1)
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            b.scheduler.add("1")
            try await until { b.jobBoots.count == 1 && b.model().word == .running }

            b.checks.add(.offline)
            b.bar.recheck()
            await b.bar.checked()
            try await until { b.model().word == .connecting }
            #expect(b.model().check == .connecting && b.model().glyph == .cat(1))
            #expect(b.model().checkLines == ["FAIL public github.com:443 timeout", "FAIL public api.github.com:443 refused"])
            #expect(StatusMenu.entries(b.model()).map(\.key).contains("check FAIL public github.com:443 timeout"))
            #expect(b.model().vms.count == 1 && b.scheduler.ending("1") == nil, "the job still runs")

            // A free slot and a waiting job, and still none starts, also while the next check runs.
            b.scheduler.add("2")
            b.bar.stop(b.model().vms[0].id)
            try await until { b.scheduler.ending("1") == .stopped }
            b.network.change()
            try await until { b.checks.waiting }
            try await Task.sleep(for: .milliseconds(300))
            #expect(b.jobBoots.count == 1 && b.model().word == .connecting)

            b.checks.add(.fake(passing: true))
            try await until { b.jobBoots.count == 2 }
            #expect(b.model().check == .passed && b.made.count == 1)
            await b.shutDown()
        }

        @Test func aJobThatWaitsForASlotDoesNotStartWhileTheCheckCannotReachTheInternet() async throws {
            let b = try Bar(maxVMs: 2)
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            b.scheduler.add("1")
            try await until { b.jobBoots.count == 1 && b.scheduler.asked == 2 }
            // The ask is out; with the cap lowered its offer waits for a slot.
            var form = b.bar.form()
            form.maxVMs = 1
            try await b.bar.save(form)
            b.scheduler.add("2")
            try await until { b.model().vms.map(\.word).contains(.queued) }
            b.checks.add(.offline)
            b.bar.recheck()
            try await until { b.model().word == .connecting }
            b.bar.stop(b.model().vms[0].id)
            try await until { b.scheduler.ending("1") == .stopped }
            try await Task.sleep(for: .milliseconds(300))
            #expect(b.jobBoots.count == 1, "the slot is free, and the job waits")
            b.checks.add(.fake(passing: true))
            b.network.change()
            try await until { b.jobBoots.count == 2 }
            await b.shutDown()
        }

        @Test func aStartWithNoNetworkWaitsForItAndThenStartsTheSchedulers() async throws {
            let b = try Bar()
            b.token.refuses = true
            b.checks.add(.offline)
            b.bar.start()
            try await until { b.model().word == .connecting }
            #expect(b.model().glyph == .flap && !b.model().actions.contains(.pause))
            #expect(StatusMenu.entries(b.model()).map(\.key).contains("check FAIL public github.com:443 timeout"))
            #expect(b.made.isEmpty && b.engine.boots.isEmpty, "nothing starts")

            // No event: the timer. Still offline, then the network changes during the check.
            try await until { b.clock.sleeping(due: .seconds(120)) == 1 }
            b.clock.advance(by: .seconds(120))
            try await until { b.checks.waiting }
            b.network.change()
            b.checks.add(.offline)
            try await until { b.checks.waiting }
            #expect(b.made.isEmpty)
            #expect(b.token.reads == 1, "a retry does not ask for the token again")
            b.checks.add(.fake(passing: true))
            try await until { b.model().check == .passed && b.model().actions.contains(.pause) }
            await b.shutDown()
        }

        @Test func aRetryThatEndsInAnErrorIsAViolation() async throws {
            let b = try Bar()
            b.checks.add(.offline)
            b.bar.start()
            try await until { b.model().word == .connecting }
            b.checks.fail(CatflapError("the relay ended before its VM"))
            b.network.change()
            try await until { b.model().word == .blocked }
            b.network.change()
            try await Task.sleep(for: .milliseconds(200))
            #expect(!b.checks.waiting && b.made.isEmpty)
            await b.shutDown()
        }

        @Test func aRetryThatFindsAViolationStopsEveryVMAndIsTheLast() async throws {
            let b = try Bar()
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            b.scheduler.add("1")
            try await until { b.jobBoots.count == 1 }
            b.checks.add(.offline)
            b.bar.recheck()
            try await until { b.model().word == .connecting }
            b.checks.add(.fake(passing: false))
            b.network.change()
            try await until { b.model().word == .blocked && b.scheduler.ending("1") == .stopped }
            b.network.change()
            b.clock.advance(by: .seconds(600))
            try await Task.sleep(for: .milliseconds(300))
            #expect(!b.checks.waiting && b.model().word == .blocked, "only a person runs it again")
            await b.shutDown()
        }

        @Test func savingRestartsTheSchedulersAndRunningVMsGoOn() async throws {
            let b = try Bar()
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            let first = b.scheduler
            first.add("1")
            try await until { b.jobBoots.count == 1 }

            var form = SettingsForm(b.bar.settings)
            form.cpus = 2
            form.maxVMs = 3
            form.github[0].name = "dogs"
            try await b.bar.save(form)
            try await until { b.made.count == 2 && b.scheduler.asked >= 1 }
            #expect(try b.file.load().cpus == 2)
            #expect(b.model().vms.count == 1 && first.ending("1") == nil, "the running VM goes on")

            b.scheduler.add("2")
            try await until { b.jobBoots.count == 2 }
            #expect(b.jobBoots.last?.spec.cpus == 2, "a new VM gets the new settings")
            #expect(b.jobBoots.first?.spec.cpus == 3)
            b.bar.stop(b.model().vms[0].id)
            try await until { first.ending("1") != nil }
            #expect(first.ending("1") == .stopped, "a VM's ending goes to the scheduler that offered it")
            await b.shutDown()
        }

        @Test func changedLinuxLabelsRemakeTheRunnerAndAnEmptyFieldMeansTheNameOnly() async throws {
            let b = try Bar()
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            #expect(b.madeAccepts == [["catflap-linux"]])

            var form = b.bar.form()
            #expect(form[labels: .linux] == "catflap-linux")
            form[labels: .linux] = "fast catflap"
            #expect(b.bar.canSave(form))
            try await b.bar.save(form)
            try await until { b.made.count == 2 }
            #expect(b.madeAccepts.last == ["fast", "catflap"])

            form = b.bar.form()
            form[labels: .linux] = ""
            try await b.bar.save(form)
            try await until { b.made.count == 3 }
            #expect(b.madeAccepts.last == [])
            #expect(try b.file.load().labels.linux == [])
            await b.shutDown()
        }

        @Test func aChangedGroupRemakesTheRunnerAndAnEmptyOneMeansDefault() async throws {
            let b = try Bar()
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            #expect(b.madeGroups == [nil])

            var form = b.bar.form()
            #expect(form.github[0].group == "")
            form.github[0].group = " Public repos "
            #expect(b.bar.canSave(form))
            try await b.bar.save(form)
            try await until { b.made.count == 2 }
            #expect(b.madeGroups.last == "Public repos")
            #expect(b.bar.form().github[0].group == "Public repos")

            form = b.bar.form()
            form.github[0].group = ""
            try await b.bar.save(form)
            try await until { b.made.count == 3 }
            #expect(b.madeGroups.last == .some(nil))
            await b.shutDown()
        }

        @Test func aLabelEditGitHubWouldNotSeeRestartsNothing() async throws {
            let b = try Bar()
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }

            for (guest, field) in [
                (Guest.linux, "Catflap-Linux"), (.linux, "catflap-linux catflap-linux CATFLAP-LINUX"), (.linux, "cats catflap-linux"),
                (.macOS, "fast"), (.macOSGPU, "metal"),
            ] {
                var form = b.bar.form()
                form[labels: guest] = field
                try await b.bar.save(form)
                #expect(b.made.count == 1, "\(guest): \(field)")
                #expect(b.bar.settings.labels[guest] == form.labels(guest), "saved all the same")
            }

            var form = b.bar.form()
            form[labels: .linux] = "catflap-linux fast"
            try await b.bar.save(form)
            try await until { b.made.count == 2 }
            await b.shutDown()
        }

        @Test func withNoEntryTheNameStartsAsTheMacsName() async throws {
            let b = try Bar(computerName: "My Mac")
            var form = b.bar.form()
            #expect(form.github.map(\.name) == ["cats"], "a saved name is kept")
            form.github.removeAll()
            try await b.bar.save(form)
            form = b.bar.form()
            #expect(form.github.map { [$0.organization, $0.name] } == [["", "my-mac"]])
            #expect(form.runnerName(.macOS) == "my-mac-macos")
            #expect(!b.bar.canSave(form), "only the default does not enable Save")
            await b.shutDown()
        }

        @Test func aKeychainReadThatWaitsBlocksNeitherTheMenuNorTheCheckNorTheBase() async throws {
            let b = try Bar()
            try b.token.set(Data(fakeToken.utf8))
            b.token.hold()
            b.checks.add(.fake(passing: true))
            // A read on the main actor would hang here: the stand-in holds its thread.
            b.bar.start()
            try await until { b.model().word == .connecting }
            #expect(b.model().problem == "keychain: waiting for permission")
            #expect(b.model().check == .passed)
            try await until { b.noted.contains("the base disk is ready") }
            #expect(b.made.isEmpty, "no GitHub scheduler without the token")
            #expect(b.bar.form().token.text == "", "Settings open at once, with an empty Token field")

            b.checks.add(.fake(passing: true))
            b.bar.recheck()
            await b.bar.checked()
            var form = b.bar.form()
            form.github[0].name = "dogs"
            try await b.bar.save(form)
            #expect(b.token.reads == 1, "a second ask joins the read that waits")
            #expect(b.model().problem == "keychain: waiting for permission")
            #expect(b.noted.filter { $0 == "keychain: waiting for permission" }.count == 1)

            b.token.release()
            try await until { b.made.count == 1 && b.model().word == .waiting }
            #expect(b.bar.form().token.text == TokenField.standIn)
            #expect(b.token.reads == 1, "the joined asks started no read of their own")
            #expect(!b.token.readOnMain)
            await b.shutDown()
        }

        @Test func aRefusedReadIsTriedAgainOnlyOnCheckIsolationOrASave() async throws {
            let b = try Bar()
            try b.token.set(Data(fakeToken.utf8))
            b.token.refuses = true
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.model().problem == "keychain: access denied" }
            #expect(b.model().word == .connecting)
            #expect(b.noted.filter { $0 == "keychain: access denied" }.count == 1)
            b.bar.menuOpen(true)
            _ = b.bar.form()
            b.bar.menuOpen(false)
            try await Task.sleep(for: .milliseconds(300))
            #expect(b.token.reads == 1, "no read on its own")

            b.checks.add(.fake(passing: true))
            b.bar.recheck()
            await b.bar.checked()
            try await until { b.token.reads == 2 }
            var form = SettingsForm(b.bar.settings)
            form.cpus = 2
            try await b.bar.save(form)
            // Each refused read logs its line: the third has answered.
            try await until { b.noted.filter { $0 == "keychain: access denied" }.count == 3 }
            #expect(b.token.reads == 3)
            #expect(b.made.isEmpty)

            b.token.refuses = false
            b.checks.add(.fake(passing: true))
            b.bar.recheck()
            try await until { b.made.count == 1 && b.model().word == .waiting }
            #expect(b.token.reads == 4, "\(b.model()) \(b.noted)")
            await b.shutDown()
        }

        @Test func theTokenAppearsInNoModelLogOrSettingsFile() async throws {
            let b = try Bar()
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            let fake = fakeToken
            #expect(!b.bar.tokenIsSet)
            var form = SettingsForm(b.bar.settings)
            form.token.text = "\(fake)\n"
            try await b.bar.save(form)
            #expect(b.bar.tokenIsSet && b.token.stored == fake)
            try await until { b.made.count == 2 }
            try await b.bar.save(SettingsForm(b.bar.settings))
            b.scheduler.add("1", label: "labelled")
            try await until { b.model().vms.count == 1 }

            let file = try String(contentsOf: b.file.url, encoding: .utf8)
            #expect(!file.contains(fake))
            #expect(!"\(b.model())".contains(fake))
            #expect(!b.noted.joined().contains(fake))
            #expect(!b.bar.logs.entries.flatMap(\.lines).joined().contains(fake))
            #expect(!"\(SettingsForm(b.bar.settings))".contains(fake))
            await b.shutDown()
        }

        @Test func saveWithATypedTokenStoresItAndTheRowReadsSet() async throws {
            let b = try Bar()
            var form = SettingsForm(b.bar.settings)
            form.token.text = fakeToken
            try await b.bar.save(form)
            #expect(b.token.stored == fakeToken && b.bar.tokenIsSet)
            await b.shutDown()
        }

        @Test func aStoredTokenShowsTheStandInWhichFocusClearsAndBlurRestores() async throws {
            let b = try Bar()
            try b.token.set(Data(fakeToken.utf8))
            await b.bar.readToken().value
            var form = b.bar.form()
            #expect(form.token.text == TokenField.standIn && !form.token.text.contains(fakeToken))
            #expect(!b.bar.canSave(form), "the stand-in alone is no change")
            form.token.focus()
            #expect(form.token.text == "")
            form.token.blur()
            #expect(form.token.text == TokenField.standIn)
            #expect(!b.bar.canSave(form))
            await b.shutDown()
        }

        @Test func aTypedTokenSavesAndTheRowShowsTheStandInAgain() async throws {
            let b = try Bar()
            var form = b.bar.form()
            #expect(form.token.text == "", "no token stored: an empty field")
            form.token.focus()
            form.token.text = fakeToken
            form.token.blur()
            #expect(b.bar.canSave(form))
            try await b.bar.save(form)
            #expect(b.token.stored == fakeToken)
            #expect(b.bar.form().token.text == TokenField.standIn)
            await b.shutDown()
        }

        @Test func saveWithAnEmptyTokenFieldKeepsTheStoredToken() async throws {
            let b = try Bar()
            try b.token.set(Data(fakeToken.utf8))
            var form = SettingsForm(b.bar.settings)
            form.cpus = 2
            try await b.bar.save(form)
            #expect(b.token.stored == fakeToken)
            #expect(try b.file.load().cpus == 2)
            await b.shutDown()
        }

        @Test func aValueThatIsNotATokenStoresNothingAndNamesTheProblem() async throws {
            let b = try Bar()
            var form = SettingsForm(b.bar.settings)
            form.cpus = 2
            form.token.text = "not a token"
            let error = await #expect(throws: NotAToken.self) { try await b.bar.save(form) }
            #expect(error.map { "\($0)" } == "Not a token")
            #expect(b.token.stored == nil)
            #expect(try b.file.load().cpus == 3, "the settings are not saved either")
            await b.shutDown()
        }

        @Test func anEmptyGitHubRowIsNotSaved() async throws {
            let b = try Bar()
            var form = SettingsForm(b.bar.settings)
            form.github.append(.init())
            form.github.append(.init(organization: " ", name: ""))
            try await b.bar.save(form)
            #expect(try b.file.load().schedulers.map(\.options["name"]) == ["cats"])
            await b.shutDown()
        }

        @Test func aWindowWithNoEntryShowsOneEmptyRow() async throws {
            let b = try Bar()
            var form = SettingsForm(b.bar.settings)
            form.github.removeAll()
            try await b.bar.save(form)
            #expect(try b.file.load().schedulers.isEmpty)
            #expect(SettingsForm(b.bar.settings).github.map { [$0.organization, $0.name] } == [["", "catflap"]])
            await b.shutDown()
        }

        @Test func noEntryOrNoTokenReadsPendingConfigurationUntilBothAreSaved() async throws {
            let b = try Bar()
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            #expect(b.model().word == .pending, "an entry but no token")
            #expect(b.model().word.rawValue == "Pending Configuration" && b.model().glyph == .flap)

            var form = SettingsForm(b.bar.settings)
            form.token.text = fakeToken
            try await b.bar.save(form)
            try await until { b.model().word == .waiting }

            form = SettingsForm(b.bar.settings)
            form.github.removeAll()
            try await b.bar.save(form)
            #expect(b.model().word == .pending, "no entry")

            b.bar.setPaused(true)
            try await until { b.model().word == .paused }
            await b.shutDown()
        }

        @Test func aFailedCheckWithNothingSetUpReadsBlocked() async throws {
            let b = try Bar()
            b.checks.add(.fake(passing: false))
            b.bar.start()
            try await until { b.model().check == .failed }
            #expect(b.model().word == .blocked && b.model().glyph == .blocked)
            await b.shutDown()
        }

        @Test func whileTheCheckRunsTheMenuShowsItsPhaseAndTheLogCanBeOpened() async throws {
            let b = try Bar()
            b.bar.start()
            try await until { b.model().checkLines == ["Testing a Linux VM"] }
            #expect(b.model().word == .checking)
            let status = StatusMenu(model: { b.model() }, logs: { b.bar.logs.entries }, inStatusBar: false) { _ in }
            status.refresh()
            let logs = try #require(status.menu.items.first { $0.title == "Logs" })
            #expect(logs.isEnabled && logs.submenu?.items.map { $0.title } == ["Catflap"])

            b.checks.add(.fake(passing: false))
            try await until { b.model().check == .failed }
            #expect(!b.model().checkLines.contains("Testing a Linux VM"), "the failing lines take its place")
            await b.shutDown()
        }

        @Test func settingsShowCheckingUntilTheFirstCheckEndsThenEveryCategoryPassed() async throws {
            let b = try Bar()
            b.bar.start()
            try await Task.sleep(for: .milliseconds(100))
            #expect(b.bar.isolation == Isolation(rows: [], checking: true), "no result yet: Checking")

            b.checks.add(.fake(passing: true))
            try await until { b.model().check == .passed }
            #expect(
                b.bar.isolation
                    == Isolation(
                        rows: [
                            .init(
                                name: "Mac", value: "Isolated", ok: true,
                                sub: [
                                    .init(name: "Sandbox", value: "Enforced", ok: true),
                                    .init(name: "Mounts", value: "None", ok: true),
                                    .init(name: "Devices", value: "None", ok: true),
                                    .init(name: "Network", value: "Denied", ok: true),
                                    .init(name: "Leftovers", value: "None", ok: true),
                                ]),
                            .init(name: "Local network", value: "Blocked", ok: true),
                            .init(name: "Internet", value: "Reachable", ok: true),
                        ], checking: false))
            await b.shutDown()
        }

        @Test func aFailedLeftoverTurnsOnlyLeftoversAndMacRed() async throws {
            let b = try Bar()
            var report = CheckReport.fake(passing: true)
            report.leftovers = ["catflap-1234"]
            b.checks.add(report)
            b.bar.start()
            try await until { b.model().check == .failed }
            #expect(b.bar.isolation.rows.map(\.ok) == [false, true, true])
            #expect(b.bar.isolation.rows[0].sub.filter { !$0.ok }.map(\.name) == ["Leftovers"])
            #expect(b.bar.isolation.rows[0].sub.last?.value == "leftover catflap-1234")
            await b.shutDown()
        }

        @Test func aFailedCategoryCarriesTheReasonAndMacReadsFailed() async throws {
            let b = try Bar()
            var report = CheckReport.fake(passing: true)
            report.leftovers = ["catflap-1234"]
            b.checks.add(report)
            b.bar.start()
            try await until { b.model().check == .failed }
            let mac = b.bar.isolation.rows[0]
            #expect(mac.name == "Mac" && mac.value == "Failed" && !mac.ok)
            #expect(mac.sub.first { !$0.ok }?.value == "leftover catflap-1234")
            await b.shutDown()
        }

        @Test func aFailedLocalProbeTurnsOnlyLocalNetworkRedAndNamesIt() async throws {
            let b = try Bar()
            var report = CheckReport.fake(passing: true)
            report.probes.append(.init(kind: .local, target: "gateway:53", result: "open"))
            b.checks.add(report)
            b.bar.start()
            try await until { b.model().check == .failed }
            #expect(b.bar.isolation.rows.map(\.ok) == [true, false, true])
            #expect(b.bar.isolation.rows[0].sub.allSatisfy { $0.ok })
            #expect(b.bar.isolation.rows[1].value == "local gateway:53 open")
            await b.shutDown()
        }

        @Test func anUntouchedWindowCannotSaveAndItsSaveChangesNothing() async throws {
            let b = try Bar()
            let form = SettingsForm(b.bar.settings)
            #expect(!b.bar.canSave(form))
            let before = try b.file.load()
            try await b.bar.save(form)
            #expect(try b.file.load() == before, "a save of an untouched window returns and changes nothing")
            await b.shutDown()
        }

        @Test func aChangedCapCanSaveAndAfterSavingCannot() async throws {
            let b = try Bar()
            var form = SettingsForm(b.bar.settings)
            form.cpus = 2
            form.github[0].organization = " example "
            #expect(b.bar.canSave(form))
            try await b.bar.save(form)
            #expect(!b.bar.canSave(form))
            form.cpus = 0
            #expect(!b.bar.canSave(form), "a cap out of its range")
            await b.shutDown()
        }

        @Test func anEntryWithAnAddressAndNoNameCannotSave() async throws {
            let b = try Bar()
            var form = SettingsForm(b.bar.settings)
            form.github.append(.init(organization: "other", name: " "))
            #expect(!b.bar.canSave(form))
            form.github[1].name = "dogs"
            #expect(b.bar.canSave(form))
            await b.shutDown()
        }

        @Test func aTypedTokenAloneCanSave() async throws {
            let b = try Bar()
            var form = SettingsForm(b.bar.settings)
            form.token.text = fakeToken
            #expect(b.bar.canSave(form))
            await b.shutDown()
        }

        @Test func aSaveInFlightCannotSaveAndAFailedOneCanAndNamesTheProblem() async throws {
            let b = try Bar()
            try b.token.set(Data(fakeToken.utf8))
            // A save with a typed token waits for this read, so it stays in flight until the release.
            b.token.hold()
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.model().word == .connecting }
            var form = SettingsForm(b.bar.settings)
            form.cpus = 2
            form.token.text = fakeToken
            let save = Task { try await b.bar.save(form) }
            // The save writes the file before it waits.
            try await until { (try? b.file.load())?.cpus == 2 }
            var other = form
            other.cpus = 1
            #expect(!b.bar.canSave(other), "while the save runs")
            b.token.release()
            try await save.value
            #expect(b.bar.canSave(other))

            form = SettingsForm(b.bar.settings)
            form.token.text = "not a token"
            await #expect(throws: NotAToken.self) { try await b.bar.save(form) }
            #expect(b.bar.canSave(form))
            await b.shutDown()
        }

        @Test func aSaveThatWorkedClosesTheWindowAndAFailedOneDoesNot() async throws {
            let b = try Bar()
            var closes = 0
            b.bar.closeSettings = { closes += 1 }
            var form = SettingsForm(b.bar.settings)
            form.token.text = "not a token"
            await #expect(throws: NotAToken.self) { try await b.bar.save(form) }
            form.token.text = ""
            form.cpus = 0
            await #expect(throws: CatflapError.self) { try await b.bar.save(form) }
            #expect(closes == 0, "a failed save keeps the window open with its problem")
            form.cpus = 2
            try await b.bar.save(form)
            #expect(closes == 1)
            await b.shutDown()
        }

        @Test func theMainMenuCarriesTheStandardEditKeys() {
            installMainMenu(NSApplication.shared)
            let items = NSApp.mainMenu?.items.flatMap { $0.submenu?.items ?? [] } ?? []
            for (key, action) in [("v", "paste:"), ("c", "copy:"), ("x", "cut:"), ("a", "selectAll:"), ("z", "undo:")] {
                #expect(
                    items.contains { $0.keyEquivalent == key && $0.keyEquivalentModifierMask == .command && $0.action.map(NSStringFromSelector) == action },
                    "Cmd+\(key) sends \(action)")
            }
        }

        @Test func startAtLoginIsOffUntilTurnedOn() async throws {
            let b = try Bar()
            #expect(b.model().startsAtLogin == false && b.model().loginWord == nil)
            b.bar.setStartsAtLogin(true)
            #expect(b.model().startsAtLogin == true && b.model().loginWord == nil)
            b.bar.setStartsAtLogin(false)
            #expect(b.model().startsAtLogin == false)
            await b.shutDown()
        }

        /// The short ref follows the name; the run id stays out.
        @Test func aNotificationNamesTheJobsPullRequestOrBranch() async throws {
            let b = try Bar()
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            b.scheduler.add(
                "1", job: JobLabel(repository: "acme/app", name: "build", ref: "#2903"))
            b.scheduler.markStarted("1")
            try await until { b.notifier.posted.count == 1 }
            #expect(b.notifier.posted == ["app: build (#2903) started"])
            b.bar.stop(b.model().vms[0].id)
            try await until { b.notifier.posted.count == 2 }
            #expect(b.notifier.posted[1].hasPrefix("app: build (#2903) stopped"))
            await b.shutDown()
        }

        /// Read from the Mac's count of the disk's blocks, not from the guest.
        @Test(arguments: [(true, 1), (false, 1), (true, 0)] as [(Bool, Int32)])
        func aJobThatFilledItsDiskAndFailedSaysSoInTheLogTheMenuAndTheNotification(fills: Bool, code: Int32) async throws {
            let b = try Bar()
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            b.scheduler.givesResults = false
            b.scheduler.add("1", label: "build")
            b.scheduler.markStarted("1")
            try await until { b.jobBoots.count == 1 && b.notifier.posted.count == 1 }
            let boot = try #require(b.engine.boots.firstIndex { $0.mode == "run" })
            b.engine.boots[boot].fillScratch(fills ? 1 : 0.5)
            b.engine.exit(boot, code: code)
            // The menu hears of the end after the notification goes out.
            try await until { b.notifier.posted.count == 2 && b.model().recent.count == 1 }
            let full = fills && code != 0 ? ", disk full" : ""
            let word = code == 0 ? "finished" : "failed"
            #expect(b.notifier.posted[1].hasPrefix("build \(word)\(full) in "), "\(b.notifier.posted)")
            #expect(b.noted.contains("ended build: exit code \(code)\(full)"), "\(b.noted)")
            #expect(b.model().recent.first?.note == (code == 0 ? nil : "Exit \(code)\(full)"))
            await b.shutDown()
        }

        /// GitHub's runner exits 0 after a failed job.
        @Test func aFailedJobWhoseRunnerExitedZeroReadsAsFailedWithItsDiskFull() async throws {
            let b = try Bar()
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            b.scheduler.add("1", label: "build")
            b.scheduler.markStarted("1")
            try await until { b.jobBoots.count == 1 && b.notifier.posted.count == 1 }
            let boot = try #require(b.engine.boots.firstIndex { $0.mode == "run" })
            b.engine.boots[boot].fillScratch(1)
            b.engine.exit(boot, code: 0)
            b.scheduler.markDone("1", .failed)
            try await until { b.notifier.posted.count == 2 && b.model().recent.count == 1 }
            #expect(b.notifier.posted[1].hasPrefix("build failed, disk full in "), "\(b.notifier.posted)")
            #expect(b.noted.contains("ended build: failed, disk full"), "\(b.noted)")
            #expect(b.model().recent.first?.mark == .failed && b.model().recent.first?.note == "Failed, disk full")
            await b.shutDown()
        }

        /// GitHub gives any idle runner any job, so the name a VM boots under is a guess.
        @Test func theStartedNotificationWaitsForTheJobAndNamesTheOneThatStarted() async throws {
            let b = try Bar()
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            b.scheduler.add("1", label: "guess")
            try await until { b.jobBoots.count == 1 && b.model().vms.first?.word == nil && b.model().vms.count == 1 }
            for _ in 0..<10 { await Task.yield() }
            #expect(b.notifier.posted.isEmpty, "the VM runs, no job does")
            b.scheduler.markStarted("1", naming: JobLabel(repository: "acme/app", name: "lint"))
            try await until { b.notifier.posted.count == 1 }
            #expect(b.notifier.posted == ["app: lint started"])
            await b.shutDown()
        }

        /// A VM no message has named yet raises nothing; the job's name does.
        @Test func aVMStartedWithNoJobSendsItsStartedNotificationWhenTheJobIsNamed() async throws {
            let b = try Bar()
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            b.scheduler.add("1", job: .counted)
            try await until { b.jobBoots.count == 1 && b.model().vms.first?.word == nil }
            for _ in 0..<10 { await Task.yield() }
            #expect(b.notifier.posted.isEmpty, "nothing is named yet")
            b.scheduler.markStarted("1", naming: JobLabel(repository: "acme/app", name: "build", ref: "#2903"))
            try await until { b.notifier.posted.count == 1 }
            #expect(b.notifier.posted == ["app: build (#2903) started"])
            await b.shutDown()
        }

        @Test func aJobThatStartsAndEndsPostsTwoNotificationsAndNoneWhenTheItemIsOff() async throws {
            let b = try Bar()
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            b.scheduler.add("1", label: "repo · build")
            b.scheduler.markStarted("1")
            try await until { b.jobBoots.count == 1 && b.model().vms.first?.word == nil && b.model().vms.count == 1 }
            try await until { b.notifier.posted.count == 1 }
            #expect(b.notifier.posted == ["repo · build started"])
            b.bar.stop(b.model().vms[0].id)
            try await until { b.notifier.posted.count == 2 }
            let end = b.notifier.posted[1]
            #expect(end.hasPrefix("repo · build stopped in ") && end.hasSuffix("s"))

            b.bar.setNotifications(false)
            b.scheduler.add("2", label: "repo · test")
            try await until { b.jobBoots.count == 2 && b.model().vms.first?.word == nil && b.model().vms.count == 1 }
            b.bar.stop(b.model().vms[0].id)
            try await until { b.model().recent.count == 2 }
            #expect(b.notifier.posted.count == 2, "off posts nothing")
            await b.shutDown()
        }

        @Test func quitReturnsOnlyOnceTheStoppedJobIsPosted() async throws {
            let b = try Bar()
            b.notifier.postTime = .milliseconds(300)
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            b.scheduler.add("1", label: "repo · build")
            b.scheduler.markStarted("1")
            try await until { b.notifier.posted.count == 1 }
            await b.bar.quit(within: .seconds(15))
            #expect(b.notifier.posted.count == 2)
            #expect(b.notifier.posted.last?.hasPrefix("repo · build stopped") == true)
            b.fixture.remove()
        }

        @Test func theNotificationsChoiceIsKeptInTheSettingsFileAndAFileWithoutItReadsAsOn() async throws {
            let b = try Bar()
            #expect(b.model().notifies && b.bar.settings.notifications, "on by default")
            b.bar.setNotifications(false)
            #expect(!b.model().notifies)
            #expect(try b.file.load().notifications == false, "read back from the file")
            b.bar.setNotifications(true)
            #expect(try b.file.load().notifications == true)

            let bare = #"{"image": "alpine:3", "command": ["true"]}"#
            #expect(try Settings.parse(Data(bare.utf8)).notifications)
            await b.shutDown()
        }

        @Test func turningNotificationsOnWhileMacOSDeniesThemOpensItsPaneOnce() async throws {
            let b = try Bar()
            await b.bar.setNotifications(true).value
            #expect(b.notifier.settingsOpened == 0, "not denied: nothing opens")
            b.notifier.status = .denied
            await b.bar.setNotifications(false).value
            #expect(b.notifier.settingsOpened == 0, "off: nothing opens")
            await b.bar.setNotifications(true).value
            #expect(b.notifier.settingsOpened == 1)
            await b.shutDown()
        }

        /// Announces one job's start and end, and waits until both are handled.
        private func announceOneJob(_ notifier: FakeNotifier, log: Lines) async {
            let announcer = JobAnnouncer(notifier: notifier, enabled: true) { log.add($0) }
            announcer.announce(.started(label: "x"))
            announcer.announce(.ended(label: "x", ending: .outcome(.exited(0)), runTime: 3))
            await announcer.drain()
        }

        @Test func notAskedAsksOnceThenPostsStartAndEnd() async {
            let notifier = FakeNotifier(), log = Lines()
            notifier.status = .notAsked
            await announceOneJob(notifier, log: log)
            #expect(notifier.asks == 1)
            #expect(notifier.posted == ["x started", "x finished in 3s"])
            #expect(log.all == ["notifications: asking macOS for permission", "notifications: allowed"])
        }

        @Test func deniedWhenAskedPostsNothingAndNeverAsksAgain() async {
            let notifier = FakeNotifier(), log = Lines()
            notifier.status = .notAsked
            notifier.answer = false
            await announceOneJob(notifier, log: log)
            #expect(notifier.asks == 1)
            #expect(notifier.posted.isEmpty)
            #expect(log.all == ["notifications: asking macOS for permission", "notifications: denied"])
        }

        @Test func deniedInSystemSettingsPostsNothingAsksNothingAndSaysSoOnce() async {
            let notifier = FakeNotifier(), log = Lines()
            notifier.status = .denied
            await announceOneJob(notifier, log: log)
            #expect(notifier.asks == 0)
            #expect(notifier.posted.isEmpty)
            #expect(log.all == ["notifications: macOS has them denied"])
        }

        @Test func allowedPostsStartAndEndWithoutAskingOrLogging() async {
            let notifier = FakeNotifier(), log = Lines()
            await announceOneJob(notifier, log: log)
            #expect(notifier.asks == 0)
            #expect(notifier.posted == ["x started", "x finished in 3s"])
            #expect(log.all.isEmpty)
        }

        @Test func aPostMacOSRefusesIsLogged() async {
            let notifier = FakeNotifier(), log = Lines()
            notifier.refuses = true
            await announceOneJob(notifier, log: log)
            #expect(log.all == Array(repeating: "notifications: macOS refused a post: not allowed", count: 2))
        }

        @Test func theMenuShowsNotificationsOffWhileMacOSDeniesThem() async throws {
            let b = try Bar()
            b.notifier.status = .denied
            await b.bar.setNotifications(true).value
            #expect(!b.model().notifies && b.bar.settings.notifications, "the setting stays on")
            #expect(b.notifier.settingsOpened == 1)
            b.notifier.status = .allowed
            await b.bar.setNotifications(true).value
            #expect(b.model().notifies)
            #expect(b.noted.contains("notifications: macOS has them allowed"))
            await b.shutDown()
        }

        @Test func aFirstJobWithPermissionNotAskedAsksAndPostsBoth() async throws {
            let b = try Bar()
            b.notifier.status = .notAsked
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            b.scheduler.add("1", label: "repo · build")
            try await until { b.jobBoots.count == 1 && b.model().vms.count == 1 && b.model().vms.first?.word == nil }
            b.scheduler.markStarted("1")
            try await until { b.notifier.posted.count == 1 }
            b.bar.stop(b.model().vms[0].id)
            try await until { b.notifier.posted.count == 2 }
            #expect(b.notifier.asks == 1)
            #expect(b.noted.contains("notifications: asking macOS for permission"))
            await b.shutDown()
        }

        @Test func aNotificationCarriesOnlyTheNameTheOutcomeWordAndTheRunTime() {
            let cases: [(Ending, TimeInterval?, String)] = [
                (.outcome(.exited(0)), 134, "x finished in 2m 14s"),
                (.outcome(.exited(7)), 5, "x failed in 5s"),
                (.outcome(.timedOut), 1800, "x timed out in 30m 00s"),
                (.stopped, 0, "x stopped in 0s"),
                (.failed("secret detail"), nil, "x failed"),
                (.jobFailed, 5, "x failed in 5s"),
                (.runnerLost, 660, "x failed: runner lost in 11m 00s"),
            ]
            for (ending, time, body) in cases {
                #expect(JobEvent.ended(label: "x", ending: ending, runTime: time).body == body)
            }
        }

        @Test func aFailedOrUnapprovedLoginItemSaysSoInOneWord() async throws {
            let b = try Bar()
            b.login.onTurnsTo = nil
            b.bar.setStartsAtLogin(true)
            #expect(b.model().loginWord == "Failed" && !b.model().startsAtLogin)
            b.login.onTurnsTo = .approve
            b.bar.setStartsAtLogin(true)
            #expect(b.model().loginWord == "Approve" && b.model().startsAtLogin)
            await b.shutDown()
        }

        @Test func savingOnlyTheCapsKeepsTheSchedulersAndGivesNewVMsTheNewCaps() async throws {
            let b = try Bar()
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            b.scheduler.add("1")
            try await until { b.jobBoots.count == 1 }
            var form = SettingsForm(b.bar.settings)
            form.cpus = 2
            try await b.bar.save(form)
            b.scheduler.add("2")
            try await until { b.jobBoots.count == 2 }
            #expect(b.made.count == 1, "the scheduler was not restarted")
            #expect(b.scheduler.ending("1") == nil)
            #expect(b.jobBoots.last?.spec.cpus == 2)
            await b.shutDown()
        }

        /// A stop signal took the process down at once. Quit, TERM
        /// and INT now take one path; 0 is Quit from the menu.
        @Test(arguments: [0, SIGTERM, SIGINT])
        func aStopSignalOrQuitEndsRunningJobsAndClosesTheSession(sig: Int32) async throws {
            let github = try StandInGitHub()
            defer { github.stop() }
            github.oneSession = true
            github.push([github.job("JobAssigned", 101), github.job("JobAssigned", 102)])
            let b = try Bar(github: github)
            try b.token.set(Data(fakeToken.utf8))
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.jobBoots.count == 2 }
            let runners = github.runnerNames
            github.push(zip([Int64(101), 102], runners).map { github.job("JobStarted", $0, runner: $1) })
            try await until { b.model().vms.count == 2 && github.count("DELETE", "/queue/2") == 1 }

            let quit = Flag()
            let signals = sig == 0 ? nil : StopSignals([sig]) {
                Task { @MainActor in
                    await b.bar.quit(within: .seconds(15))
                    quit.set()
                }
            }
            if sig == 0 {
                await b.bar.quit(within: .seconds(15))
                quit.set()
            } else {
                kill(getpid(), sig)
            }
            try await until { quit.isSet }
            withExtendedLifetime(signals) {}
            b.fixture.remove()
            #expect(Set(github.removedRunners) == [1, 2])
            #expect(!github.isSessionOpen)
            #expect(b.noted.contains("github: closed the session"), "\(b.noted)")

            // The next start opens its session at once.
            let next = try Bar(github: github)
            try next.token.set(Data(fakeToken.utf8))
            next.checks.add(.fake(passing: true))
            next.bar.start()
            try await until { next.noted.contains("github: listening for jobs as cats") }
            #expect(!next.noted.contains { $0.contains("already open") })
            await next.shutDown()
        }

        @Test func quitAnswersWithinItsLimitWhenAVMWillNotStop() async throws {
            let b = try Bar(
                engine: FakeEngine(hang: true, jobStopHangs: true), grace: { _ in try await Task.sleep(for: .seconds(3600)) })
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            b.scheduler.add("1")
            try await until { b.jobBoots.count == 1 }
            let start = ContinuousClock.now
            await b.bar.quit(within: .milliseconds(500))
            #expect(ContinuousClock.now - start < .seconds(3))
            // The fake's stop returns after 30 s; wait for it, so no relay outlives this test.
            await b.shutDown()
        }

        @Test func aCheckThatEndsDuringQuitStartsNothing() async throws {
            let b = try Bar()
            b.bar.start()
            try await until { b.checks.waiting }
            await b.bar.quit(within: .seconds(5))
            b.checks.add(.fake(passing: true))
            try await Task.sleep(for: .milliseconds(500))
            #expect(b.made.isEmpty, "no scheduler started after quit")
            #expect(b.engine.boots.isEmpty)
            b.fixture.remove()
        }

        /// Starts a bar whose check passes and runs one job.
        func running(relaunchedAt: Date? = nil) async throws -> Bar {
            let b = try Bar(relaunchedAt: relaunchedAt)
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            b.scheduler.add("1")
            try await until { b.jobBoots.count == 1 }
            return b
        }

        @Test func aLostHostEndsItsJobsAsFailedAndAsksForAFreshCopy() async throws {
            let b = try await running()
            b.loseHost()
            try await until { b.relaunches.afterLoss == [true] }
            #expect(b.model().recent.first?.note == "Failed", "the job on the lost host failed")
            #expect(b.model().vms.isEmpty)
            #expect(b.bar.relaunchOpened(true) == .endThisCopy)
            await b.shutDown()
        }

        @Test func aFreshCopyThatCannotOpenLeavesThisOneBlocked() async throws {
            let b = try await running()
            b.loseHost()
            try await until { b.relaunches.afterLoss == [true] }
            #expect(b.bar.relaunchOpened(false) == .stay)
            #expect(b.model().word == .blocked && b.model().checkLines == ["FAIL host   lost"])
            let made = b.made.count
            b.checks.add(.fake(passing: true))
            try await Task.sleep(for: .milliseconds(300))
            #expect(b.made.count == made, "no scheduler starts")
            await b.shutDown()
        }

        @Test func aQuitBeforeOrWhileTheFreshCopyOpensEndsBoth() async throws {
            let b = try await running()
            b.bar.willQuit()
            b.loseHost()
            try await Task.sleep(for: .milliseconds(500))
            #expect(b.relaunches.afterLoss.isEmpty, "a quit before the loss opens nothing")
            await b.shutDown()

            let c = try await running()
            c.loseHost()
            try await until { c.relaunches.afterLoss == [true] }
            c.bar.willQuit()
            #expect(c.bar.relaunchOpened(true) == .endNewCopy)
            await c.shutDown()
        }

        @Test func aSecondLossWithinTenMinutesOfARelaunchStaysBlocked() async throws {
            let b = try await running(relaunchedAt: Date().addingTimeInterval(-9 * 60))
            b.loseHost()
            try await until { b.model().word == .blocked }
            #expect(b.relaunches.afterLoss.isEmpty)
            #expect(b.model().checkLines == ["FAIL host   lost"])
            #expect(b.model().check == .failed && b.model().glyph == .blocked)
            let made = b.made.count
            b.checks.add(.fake(passing: true))
            try await Task.sleep(for: .milliseconds(300))
            #expect(b.made.count == made, "no scheduler starts")
            // Check Isolation asks for a fresh copy, the only way to a new host.
            b.bar.recheck()
            #expect(b.relaunches.afterLoss == [false])
            await b.shutDown()
        }

        @Test func aLossLongerThanTenMinutesAfterARelaunchRelaunchesAgain() async throws {
            let b = try await running(relaunchedAt: Date().addingTimeInterval(-11 * 60))
            b.loseHost()
            try await until { b.relaunches.afterLoss == [true] }
            await b.shutDown()
        }

        @Test func quitDuringALostHostDoesNotRelaunch() async throws {
            let b = try await running()
            b.loseHost()
            await b.bar.quit(within: .seconds(15))
            try await Task.sleep(for: .milliseconds(500))
            #expect(b.relaunches.afterLoss.isEmpty)
            b.fixture.remove()
        }

        @Test func theRelaunchNoteHoldsOnlyTheTimeAndLastsOneLaunch() throws {
            let f = try Fixture()
            defer { f.remove() }
            let note = RelaunchNote(url: f.root.appending(path: "relaunched"))
            #expect(note.take() == nil)
            let at = Date(timeIntervalSince1970: 1_800_000_000)
            try note.write(afterLoss: true, at: at)
            #expect(try String(contentsOf: note.url, encoding: .utf8) == "1800000000")
            let taken = note.take()
            #expect(taken?.afterLoss == true && taken?.at == at)
            #expect(note.take() == nil, "only the next launch sees it")
            try note.write(afterLoss: false, at: at)
            #expect(note.take()?.afterLoss == false)
        }

        @Test func aVMsConsoleReachesItsLogUnderItsLabel() async throws {
            let b = try Bar(engine: FakeEngine(console: "hello \u{1b}[31mred\u{1b}[0m\nbye\ncatflap-exit 0\n"))
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            b.scheduler.givesResults = false
            b.scheduler.add("1", label: "repo · build")
            try await until { b.bar.logs.entries.first?.running == false }
            let entry = try #require(b.bar.logs.entries.first)
            #expect(entry.label == "repo · build")
            #expect(entry.lines == ["hello red", "bye"])
            await b.shutDown()
        }
    }
}

@Suite struct MenuModelTests {
    let now = Date(timeIntervalSince1970: 1_000_000)

    func model(_ state: Dispatcher<ContinuousClock>.State, running: Bool = true) -> MenuModel {
        MenuModel(
            state: state, running: running, check: .passed, checkLines: [], settings: Settings(image: "a", command: ["b"]),
            startsAtLogin: false, now: now)
    }

    @Test func runTimesAndDurationsReadLikeTheMockup() {
        let vm = Dispatcher<ContinuousClock>.VM(
            id: UUID(), label: "x", startedAt: now.addingTimeInterval(-187), cpus: 1, memoryGiB: 1)
        let long = Dispatcher<ContinuousClock>.VM(
            id: UUID(), label: "y", startedAt: now.addingTimeInterval(-3723), cpus: 4, memoryGiB: 8)
        let booting = Dispatcher<ContinuousClock>.VM(id: UUID(), label: "z", startedAt: nil, cpus: 4, memoryGiB: 8)
        let ended = [134.0, 1800, 9, 4000].map {
            Dispatcher<ContinuousClock>.Ended(
                id: UUID(), label: "e", startedAt: now.addingTimeInterval(-$0), endedAt: now, ending: .outcome(.timedOut))
        }
        let m = model(.init(vms: [vm, long, booting], recent: ended))
        #expect(m.vms.map(\.time) == ["3m 07s / 30m", "1h 02m / 30m", ""], "a starting VM has no time, so its row reads only Starting")
        #expect(m.vms.map(\.cpu?.text) == ["1 cpu", "4 cpu", "4 cpu"])
        #expect(m.recent.map(\.duration) == ["2m 14s", "30m 00s", "9s", "1h 06m"])
    }

    @Test func eachEndingHasItsMarkAndWord() {
        let endings: [Ending] = [
            .outcome(.exited(0)), .outcome(.exited(7)), .outcome(.timedOut), .outcome(.noExitCode), .stopped, .failed("x"),
            .runnerLost, .jobFailed,
        ]
        let m = model(
            .init(
                recent: endings.map {
                    .init(id: UUID(), label: "j", startedAt: nil, endedAt: now, ending: $0)
                }))
        #expect(m.recent.map(\.mark) == [.passed, .failed, .failed, .failed, .stopped, .failed, .failed, .failed])
        #expect(m.recent.map(\.note) == [nil, "Exit 7", "Timeout", "No exit code", "Stopped", "Failed", "Runner lost", "Failed"])
        #expect(m.recent.allSatisfy { $0.duration == "–" })
    }

    @Test func pausedWithNothingRunningShowsTheFlapAndResume() {
        let m = model(.init(paused: true))
        #expect(m.word == .paused && m.glyph == .flap && m.actions.first == .resume)
        let checking = model(.init(paused: true), running: false)
        #expect(checking.word == .checking && checking.glyph == .flap && checking.actions.first == .startAtLogin)
    }

    @Test func lowOnDiskShowsItsWordUnlessPaused() {
        #expect(model(.init(lowOnDisk: true)).word == .lowOnDisk)
        #expect(model(.init(vms: [.init(id: UUID(), label: "j", startedAt: nil, cpus: 1, memoryGiB: 1)], lowOnDisk: true)).word == .lowOnDisk)
        #expect(model(.init(paused: true, lowOnDisk: true)).word == .paused)
    }

    @Test func theBlockedLinesAreTheChecksOwnFailingLinesCleanedAndCut() {
        var report = CheckReport.fake(passing: false)
        report.leftovers = ["catflap-1234"]
        #expect(report.failingLines == ["FAIL guest  config:write accepted", "leftover catflap-1234"])
        let m = MenuModel(
            state: Dispatcher<ContinuousClock>.State(), running: false, check: .failed,
            checkLines: ["FAIL local  \u{1b}[2J" + String(repeating: "x", count: 200)], settings: Settings(image: "a", command: ["b"]),
            startsAtLogin: false, now: now)
        #expect(m.checkLines.first?.hasPrefix("FAIL local  [2J") == true)
        #expect(m.checkLines.first?.count == 80)
    }

    @Test func theMacOSBaseRowReadsEveryStepOfItsBuild() {
        for step in MacBase.Step.allCases {
            let m = MenuModel(
                state: Dispatcher<ContinuousClock>.State(), running: true, check: .passed, checkLines: [],
                settings: Settings(image: "a", command: ["b"]), startsAtLogin: false,
                macBase: MacBase.Progress(step: step, percent: nil), now: now)
            #expect(m.vms.first { $0.id == MenuModel.macBaseID }?.word?.rawValue == step.rawValue)
        }
    }

    @Test func aFailedMacOSBaseShowsItsNextTry() {
        let m = MenuModel(
            state: Dispatcher<ContinuousClock>.State(), running: true, check: .passed, checkLines: [],
            settings: Settings(image: "a", command: ["b"]), startsAtLogin: false,
            macBase: MacBase.Progress(step: .failed, percent: nil, next: now.addingTimeInterval(250)), now: now)
        let row = m.vms.first { $0.id == MenuModel.macBaseID }
        #expect(row?.word == .failed && row?.time == "· again in 4m 10s")
    }

    @Test func onlyAPersonsQuitWaitsForTheVMs() {
        #expect(quitWaits(reason: nil), "menu, Command-Q, osascript, the install script")
        for code in ["logo", "rlgo", "rrst", "rest", "rsdn", "shut"] {
            #expect(!quitWaits(reason: fourCharCode(code)), "\(code) ends at once")
        }
        #expect(quitWaits(reason: fourCharCode("quia")))
        #expect(fourCharCode("shut") == 0x7368_7574)
    }

    @Test func onlyNoArgumentsOrFindersStartTheApp() {
        #expect(startsMenuBarApp([]))
        #expect(startsMenuBarApp(["-psn_0_12345"]))
        for args in [["--help"], ["--version"], ["-h"], ["check"], ["run", "--image", "x"]] {
            #expect(!startsMenuBarApp(args), "\(args) goes to the tool")
        }
    }
}

@Suite struct LogBookTests {
    @Test func keepsTheLast500LinesOfEachVMWithoutControlBytes() {
        let book = LogBook()
        let id = UUID()
        book.name(id, "job")
        book.feed(id, Data("a\u{1b}[2Jb\r\nc\u{07}".utf8))
        book.feed(id, Data("d\n".utf8))
        #expect(book.entries.first?.lines == ["ab", "cd"])
        for i in 0..<510 { book.feed(id, Data("line \(i)\n".utf8)) }
        let lines = book.entries.first?.lines ?? []
        #expect(lines.count == 500)
        #expect(lines.first == "line 10" && lines.last == "line 509")
    }

    @Test func aColoredBuildLineReadsAsItsText() {
        let book = LogBook()
        let id = UUID()
        book.feed(id, Data("\u{1b}[36m#5 [build 2/6] RUN cargo build --release\u{1b}[0m\n".utf8))
        #expect(book.entries.first?.lines == ["#5 [build 2/6] RUN cargo build --release"])
    }

    @Test func aSequenceCutByTheLineLimitLeavesNothingBehind() {
        let book = LogBook()
        let id = UUID()
        let text = String(repeating: "x", count: 998)
        book.feed(id, Data((text + "\u{1b}[38;5;196;1myyyy\u{1b}]0;title\u{07}\n").utf8))
        book.feed(id, Data((text + "\u{1b}[38;5;196").utf8))
        book.end(id)
        #expect(book.entries.first?.lines == [text + "yy", "yy", text])
    }

    @Test func aLineIsCutAt1000BytesAndALastLineWithoutNewlineIsKeptAtTheEnd() {
        let book = LogBook()
        let id = UUID()
        book.feed(id, Data((String(repeating: "x", count: 2005) + "\n" + String(repeating: "y", count: 1000) + "\nz").utf8))
        #expect(book.entries.first?.lines.map(\.count) == [1000, 1000, 5, 1000])
        book.end(id)
        #expect(book.entries.first?.lines.last == "z")
        #expect(book.entries.first?.running == false)
    }

    @Test func aCatflapLineReachesTheWindowAndTheSystemLogUnderItsCategory() {
        let sink = FakeSystemLog()
        let book = LogBook(system: sink)
        book.note("github: job 1 acquired")
        book.note("the base disk is ready")
        book.note("starting job-1")
        #expect(sink.written.map(\.0) == ["github: job 1 acquired", "the base disk is ready", "starting job-1"])
        #expect(sink.written.map(\.1) == [.github, .app, .vm])
        #expect(book.entries.first { $0.id == LogBook.catflap }?.lines == sink.written.map(\.0))
    }

    @Test func aNameInALineIsPrivateInTheSystemLogAndShownInTheWindow() {
        let line: LogLine = "ended \(name: "app: build"): exit code 0"
        #expect(line.split?.head == "ended ")
        #expect(line.split?.name == "app: build")
        #expect(line.split?.tail == ": exit code 0")
        #expect(line.split?.tailIsPrivate == false)
        let two: LogLine = "\(name: "a") then \(name: "b")"
        #expect(two.split?.tailIsPrivate == true)
        #expect(LogLine("the base disk is ready").split == nil)
        let book = LogBook()
        book.note(line)
        #expect(book.entries.first?.lines == ["ended app: build: exit code 0"])
    }

    @Test func aVMConsoleLineNeverReachesTheSystemLog() {
        let sink = FakeSystemLog()
        let book = LogBook(system: sink)
        let id = UUID()
        book.name(id, "job")
        book.feed(id, Data("the job's own output\npartial".utf8))
        book.end(id)
        #expect(sink.written.isEmpty)
        #expect(book.entries.first?.lines == ["the job's own output", "partial"])
    }

    @Test func keepsTheLast20VMsAndDropsEndedOnesFirst() {
        let book = LogBook()
        book.note("catflap's own line")
        let running = UUID()
        book.feed(running, Data("still here\n".utf8))
        var ids: [UUID] = []
        for _ in 0..<20 {
            let id = UUID()
            ids.append(id)
            book.feed(id, Data("x\n".utf8))
            book.end(id)
        }
        let vms = book.entries.filter { $0.id != LogBook.catflap }
        #expect(vms.count == 20)
        #expect(vms.contains { $0.id == running }, "a running VM's log outlives ended ones")
        #expect(!vms.contains { $0.id == ids[0] }, "the oldest ended one went")
        #expect(book.entries.contains { $0.id == LogBook.catflap && $0.label == "Catflap" }, "Catflap's own lines stay")
    }

    @Test func aLineOfExactly1000BytesWhoseNewlineComesLaterIsOneLine() {
        let book = LogBook()
        let id = UUID()
        book.feed(id, Data(String(repeating: "x", count: 1000).utf8))
        book.feed(id, Data("\nnext\n".utf8))
        #expect(book.entries.first?.lines.map(\.count) == [1000, 4])
        book.feed(id, Data(String(repeating: "y", count: 1000).utf8))
        book.feed(id, Data("z\n".utf8))
        #expect(book.entries.first?.lines.suffix(2).map(\.count) == [1000, 1])
    }

    @Test func bidiAndZeroWidthCharactersAreDropped() {
        let book = LogBook()
        let id = UUID()
        book.feed(id, Data("a\u{202E}b\u{200B}c\u{2066}d\u{200F}e\u{00E9}\n".utf8))
        #expect(book.entries.first?.lines == ["abcde\u{00E9}"])
    }

    @Test func aVMThatFloodsItsConsoleAddsOnlySoMuchASecond() {
        let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let book = LogBook(now: { clock.withLock { $0 } })
        let id = UUID(), other = UUID()
        let chunk = Data(String(repeating: "flood\n", count: 10_000).utf8)
        for _ in 0..<100 { book.feed(id, chunk) }
        book.feed(id, Data("late\n".utf8))
        book.feed(other, Data("calm\n".utf8))
        func lines(_ id: UUID) -> [String]? { book.entries.first { $0.id == id }?.lines }
        #expect(lines(id)?.suffix(2) == ["flood", "[Catflap left out lines: too many in a second]"])
        #expect(lines(other) == ["calm"], "each VM has its own share")

        clock.withLock { $0 += .seconds(1) }
        book.feed(id, Data("next\n".utf8))
        #expect(lines(id)?.last == "next")
    }

    @Test func manyShortLinesTakeTimeInProportion() {
        // This thread's CPU time, the least of three: a busy Mac or guest slows a run, not the work.
        func cpu(lines: Int) -> UInt64 {
            let data = Data(String(repeating: "0123456789abcde\n", count: lines).utf8)
            return (0..<3).map { _ in
                let book = LogBook()
                let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                book.feed(UUID(), data)
                return clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start
            }.min() ?? 0
        }
        // Copying the rest of the chunk at each line makes four times the lines take sixteen times as long.
        let small = cpu(lines: 64_000), large = cpu(lines: 256_000)
        #expect(large < 8 * small, "4 MB of short lines: \(large) ns against \(small) ns for 1 MB")

        let book = LogBook()
        let id = UUID()
        book.feed(id, Data(String(repeating: "0123456789abcde\n", count: 256_000).utf8))
        #expect(book.entries.first?.lines.count == 500)
    }
}

@Suite struct SettingsFileTests {
    let settings = Settings(
        image: "ghcr.io/actions/actions-runner:latest", setup: "actions-runner", command: ["/a", "b c"], cpus: 6,
        memoryGiB: 12, diskGiB: 40, maxVMs: 2, jobLimit: .seconds(45 * 60), startLimit: .seconds(4 * 60),
        schedulers: [
            SchedulerSettings(kind: "other", options: ["k": "v"]),
            SchedulerSettings(kind: "github", options: ["organization": "example", "name": "cats"]),
        ])

    @Test func settingsRoundTripThroughTheirJSONAndTheFile() throws {
        #expect(try Settings.parse(settings.json()) == settings)
        let dir = FileManager.default.temporaryDirectory.appending(path: "catflap-settings-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = SettingsFile(url: dir.appending(path: "Catflap/settings.json"))
        #expect(try file.load() == .standard, "no file: the standard settings")
        try file.save(settings)
        #expect(try file.load() == settings)
    }

    @Test func theFormChangesOnlyTheSchedulersAndCaps() throws {
        var form = SettingsForm(settings)
        #expect(form.github.map(\.organization) == ["example"])
        #expect(try form.settings(over: settings) == settings)
        form.github.append(.init(organization: " other ", name: "dogs"))
        form.maxVMs = 4
        let saved = try form.settings(over: settings)
        #expect(saved.image == settings.image && saved.setup == settings.setup && saved.command == settings.command)
        #expect(saved.maxVMs == 4)
        #expect(saved.schedulers.map(\.kind) == ["other", "github", "github"])
        #expect(saved.schedulers.last?.options == ["organization": "other", "name": "dogs"])
    }

    @Test func theFormRefusesWhatServeWouldRefuse() {
        var form = SettingsForm(settings)
        form.cpus = 0
        #expect(throws: CatflapError.self) { try form.settings(over: settings) }
        form = SettingsForm(settings)
        form.github[0].organization = "http://example.com"
        #expect(throws: CatflapError.self) { try form.settings(over: settings) }
    }

    @Test func onlyAnOrganizationsNameCanBeSaved() {
        for bad in ["acme/app", "acme.io", "https://github.com/acme", "-acme", "acme-", "ac--me", String(repeating: "a", count: 40)] {
            var form = SettingsForm(settings)
            form.github[0].organization = bad
            #expect(!form.isComplete, "\(bad)")
        }
        var form = SettingsForm(settings)
        form.github[0].organization = "acme-co"
        #expect(form.isComplete)
    }

    @Test func plusAddsAnEntryAtTheEndWithTheFirstEntrysName() {
        var form = SettingsForm(settings, machine: "my-mac")
        form.github.append(.init(organization: "last", name: "x"))
        let new = form.add()
        #expect(form.github.last?.id == new)
        #expect(form.github.last?.organization == "" && form.github.last?.name == "cats")
        #expect(form.github.map(\.organization).dropLast() == ["example", "last"])
        form.github[0].name = " "
        form.add()
        #expect(form.github.last?.name == "my-mac", "with no first name, the Mac's")
    }

    @Test func aComputerNameBecomesAValidName() {
        #expect(GitHubTarget.machineName("My Mac") == "my-mac")
        #expect(GitHubTarget.machineName("my-mac") == "my-mac")
        #expect(GitHubTarget.machineName("Cat's  Mac (2)") == "cat-s-mac-2")
        #expect(GitHubTarget.machineName("-.Mac_mini.-") == "mac_mini")
        #expect(GitHubTarget.machineName(String(repeating: "a", count: 63) + " b") == String(repeating: "a", count: 54))
        for nothing in [nil, "", "  ", "™™", "---"] {
            #expect(GitHubTarget.machineName(nothing) == "catflap", "\(nothing ?? "nil")")
        }
    }

    @Test func aLongComputerNameIsCutSoItsMacOSGPUScaleSetNameFits() {
        let name = GitHubTarget.machineName(String(repeating: "a", count: 52) + "-bcdef")
        #expect(name == String(repeating: "a", count: 52) + "-b")
        #expect(GitHubTarget.isName(name + "-macos-gpu"))
        #expect(GitHubTarget.machineName(String(repeating: "a", count: 53) + "--b") == String(repeating: "a", count: 53))
    }

    @Test func aNameWhoseMacOSGPUScaleSetNameIsTooLongCannotBeSaved() {
        var form = SettingsForm(settings)
        form.github[0].name = String(repeating: "a", count: 54)
        #expect(form.isComplete, "54 and -macos-gpu make 64")
        form.github[0].name = String(repeating: "a", count: 55)
        #expect(GitHubTarget.isName(form.github[0].name))
        #expect(!form.isComplete)
        form.github.append(.init(organization: "second", name: String(repeating: "b", count: 55)))
        form.github[0].name = "cats"
        #expect(!form.isComplete, "every entry's name")
    }

    @Test func anOffGuestsLabelsAreKeptUncheckedAndDoNotBlockSave() throws {
        var form = SettingsForm(settings)
        form[labels: .macOS] = "a\u{200B}b"
        form[labels: .macOSGPU] = String(repeating: "g", count: 256)
        #expect(form.labelsAreValid(.macOS) && form.labelsAreValid(.macOSGPU) && form.isComplete)
        let saved = try form.settings(over: settings)
        #expect(saved.labels.macOS == ["a\u{200B}b"])
        #expect(try Settings.parse(saved.json()) == saved)
        form.macOS = true
        #expect(!form.labelsAreValid(.macOS) && form.labelsAreValid(.macOSGPU) && !form.isComplete)
        form[labels: .macOS] = "ok"
        #expect(form.isComplete, "GPU runner is still off")
        form.macOSGPU = true
        #expect(!form.labelsAreValid(.macOSGPU) && !form.isComplete)
    }

    @Test func aFileWithoutLabelsGetsTheDefaultsAndLabelsRoundTrip() throws {
        let old = #"{"image": "alpine:3", "command": ["true"]}"#
        #expect(try Settings.parse(Data(old.utf8)).labels == .standard)
        #expect(GuestLabels.standard == GuestLabels(linux: ["catflap-linux"], macOS: ["catflap-macos"], macOSGPU: ["catflap-macos-gpu"]))
        let some = #"{"image": "alpine:3", "command": ["true"], "labels": {"linux": ["fast", "catflap"], "macos": []}}"#
        let parsed = try Settings.parse(Data(some.utf8))
        #expect(parsed.labels == GuestLabels(linux: ["fast", "catflap"], macOS: [], macOSGPU: ["catflap-macos-gpu"]))
        #expect(try Settings.parse(parsed.json()) == parsed)
    }

    @Test func aFileWithABadLabelOrGuestIsRefused() {
        for labels in [#"{"windows": ["x"]}"#, #"{"linux": ["a b"]}"#, #"{"macos": [""]}"#, #"{"linux": "x"}"#] {
            let file = #"{"image": "alpine:3", "command": ["true"], "macOS": true, "labels": "# + labels + "}"
            #expect(throws: CatflapError.self, "\(labels)") { try Settings.parse(Data(file.utf8)) }
        }
    }

    @Test func theFormSplitsLabelsOnSpacesAndMarksABadOne() throws {
        var form = SettingsForm(settings)
        #expect(form[labels: .macOSGPU] == "catflap-macos-gpu")
        #expect(!form.differs(from: settings))
        form[labels: .macOSGPU] = "  gpu\tmetal "
        #expect(form.differs(from: settings) && form.isComplete)
        #expect(try form.settings(over: settings).labels.macOSGPU == ["gpu", "metal"])
        form.macOS = true
        form.macOSGPU = true
        form[labels: .macOSGPU] = String(repeating: "a", count: 256)
        #expect(!form.labelsAreValid(.macOSGPU) && form.labelsAreValid(.linux))
        #expect(!form.isComplete)
    }

    @Test func aGroupWithAControlOrInvisibleCharacterBlocksSave() {
        var form = SettingsForm(settings)
        for bad in ["a\u{7}b", "a\u{200B}b", "a\nb"] {
            form.github[0].group = bad
            #expect(!form.github[0].groupIsValid && !form.isComplete, "\(bad)")
        }
        form.github[0].group = "  "
        #expect(form.github[0].groupIsValid && form.isComplete, "empty means Default")
    }

    /// Two such entries in different groups would delete each other's scale sets.
    @Test func aSecondEntryWithTheSameOrganizationAndNameBlocksSave() {
        var form = SettingsForm(settings)
        let id = form.add()
        form.github[1].organization = " EXAMPLE "
        form.github[1].name = "Cats"
        form.github[1].group = "Public"
        #expect(form.isDuplicate(id) && !form.isDuplicate(form.github[0].id) && !form.isComplete)
        form.github[1].name = "dogs"
        #expect(!form.isDuplicate(id) && form.isComplete)
    }

    @Test func aFileWithTwoEntriesOfTheSameOrganizationAndNameIsRefused() {
        let file = #"""
            {"image": "alpine:3", "command": ["true"], "schedulers": [
              {"kind": "github", "options": {"organization": "acme", "name": "mac"}},
              {"kind": "github", "options": {"organization": "ACME", "name": "Mac", "group": "Public"}}]}
            """#
        do {
            _ = try Settings.parse(Data(file.utf8))
            Issue.record("parsed")
        } catch {
            #expect("\(error)" == "settings: two github entries have the organization ACME and name Mac")
        }
    }

    @Test func anEntrysGroupIsItsOptionAndDefaultWhenLeftOut() throws {
        let base = ["organization": "acme", "name": "mac"]
        #expect(try GitHubTarget(options: base, guest: .linux, accepts: []).group == "Default")
        #expect(try GitHubTarget(options: base.merging(["group": "Public repos"]) { $1 }, guest: .linux, accepts: []).group == "Public repos")
        for bad in ["", " x", "a\u{7}b", "a\u{2028}b", "a\u{2029}b", "x\u{3000}", "\u{85}x"] {
            #expect(throws: CatflapError.self, "\(bad)") {
                try GitHubTarget(options: base.merging(["group": bad]) { $1 }, guest: .linux, accepts: [])
            }
        }
    }

    @Test func theFormSplitsOnEveryCharacterALabelMayNotHold() {
        var form = SettingsForm(settings)
        let spaces: [Unicode.Scalar] = [" ", "\t", "\n", "\r", "\u{A0}", "\u{2003}", "\u{2028}", "\u{3000}", "\u{85}"]
        form[labels: .linux] = spaces.map { "x\($0)" }.joined()
        #expect(form.labels(.linux) == Array(repeating: "x", count: spaces.count))
        form[labels: .linux] = "a\r\nb e\u{301} \u{301}c"
        #expect(form.labels(.linux) == ["a", "b", "e\u{301}", "\u{301}c"], "split by scalar, not by character")
        #expect(form.labelsAreValid(.linux))
    }

    @Test func minusIsOffWithOneEntryAndTheWindowKeepsIt() {
        var form = SettingsForm(settings)
        #expect(form.github.count == 1 && !form.canRemove)
        form.removeLast()
        #expect(form.github.count == 1, "the window always shows at least one row")
    }

    @Test func minusRemovesTheLastEntry() {
        var form = SettingsForm(settings)
        form.github.append(.init(organization: "other", name: "dogs"))
        #expect(form.canRemove)
        form.removeLast()
        #expect(form.github.map(\.organization) == ["example"])
        #expect(!form.canRemove)
    }

    @Test func aNewEntryRunsOnCatflapAndAnEntryWithOnlyThatIsNotSaved() throws {
        var form = SettingsForm(settings)
        form.github.append(.init())
        #expect(form.github.last?.name == "catflap")
        #expect(!form.differs(from: settings), "only the default does not enable Save")
        #expect(try form.settings(over: settings) == settings)
    }
}

/// Secrets in memory. No test reaches the login keychain.
final class MemorySecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var secrets: [String: String] = [:]

    func set(_ secret: String, account: String) throws { lock.withLock { secrets[account] = secret } }
    func get(account: String) throws -> String? { lock.withLock { secrets[account] } }
    func remove(account: String) throws -> Bool { lock.withLock { secrets.removeValue(forKey: account) != nil } }
}

@Suite struct TokenStoreTests {
    @Test func aNewTokenReplacesTheOldAndATypoKeepsIt() throws {
        let store = GitHubCredential(store: MemorySecrets())
        let first = "ghp_" + String(repeating: "Fake1", count: 8)
        let second = "ghp_" + String(repeating: "Fake2", count: 8)
        try store.set(Data(first.utf8))
        #expect(throws: CatflapError.self) { try store.set(Data("not a token".utf8)) }
        #expect(try store.token() == first)
        try store.set(Data(second.utf8))
        #expect(try store.token() == second)
        #expect(try store.remove())
        #expect(try store.token() == nil)
    }
}

@Suite struct RunLockTests {
    let url = FileManager.default.temporaryDirectory.appending(path: "catflap-lock-\(UUID())/running.lock")

    @Test func aSecondHolderIsRefusedWhileTheFirstLivesAndGetsItAfter() throws {
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var first = try RunLock.take(url)
        #expect(first != nil)
        #expect(try RunLock.take(url) == nil)
        first = nil
        // Another test forking a child holds a copy of the descriptor until the
        // child's exec closes it, so the lock may come free a moment later.
        var next: RunLock?
        for _ in 0..<50 where next == nil {
            next = try RunLock.take(url)
            if next == nil { Thread.sleep(forTimeInterval: 0.02) }
        }
        #expect(next != nil)
    }

    @Test func aKilledHolderLeavesNothingStale() throws {
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        holder.arguments = [
            "-e", #"use Fcntl ":flock"; open(F, ">>", $ARGV[0]) or die; flock(F, LOCK_EX) or die; $| = 1; print "held\n"; sleep 60"#,
            url.path,
        ]
        let out = Pipe()
        holder.standardOutput = out
        try holder.run()
        #expect(out.fileHandleForReading.availableData == Data("held\n".utf8))
        #expect(try RunLock.take(url) == nil, "another process holds it")
        kill(holder.processIdentifier, SIGKILL)
        holder.waitUntilExit()
        #expect(try RunLock.take(url) != nil)
    }
}

final class FakeSystemLog: SystemLogSink, @unchecked Sendable {
    private let lines = OSAllocatedUnfairLock(initialState: [(String, SystemLogCategory)]())
    var written: [(String, SystemLogCategory)] { lines.withLock { $0 } }
    func write(_ line: LogLine, category: SystemLogCategory) { lines.withLock { $0.append((line.text, category)) } }
}
