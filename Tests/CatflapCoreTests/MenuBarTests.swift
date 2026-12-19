import Foundation
import os
import Testing
import Security

@testable import CatflapCore
@testable import CatflapHost
@testable import CatflapShared

/// A token store in memory: no test touches the keychain.
final class MemoryToken: TokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var token: String?
    var stored: String? { lock.withLock { token } }
    var isSet: Bool { stored != nil }
    func set(_ input: Data) throws {
        let t = try readGitHubToken(input)
        lock.withLock { token = t }
    }
    func remove() throws -> Bool { lock.withLock { defer { token = nil }; return token != nil } }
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

/// A menu bar app over the fake engine, with one stand-in scheduler made
/// fresh each time the settings start one.
@MainActor final class Bar {
    /// Every scheduler the settings started, in order.
    final class Made: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [FakeScheduler] = []
        var all: [FakeScheduler] { lock.withLock { list } }
        func add(_ s: FakeScheduler) { lock.withLock { list.append(s) } }
    }

    @MainActor final class Relaunches {
        var afterLoss: [Bool] = []
    }

    let fixture: Fixture
    let engine: FakeEngine
    let supervisor: Supervisor
    let relaunches = Relaunches()
    let clock = ManualClock()
    let checks = Checks()
    let token = MemoryToken()
    let login = FakeLogin()
    let file: SettingsFile
    let bar: MenuBar<ManualClock>
    private let schedulers = Made()
    var made: [FakeScheduler] { schedulers.all }
    var scheduler: FakeScheduler { made.last! }

    init(
        engine: FakeEngine = FakeEngine(hang: true), maxVMs: Int = 2,
        grace: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        relaunchedAt: Date? = nil, hostNow: @escaping @Sendable () -> Duration = Deadlines.uptime,
        host: (any VMHost)? = nil, checkLeftovers: Bool = false
    ) throws {
        let fixture = try Fixture()
        self.fixture = fixture
        self.engine = engine
        supervisor =
            host.map { Supervisor(host: $0, relay: fixture.relay, hostBundle: fixture.root, grace: grace) }
            ?? fixture.supervisor(engine, grace: grace, now: hostNow)
        file = SettingsFile(url: fixture.root.appending(path: "settings.json"))
        try file.save(
            Settings(
                image: "alpine:3", command: ["true"], cpus: 3, memoryGiB: 5, diskGiB: 1, maxVMs: maxVMs,
                schedulers: [SchedulerSettings(kind: "github", options: ["url": "https://github.com/example", "name": "cats"])]))
        let checks = checks, schedulers = schedulers, relaunches = relaunches, supervisor = supervisor
        bar = MenuBar(
            .init(
                supervisor: supervisor, clock: clock,
                check: {
                    var report = await checks.next()
                    // As the real check reads them, after its own VM.
                    if checkLeftovers { report.leftovers = try await supervisor.leftovers() }
                    return report
                },
                makeScheduler: { _, _, _ in
                    let s = FakeScheduler()
                    schedulers.add(s)
                    return s
                },
                loadSetup: { _ in throw CatflapError("no setup scripts here") }, settingsFile: file, token: token,
                login: login, relaunch: { relaunches.afterLoss.append($0) }, relaunchedAt: relaunchedAt))
    }

    func model() -> MenuModel { bar.model() }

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

@MainActor func until(_ condition: () -> Bool) async throws {
    for _ in 0..<50 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(100))
    }
    Issue.record("condition not met in 5s")
}

extension VMSuites {
    @MainActor @Suite struct MenuBarTests {
        @Test func theMenuShowsIdleRunningVMsTheirTotalsAndRecentJobs() async throws {
            let b = try Bar()
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 && b.scheduler.asked == 1 }
            var m = b.model()
            #expect(m.word == .idle)
            #expect(m.glyph == .flap)
            #expect(m.vms.isEmpty && m.totals == nil && m.recent.isEmpty)
            #expect(m.check == .passed)
            #expect(m.actions.map(\.rawValue) == ["Pause", "Start at Login", "Check Isolation", "Logs", "Settings…", "Quit Catflap"])

            b.scheduler.add("1", label: "repo · build")
            b.scheduler.add("2", label: "repo · test")
            try await until { b.model().vms.count == 2 }
            m = b.model()
            #expect(m.word == .running)
            #expect(m.glyph == .cat(2))
            #expect(m.vms.map(\.label) == ["repo · build", "repo · test"])
            #expect(m.vms.allSatisfy { $0.cpu == .init(text: "3 cores", fraction: nil) && $0.memory.text == "5 GB" })
            #expect(m.totals?.cpu == .init(text: "6 of 6 cores", fraction: 1))
            #expect(m.totals?.memory == .init(text: "10 of 10 GB", fraction: 1))

            b.bar.stop(m.vms[0].id)
            try await until { b.model().vms.count == 1 }
            m = b.model()
            #expect(m.glyph == .cat(1))
            #expect(m.totals?.cpu.text == "3 of 6 cores")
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
            #expect(b.model().vms[0].cpu == .init(text: "3 cores", fraction: nil))

            vm.counted = (.seconds(4), 1 << 30)
            b.bar.menuOpen(true)
            try await until { b.model().vms[0].memory.text == "1.0/5 GB" }
            #expect(b.model().vms[0].cpu.text == "3 cores", "one reading gives no time to divide by")

            vm.counted = (.seconds(7), 3 << 29)
            try await until { b.clock.sleeping == sleepers + 1 }
            b.clock.advance(by: .seconds(1))
            try await until { b.clock.sleeping == sleepers + 1 }
            #expect(vm.usageReads == 1, "no second ask before two seconds have passed")
            b.clock.advance(by: .seconds(1))
            try await until { b.model().vms[0].memory.text == "1.5/5 GB" }
            #expect(b.model().vms[0].cpu.text == "3 cores", "the host's clock did not move: no time to divide by")

            vm.counted = (.seconds(10), 3 << 29)
            hostClock.withLock { $0 = .seconds(2) }
            b.clock.advance(by: .seconds(2))
            try await until { b.model().vms[0].cpu.text == "1.5/3" }
            #expect(b.model().vms[0].cpu.fraction == 0.5)
            #expect(b.model().vms[0].memory == .init(text: "1.5/5 GB", fraction: nil))

            vm.counted = (.seconds(30), 6 << 30)
            hostClock.withLock { $0 = .seconds(4) }
            b.clock.advance(by: .seconds(2))
            try await until { b.model().vms[0].cpu.text == "3.0/3" }
            #expect(b.model().vms[0].memory.text == "5.0/5 GB", "use is bounded by what was given")

            b.bar.menuOpen(false)
            #expect(b.model().vms[0].cpu.text == "3 cores", "a closed menu keeps no reading")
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
            #expect(b.model().vms.map(\.cpu.text) == ["3 cores"])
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

        @Test func theTokenAppearsInNoModelLogOrSettingsFile() async throws {
            let b = try Bar()
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            let fake = "ghp_" + String(repeating: "Fake0", count: 8)
            #expect(!b.bar.tokenIsSet)
            #expect(throws: CatflapError.self) { try b.bar.setToken(Data("not a token\n".utf8)) }
            try b.bar.setToken(Data("\(fake)\n".utf8))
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
            try b.bar.removeToken()
            #expect(!b.bar.tokenIsSet)
            await b.shutDown()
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
            try await Task.sleep(for: .milliseconds(100))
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
        #expect(m.vms.map(\.time) == ["3:07", "1:02:03", "0:00"])
        #expect(m.vms.map(\.cpu.text) == ["1 core", "4 cores", "4 cores"])
        #expect(m.recent.map(\.duration) == ["2m 14s", "30m 00s", "9s", "1h 06m"])
    }

    @Test func eachEndingHasItsMarkAndWord() {
        let endings: [Ending] = [
            .outcome(.exited(0)), .outcome(.exited(7)), .outcome(.timedOut), .outcome(.noExitCode), .stopped, .failed("x"),
        ]
        let m = model(
            .init(
                recent: endings.map {
                    .init(id: UUID(), label: "j", startedAt: nil, endedAt: now, ending: $0)
                }))
        #expect(m.recent.map(\.mark) == [.passed, .failed, .failed, .failed, .stopped, .failed])
        #expect(m.recent.map(\.note) == [nil, "Exit 7", "Timeout", "No exit code", "Stopped", "Failed"])
        #expect(m.recent.allSatisfy { $0.duration == "–" })
    }

    @Test func pausedWithNothingRunningShowsTheFlapAndResume() {
        let m = model(.init(paused: true))
        #expect(m.word == .paused && m.glyph == .flap && m.actions.first == .resume)
        let checking = model(.init(paused: true), running: false)
        #expect(checking.word == .checking && checking.glyph == .flap && checking.actions.first == .startAtLogin)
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

    @Test func ofCopiesStartedTogetherTheFirstOrLowerPidStays() {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        func stays(_ pid: Int32, _ at: Date, _ others: [(Int32, Date)]) -> Bool {
            staysAsTheOneCopy((pid, at), others: others.map { (pid: $0.0, launched: $0.1) })
        }
        let alone = stays(500, t, []), lower = stays(500, t, [(501, t)]), higher = stays(501, t, [(500, t)])
        let newer = stays(100, t, [(900, t - 60)]), older = stays(900, t - 60, [(100, t)])
        #expect(alone && lower && !higher)
        #expect(!newer && older, "the copy that launched first stays, whatever its pid")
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

    @Test func manyShortLinesAreQuick() {
        let book = LogBook()
        let id = UUID()
        let data = Data(String(repeating: "0123456789abcde\n", count: 256_000).utf8)
        let start = ContinuousClock.now
        book.feed(id, data)
        #expect(ContinuousClock.now - start < .seconds(5), "4 MB of short lines")
        #expect(book.entries.first?.lines.count == 500)
    }
}

@Suite struct SettingsFileTests {
    let settings = Settings(
        image: "ghcr.io/actions/actions-runner:latest", setup: "actions-runner", command: ["/a", "b c"], cpus: 6,
        memoryGiB: 12, diskGiB: 40, maxVMs: 2, jobLimit: .seconds(45 * 60), startLimit: .seconds(4 * 60),
        schedulers: [
            SchedulerSettings(kind: "other", options: ["k": "v"]),
            SchedulerSettings(kind: "github", options: ["url": "https://github.com/example/repo", "name": "cats"]),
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
        #expect(form.github.map(\.url) == ["https://github.com/example/repo"])
        #expect(try form.settings(over: settings) == settings)
        form.github.append(.init(url: " https://github.com/example ", name: "dogs"))
        form.maxVMs = 4
        let saved = try form.settings(over: settings)
        #expect(saved.image == settings.image && saved.setup == settings.setup && saved.command == settings.command)
        #expect(saved.maxVMs == 4)
        #expect(saved.schedulers.map(\.kind) == ["other", "github", "github"])
        #expect(saved.schedulers.last?.options == ["url": "https://github.com/example", "name": "dogs"])
    }

    @Test func theFormRefusesWhatServeWouldRefuse() {
        var form = SettingsForm(settings)
        form.cpus = 0
        #expect(throws: CatflapError.self) { try form.settings(over: settings) }
        form = SettingsForm(settings)
        form.github[0].url = "http://example.com"
        #expect(throws: CatflapError.self) { try form.settings(over: settings) }
    }
}

@Suite struct TokenStoreTests {
    /// A throwaway service, so no stored token is touched; removed after.
    let keychain = Keychain(service: "com.delicatematter.catflap.test-\(UUID().uuidString)")

    func created() -> Date? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keychain.service,
            kSecAttrAccount as String: "github", kSecReturnAttributes as String: true,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess else { return nil }
        return (item as? [String: Any])?[kSecAttrCreationDate as String] as? Date
    }

    @Test func aNewTokenReplacesTheOldInPlaceAndATypoKeepsIt() throws {
        let store = GitHubCredential(keychain: keychain)
        defer { _ = try? store.remove() }
        let first = "ghp_" + String(repeating: "Fake1", count: 8)
        let second = "ghp_" + String(repeating: "Fake2", count: 8)
        try store.set(Data(first.utf8))
        let made = try #require(created())
        #expect(throws: CatflapError.self) { try store.set(Data("not a token".utf8)) }
        #expect(try store.token() == first)
        Thread.sleep(forTimeInterval: 1.1)
        try store.set(Data(second.utf8))
        #expect(try store.token() == second)
        #expect(created() == made, "updated in place, not deleted and added")
    }
}
