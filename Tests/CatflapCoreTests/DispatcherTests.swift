import Foundation
import Testing

@testable import CatflapCore
@testable import CatflapHost
@testable import CatflapShared

/// A clock that moves only when a test says so.
final class ManualClock: Clock, @unchecked Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by d: Duration) -> Instant { Instant(offset: offset + d) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (a: Instant, b: Instant) -> Bool { a.offset < b.offset }
    }

    private let lock = NSLock()
    private var current = Instant(offset: .zero)
    private var sleepers: [UUID: (deadline: Instant, wake: CheckedContinuation<Void, Error>)] = [:]

    var now: Instant { lock.withLock { current } }
    var minimumResolution: Duration { .zero }
    var sleeping: Int { lock.withLock { sleepers.count } }
    /// Sleepers that wake exactly `d` from now; a test waits for a sleep to begin before it advances.
    func sleeping(due d: Duration) -> Int {
        lock.withLock { sleepers.values.filter { current.duration(to: $0.deadline) == d }.count }
    }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                let now = lock.withLock { () -> Bool in
                    if deadline <= current || Task.isCancelled { return true }
                    sleepers[id] = (deadline, c)
                    return false
                }
                if now { Task.isCancelled ? c.resume(throwing: CancellationError()) : c.resume() }
            }
        } onCancel: {
            lock.withLock { sleepers.removeValue(forKey: id) }?.wake.resume(throwing: CancellationError())
        }
    }

    func advance(by d: Duration) {
        let due = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            current = current.advanced(by: d)
            let ready = sleepers.filter { $0.value.deadline <= current }
            for id in ready.keys { sleepers[id] = nil }
            return ready.values.map(\.wake)
        }
        for c in due { c.resume() }
    }
}

/// Hands out offers a test adds, and records what it hears.
final class FakeScheduler: Scheduler, @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [Offer] = []
    private var waiter: CheckedContinuation<Offer, Error>?
    private var startedIDs: Set<Offer.ID> = []
    private var named: [Offer.ID: JobLabel] = [:]
    private var startWaiters: [Offer.ID: CheckedContinuation<Void, Error>] = [:]
    private var doneIDs: [Offer.ID: JobResult] = [:]
    private var doneWaiters: [Offer.ID: CheckedContinuation<JobResult, Error>] = [:]
    private var _asked = 0
    private var _ended: [(Offer.ID, Ending)] = []

    var asked: Int { lock.withLock { _asked } }
    /// An ask waits for an offer.
    var waiting: Bool { lock.withLock { waiter != nil } }
    var ended: [(Offer.ID, Ending)] { lock.withLock { _ended } }
    /// False: `run` reports only what a test tells it.
    let connects: Bool
    private var reporter: (@Sendable (Connection) -> Void)?
    private var _runs = 0
    /// How many times `run` was called: once per connection.
    var runs: Int { lock.withLock { _runs } }

    /// False: the scheduler gives no results, so a VM's exit code is its job's.
    var givesResults: Bool {
        get { lock.withLock { _givesResults } }
        set { lock.withLock { _givesResults = newValue } }
    }
    private var _givesResults = true

    init(connects: Bool = true) { self.connects = connects }

    func run(_ report: @escaping @Sendable (Connection) -> Void) async {
        lock.withLock {
            _runs += 1
            reporter = report
        }
        if connects { report(.connected) }
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
    }

    /// As the scheduler would report it, once `run` has started.
    func report(_ c: Connection) { lock.withLock { reporter }?(c) }

    func add(_ id: String, label: String? = nil, config: Data = Data("cfg".utf8)) {
        add(Offer(id: Offer.ID(id), label: label ?? "job \(id)", config: config))
    }

    func add(_ id: String, job: JobLabel) { add(Offer(id: Offer.ID(id), label: job, config: Data("cfg".utf8))) }

    private func add(_ offer: Offer) {
        let w = lock.withLock { () -> CheckedContinuation<Offer, Error>? in
            if let w = waiter {
                waiter = nil
                return w
            }
            queue.append(offer)
            return nil
        }
        w?.resume(returning: offer)
    }

    /// `naming` is the label the scheduler learns when the job starts.
    func markStarted(_ id: String, naming: JobLabel? = nil) {
        let w = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            startedIDs.insert(Offer.ID(id))
            if let naming { named[Offer.ID(id)] = naming }
            return startWaiters.removeValue(forKey: Offer.ID(id))
        }
        w?.resume()
    }

    func nextOffer() async throws -> Offer {
        lock.withLock { _asked += 1 }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                // Cancelled before this ran: the handler found nothing to resume.
                let ready = lock.withLock { () -> Result<Offer, Error>? in
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if !queue.isEmpty { return .success(queue.removeFirst()) }
                    waiter = c
                    return nil
                }
                if let ready { c.resume(with: ready) }
            }
        } onCancel: {
            lock.withLock { () -> CheckedContinuation<Offer, Error>? in
                defer { waiter = nil }
                return waiter
            }?.resume(throwing: CancellationError())
        }
    }

    func started(_ id: Offer.ID) async throws -> JobLabel? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                let done = lock.withLock { () -> Result<Void, Error>? in
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if startedIDs.contains(id) { return .success(()) }
                    startWaiters[id] = c
                    return nil
                }
                if let done { c.resume(with: done) }
            }
        } onCancel: {
            lock.withLock { startWaiters.removeValue(forKey: id) }?.resume(throwing: CancellationError())
        }
        return lock.withLock { named[id] }
    }

    func markDone(_ id: String, _ result: JobResult = .failed) {
        let w = lock.withLock { () -> CheckedContinuation<JobResult, Error>? in
            doneIDs[Offer.ID(id)] = result
            return doneWaiters.removeValue(forKey: Offer.ID(id))
        }
        w?.resume(returning: result)
    }

    func done(_ id: Offer.ID) async throws -> JobResult {
        guard givesResults else { throw CatflapError("no results") }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<JobResult, Error>) in
                let ready = lock.withLock { () -> Result<JobResult, Error>? in
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if let r = doneIDs[id] { return .success(r) }
                    doneWaiters[id] = c
                    return nil
                }
                if let ready { c.resume(with: ready) }
            }
        } onCancel: {
            lock.withLock { doneWaiters.removeValue(forKey: id) }?.resume(throwing: CancellationError())
        }
    }

    func ended(_ id: Offer.ID, _ ending: Ending) async {
        lock.withLock { _ended.append((id, ending)) }
    }

    func ending(_ id: String) -> Ending? { ended.first { $0.0 == Offer.ID(id) }?.1 }
}

extension CheckReport.Probe {
    /// The probes the app makes of itself and the VM host, all passing.
    static let hostPassing = [
        Self(kind: .host, target: "entitlements", result: "app-sandbox,virtualization"),
        Self(kind: .host, target: "network", result: "denied"),
        Self(kind: .host, target: "links", result: "none"),
        Self(kind: .app, target: "links", result: "none"),
    ]
}

extension CheckReport {
    /// All passed but the public probes.
    static var offline: CheckReport {
        var r = fake(passing: true)
        r.probes = r.probes.filter { $0.kind != .public }
            + parse("probe public github.com:443 timeout\nprobe public api.github.com:443 refused")
        return r
    }

    static func fake(passing: Bool) -> CheckReport {
        let text = """
            probe local private:22 refused
            probe public github.com:443 open
            probe public api.github.com:443 open
            probe guest devices ok
            probe guest base:write refused
            probe guest config:write \(passing ? "refused" : "accepted")
            """
        return CheckReport(
            probes: Probe.hostPassing + parse(text), outcome: .exited(0), startSeconds: 0.1,
            leftovers: [])
    }
}

/// Lines a dispatcher logged.
final class Logged: @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [LogLine] = []
    var lines: [String] { lock.withLock { _lines.map(\.text) } }
    /// Each line with its names in brackets: `ended [job 1]: …`.
    var marked: [String] {
        lock.withLock { _lines.map { $0.parts.map { $0.isName ? "[\($0.text)]" : $0.text }.joined() } }
    }
    func add(_ line: String) { add(LogLine(line)) }
    func add(_ line: LogLine) { lock.withLock { _lines.append(line) } }
}

/// Its `nextOffer` answers only when the test says, cancelled or not.
final class LateScheduler: Scheduler, @unchecked Sendable {
    private let lock = NSLock()
    private let offer = OneShot<Offer>()
    private var _asked = false
    private var _ended: [(Offer.ID, Ending)] = []

    var asked: Bool { lock.withLock { _asked } }
    var ended: [(Offer.ID, Ending)] { lock.withLock { _ended } }
    func answer(_ o: Offer) { offer.set(.success(o)) }

    func nextOffer() async throws -> Offer {
        lock.withLock { _asked = true }
        return try await offer.value()
    }

    func started(_ id: Offer.ID) async throws -> JobLabel? { nil }
    func ended(_ id: Offer.ID, _ ending: Ending) async { lock.withLock { _ended.append((id, ending)) } }
    func run(_ report: @escaping @Sendable (Connection) -> Void) async {
        report(.connected)
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
    }
}

struct Served {
    let fixture: Fixture
    let engine: FakeEngine
    let scheduler: FakeScheduler
    let clock: ManualClock
    let logged = Logged()
    let space: Space
    /// The dispatcher's look at the disk each `diskRecheck`, on a clock of its own.
    let diskClock = ManualClock()
    let dispatcher: Dispatcher<ManualClock>
    let supervisor: Supervisor
    let task: Task<Void, Error>

    init(
        maxVMs: Int = 2, engine: FakeEngine = FakeEngine(hang: true), setup: SetupScript? = nil,
        schedulers: [any Scheduler]? = nil, check: CheckReport = .fake(passing: true), clock: ManualClock = ManualClock(),
        output: VMOutput? = nil, fixture: Fixture? = nil, supervisor: Supervisor? = nil,
        command: [String] = ["/usr/local/bin/catflap-with-docker", "run"], slots: FreeSlots = FreeSlots(),
        space: Space = Space(), diskWatch: Duration = .seconds(2)
    ) throws {
        self.clock = clock
        self.space = space
        let fixture = try fixture ?? Fixture()
        self.fixture = fixture
        self.engine = engine
        let fake = FakeScheduler()
        scheduler = fake
        let settings = Settings(
            image: "ghcr.io/actions/actions-runner:latest", command: command,
            cpus: 3, memoryGiB: 5, diskGiB: 7, maxVMs: maxVMs)
        let logged = logged, clock = clock, diskClock = diskClock
        var supervisor = supervisor ?? fixture.supervisor(engine)
        supervisor.freeDisk = { try await space.read() }
        supervisor.freeNow = { try await space.read().now }
        supervisor.diskWatch = diskWatch
        self.supervisor = supervisor
        dispatcher = Dispatcher(
            supervisor: supervisor, settings: settings, setup: setup, schedulers: schedulers ?? [fake],
            clock: clock, check: { check }, log: { logged.add($0) },
            output: { id, data in _ = output?.feed(id, data) }, ended: { output?.end($0) }, slots: slots,
            recheck: { try await diskClock.sleep(for: Dispatcher<ManualClock>.diskRecheck) })
        let d = dispatcher
        task = Task { try await d.run() }
    }

    /// Job VMs booted so far; the first offer also boots a prep VM.
    var jobBoots: [FakeEngine.Boot] { engine.boots.filter { $0.mode == "run" } }

    func state() async -> Dispatcher<ManualClock>.State { await dispatcher.current }

    /// The next look at the disk, once the dispatcher waits for it.
    func recheckDisk() async throws {
        try await waitFor { diskClock.sleeping == 1 }
        diskClock.advance(by: Dispatcher<ManualClock>.diskRecheck)
    }

    func shutDown() async {
        task.cancel()
        _ = await task.result
        fixture.remove()
    }
}

extension VMSuites {
    @Suite struct DispatcherTests {
        @Test func noVMRunsUntilAJobWaitsAndEachWaitingJobGetsItsOwn() async throws {
            let s = try Served()
            // Asked means the dispatcher is idle and waiting for a job.
            try await waitFor { s.scheduler.asked == 1 }
            #expect(s.jobBoots.isEmpty)

            s.scheduler.add("1")
            try await waitFor { s.jobBoots.count == 1 }
            s.scheduler.add("2")
            try await waitFor { s.jobBoots.count == 2 }
            let disks = s.jobBoots.map { $0.spec.disks[1].url }
            #expect(Set(disks).count == 2, "each VM has its own scratch disk")
            #expect(s.jobBoots.allSatisfy { $0.spec.cpus == 3 && $0.spec.memoryBytes == 5 << 30 })
            await s.shutDown()
        }

        @Test func aPauseAndAResumeEachLogOneLine() async throws {
            let s = try Served()
            try await waitFor { s.scheduler.asked == 1 }
            await s.dispatcher.setPaused(true)
            await s.dispatcher.setPaused(true)
            await s.dispatcher.setPaused(false)
            #expect(s.logged.lines.filter { $0 == "paused: no new job starts" }.count == 1, "\(s.logged.lines)")
            #expect(s.logged.lines.filter { $0 == "resumed" }.count == 1, "\(s.logged.lines)")
            await s.shutDown()
        }

        /// The offer a pause dropped goes back, so its scheduler can clean up after it.
        @Test func anOfferThatComesAsAPauseDropsTheAskEndsAsStopped() async throws {
            let late = LateScheduler()
            let s = try Served(schedulers: [late])
            try await waitFor { late.asked }
            await s.dispatcher.setPaused(true)
            late.answer(Offer(id: Offer.ID("late"), label: "job late", config: Data("cfg".utf8)))
            try await waitFor { late.ended.map(\.1) == [.stopped] }
            #expect(late.ended.first?.0 == Offer.ID("late"))
            #expect(s.jobBoots.isEmpty)
            await s.shutDown()
        }

        @Test func withTheCapAtOneTheSecondJobWaitsForTheFirst() async throws {
            let s = try Served(maxVMs: 1)
            s.scheduler.add("1")
            s.scheduler.add("2")
            try await waitFor { s.jobBoots.count == 1 }
            try await Task.sleep(for: .milliseconds(300))
            #expect(s.jobBoots.count == 1)

            let first = try #require(await s.state().vms.first)
            await s.dispatcher.stop(first.id)
            try await waitFor { s.jobBoots.count == 2 && s.scheduler.ending("1") != nil }
            #expect(s.scheduler.ending("1") == .stopped)
            await s.shutDown()
        }

        @Test func aSchedulerOfferingMoreThanTheCapIsNotAskedForMore() async throws {
            let s = try Served(maxVMs: 2)
            for i in 1...5 { s.scheduler.add("\(i)") }
            try await waitFor { s.jobBoots.count == 2 }
            try await Task.sleep(for: .milliseconds(300))
            #expect(s.jobBoots.count == 2)
            #expect(s.scheduler.asked == 2, "no offer is taken while no slot is free")
            #expect(await s.state().vms.count == 2)
            await s.shutDown()
        }

        @Test func noOfferIsTakenWhileTheDiskLacksRoomForTheVMsWholeDisk() async throws {
            let space = Space(), slots = FreeSlots()
            space.set(gib: Supervisor.diskFloorGiB + 6)
            let s = try Served(maxVMs: 1, slots: slots, space: space)
            s.scheduler.add("1")
            let held = "low on disk: 26.0 GiB free, 27.0 GiB needed: no new Linux job starts"
            try await waitFor { s.logged.lines.contains(held) }

            #expect(await s.state().lowOnDisk)
            #expect(s.scheduler.asked == 0 && s.jobBoots.isEmpty)
            #expect(slots.free(.linux) == 0 && slots.lowOnDisk(.linux), "the scheduler tells GitHub it has no room")

            // Released only with room to spare, so a small change on the Mac does not flip it.
            space.set(gib: Supervisor.diskFloorGiB + 7)
            try await s.recheckDisk()
            try await s.recheckDisk()
            #expect(s.scheduler.asked == 0)
            space.set(gib: Supervisor.diskFloorGiB + 8)
            try await s.recheckDisk()
            try await waitFor { s.jobBoots.count == 1 }
            #expect(await !s.state().lowOnDisk, "at its cap, a kind shows no word")
            #expect(s.logged.lines.contains("room on disk again for a Linux job"))
            await s.shutDown()
        }

        @Test func theFloorCountsOnlyWhatIsFreeNow() async throws {
            let space = Space()
            space.set(FreeDisk(now: UInt64(Supervisor.diskFloorGiB - 1) << 30, purging: 1000 << 30))
            let s = try Served(space: space)
            s.scheduler.add("1")
            try await waitFor {
                s.logged.lines.contains("low on disk: 19.0 GiB free now, 20.0 GiB needed: no new Linux job starts")
            }
            #expect(s.scheduler.asked == 0)
            await s.shutDown()
        }

        @Test func noOfferIsTakenBeforeTheFirstLookAtTheDisk() async throws {
            let space = Space()
            space.close()
            let s = try Served(space: space)
            s.scheduler.add("1")
            try await waitFor { s.logged.lines.contains("the base disk is ready") }
            try await Task.sleep(for: .milliseconds(300))
            #expect(s.scheduler.asked == 0)

            space.open()
            try await waitFor { s.jobBoots.count == 1 }
            await s.shutDown()
        }

        /// A slot freed at the cap is not offered on the word of a read from before.
        @Test func aVMThatEndsAtTheCapWithTooLittleDiskFreesNoSlot() async throws {
            let space = Space(), slots = FreeSlots()
            space.set(gib: Supervisor.diskFloorGiB + 7 + 3)
            let s = try Served(maxVMs: 1, slots: slots, space: space)
            s.scheduler.add("1")
            try await waitFor { s.jobBoots.count == 1 && slots.lowOnDisk(.linux) }
            #expect(await !s.state().lowOnDisk, "at its cap, a kind shows no word")

            space.set(gib: Supervisor.diskFloorGiB + 3)
            let first = try #require(await s.state().vms.first)
            await s.dispatcher.stop(first.id)
            try await waitFor { s.scheduler.ending("1") != nil }
            #expect(slots.free(.linux) == 0 && s.scheduler.asked == 1)
            try await waitForAsync { await s.state().lowOnDisk }
            #expect(s.scheduler.asked == 1)
            await s.shutDown()
        }

        @Test func roomThatReturnsAtTheCapReleasesTheHoldAtTheNextLook() async throws {
            let space = Space(), slots = FreeSlots()
            space.set(gib: Supervisor.diskFloorGiB + 7 + 3)
            let s = try Served(maxVMs: 1, slots: slots, space: space)
            s.scheduler.add("1")
            try await waitFor { s.jobBoots.count == 1 && slots.lowOnDisk(.linux) }

            space.set(gib: 100)
            try await s.recheckDisk()
            try await waitFor { !slots.lowOnDisk(.linux) }
            #expect(s.logged.lines.contains("room on disk again for a Linux job"))
            #expect(await !s.state().lowOnDisk)
            await s.shutDown()
        }

        @Test func aRunningVMsWholeDiskCountsAgainstTheNext() async throws {
            let space = Space()
            space.set(gib: Supervisor.diskFloorGiB + 7 + 6)
            let s = try Served(maxVMs: 2, space: space)
            s.scheduler.add("1")
            s.scheduler.add("2")
            try await waitFor {
                s.jobBoots.count == 1
                    && s.logged.lines.contains("low on disk: 33.0 GiB free, 34.0 GiB needed: no new Linux job starts")
            }
            #expect(s.scheduler.asked == 1)

            let first = try #require(await s.state().vms.first)
            await s.dispatcher.stop(first.id)
            try await waitFor { s.jobBoots.count == 2 }
            await s.shutDown()
        }

        @Test func eachChangeOfRoomLogsOneLineHoweverOftenItIsRead() async throws {
            let space = Space()
            space.set(gib: 0)
            let s = try Served(space: space)
            try await waitFor { s.logged.lines.contains { $0.hasPrefix("low on disk") } }
            for _ in 0..<3 { try await s.recheckDisk() }
            space.set(gib: 100)
            for _ in 0..<3 { try await s.recheckDisk() }
            try await waitFor { s.scheduler.asked == 1 }

            #expect(s.logged.lines.filter { $0.hasPrefix("low on disk") }.count == 1)
            #expect(s.logged.lines.filter { $0 == "room on disk again for a Linux job" }.count == 1)
            await s.shutDown()
        }

        @Test func aPauseAndAStopWhileHeldForDiskTakeNoOffer() async throws {
            let space = Space()
            space.set(gib: 0)
            let s = try Served(space: space)
            s.scheduler.add("1")
            try await waitFor { s.logged.lines.contains { $0.hasPrefix("low on disk") } }

            await s.dispatcher.setPaused(true)
            await s.dispatcher.setPaused(false)
            try await s.recheckDisk()
            #expect(await s.state().lowOnDisk)
            #expect(s.scheduler.asked == 0 && s.jobBoots.isEmpty)
            // The run ends while held.
            await s.shutDown()
            #expect(s.scheduler.asked == 0)
        }

        @Test func anAskInFlightIsDroppedWhenTheRoomGoes() async throws {
            let space = Space(), slots = FreeSlots()
            let s = try Served(maxVMs: 2, slots: slots, space: space)
            s.scheduler.add("1")
            try await waitFor { s.jobBoots.count == 1 && s.scheduler.asked == 2 }

            space.set(gib: Supervisor.diskFloorGiB + 7 + 6)
            try await s.recheckDisk()
            try await waitFor { slots.free(.linux) == 0 && !s.scheduler.waiting }
            #expect(await s.state().lowOnDisk)
            s.scheduler.add("2")
            #expect(s.jobBoots.count == 1, "no job is taken past the room")
            #expect(s.scheduler.asked == 2 && s.scheduler.ending("2") == nil, "the offer stays with its scheduler")
            await s.shutDown()
        }

        /// An offer taken with room left that another VM then used up.
        @Test func anOfferThatLostTheRaceForRoomFailsAndHandsItsSlotBack() async throws {
            let space = Space()
            let a = FakeScheduler(), b = FakeScheduler()
            let s = try Served(maxVMs: 1, schedulers: [a, b], space: space)
            a.add("1")
            b.add("2")
            try await waitForAsync {
                let queued = await s.state().queued.count
                return s.jobBoots.count == 1 && queued == 1
            }
            space.set(gib: Supervisor.diskFloorGiB + 6)

            let first = try #require(await s.state().vms.first)
            await s.dispatcher.stop(first.id)
            // Both end as stopped: the VM by its stop, the offer by Catflap's own refusal.
            try await waitFor { a.ending("1") != nil && b.ending("2") != nil }
            #expect(a.ending("1") == .stopped && b.ending("2") == .stopped)
            #expect(s.logged.lines.contains { $0.hasPrefix("refused job ") && $0.hasSuffix(": low on disk") })

            // The slot came back: with room, the next offer runs.
            space.set(gib: 100)
            try await s.recheckDisk()
            a.add("3")
            b.add("4")
            try await waitFor { s.jobBoots.count == 2 }
            await s.shutDown()
        }

        /// Not a failure of the job's: GitHub hears it at once, and the runner waits for nothing.
        @Test func aJobStoppedForTheMacsDiskEndsAsStopped() async throws {
            let space = Space()
            let s = try Served(space: space, diskWatch: .milliseconds(20))
            s.scheduler.add("1")
            try await waitForAsync { await s.state().vms.first?.startedAt != nil }
            space.set(gib: Supervisor.diskStopGiB - 1)
            try await waitFor { s.scheduler.ending("1") != nil }
            #expect(s.scheduler.ending("1") == .stopped)
            #expect(s.logged.lines.contains { $0.hasPrefix("stopping job 1") && $0.contains("disk is almost full") })
            await s.shutDown()
        }

        @Test func aMacOSBaseBuildAndAJobCountAgainstOneRoom() async throws {
            let space = Space()
            space.set(gib: Supervisor.diskFloorGiB + 7 + 6)
            let s = try Served(space: space)
            let build = UUID(), reserve = s.supervisor.reserve
            #expect(reserve.claim(build, 7 << 30, free: .success(try await space.read())) == nil)
            s.scheduler.add("1")
            try await waitFor {
                s.logged.lines.contains("low on disk: 33.0 GiB free, 34.0 GiB needed: no new Linux job starts")
            }
            #expect(s.jobBoots.isEmpty)

            reserve.release(build)
            try await s.recheckDisk()
            try await waitFor { s.jobBoots.count == 1 }
            #expect(reserve.claim(build, 7 << 30, free: .success(try await space.read())) != nil, "the job holds its room")
            await s.shutDown()
            #expect(reserve.total == 0)
        }

        @Test func freeDiskThatCannotBeReadHoldsEveryJobAndSaysWhy() async throws {
            let space = Space()
            space.set(bytes: nil)
            let s = try Served(space: space)
            s.scheduler.add("1")
            try await waitFor {
                s.logged.lines.contains("low on disk: free disk cannot be read: no such volume: no new Linux job starts")
            }
            #expect(s.scheduler.asked == 0)
            await s.shutDown()
        }

        @Test func aMegabyteLabelIsShownShortAndCleanAndChangesNothingElse() async throws {
            let s = try Served()
            let label = "\u{1b}[31mred\u{202e}\n" + String(repeating: "x", count: 1 << 20)
            s.scheduler.add("1", label: label)
            try await waitFor { s.jobBoots.count == 1 }
            let vm = try #require(await s.state().vms.first)
            #expect(vm.label.count == Offer.maxLabel)
            #expect(vm.label.hasPrefix("[31mred"))
            #expect(!vm.label.unicodeScalars.contains { $0.properties.generalCategory == .control || $0.value == 0x202E })
            let boot = try #require(s.jobBoots.first)
            #expect(boot.spec.cpus == 3)
            try await waitFor { s.jobBoots.first?.config.hasPrefix("catflap-config") == true }
            #expect(!boot.config.contains("xxxxxxxx"), "the label never reaches the VM")
            await s.shutDown()
        }

        @Test func theOfferReachesTheVMOnlyOnItsConfigDisk() async throws {
            let s = try Served()
            let secret = Data("one-job-config-\(UUID())".utf8)
            s.scheduler.add("1", config: secret)
            try await waitFor { s.jobBoots.first?.config.hasPrefix("catflap-config") == true }
            let boot = try #require(s.jobBoots.first)
            #expect(boot.config.contains("export 'CATFLAP_OFFER=\(secret.base64EncodedString())'"))
            #expect(boot.config.contains("exec '/usr/local/bin/catflap-with-docker' 'run'"))
            #expect(!boot.spec.commandLine.contains(secret.base64EncodedString()))
            #expect(boot.configAtStart.allSatisfy { $0 == 0 })
            await s.shutDown()
        }

        @Test func anOversizedOfferStartsNoVMAndFreesItsSlot() async throws {
            let s = try Served(maxVMs: 1)
            s.scheduler.add("big", config: Data(count: Offer.maxConfig + 1))
            s.scheduler.add("ok")
            try await waitFor { s.scheduler.ending("big") != nil && s.clock.sleeping == 1 }
            #expect(s.scheduler.ending("big") == .failed("config too large"))
            s.clock.advance(by: Dispatcher<ManualClock>.pause)
            try await waitFor { s.jobBoots.count == 1 }
            await s.shutDown()
        }

        @Test func aJobThatNeverStartsIsStoppedAtFiveMinutes() async throws {
            let s = try Served()
            s.scheduler.add("1")
            try await waitFor { s.jobBoots.count == 1 && s.clock.sleeping == 2 }
            s.clock.advance(by: .seconds(5 * 60 - 1))
            try await Task.sleep(for: .milliseconds(200))
            #expect(s.scheduler.ending("1") == nil)
            s.clock.advance(by: .seconds(1))
            try await waitFor { s.scheduler.ending("1") != nil }
            #expect(s.scheduler.ending("1") == .outcome(.timedOut))
            await s.shutDown()
        }

        @Test func aJobThatStartedRunsUntilThirtyMinutes() async throws {
            let s = try Served()
            s.scheduler.add("1")
            try await waitFor { s.jobBoots.count == 1 && s.clock.sleeping == 2 }
            s.scheduler.markStarted("1")
            // The start limit's sleep gives way to a second job limit sleep.
            try await waitFor { s.clock.sleeping(due: Settings.defaultJobLimit) == 2 }
            #expect(s.clock.sleeping == 2)
            s.clock.advance(by: .seconds(29 * 60))
            try await Task.sleep(for: .milliseconds(200))
            #expect(s.scheduler.ending("1") == nil)
            s.clock.advance(by: .seconds(60))
            try await waitFor { s.scheduler.ending("1") != nil }
            #expect(s.scheduler.ending("1") == .outcome(.timedOut))
            await s.shutDown()
        }

        @Test func aVMStillRunningThirtySecondsAfterItsJobIsOverIsStopped() async throws {
            let s = try Served()
            s.scheduler.add("1")
            try await waitFor { s.jobBoots.count == 1 && s.clock.sleeping == 2 }
            s.scheduler.markStarted("1")
            s.scheduler.markDone("1")
            try await waitFor { s.clock.sleeping == 3 }
            s.clock.advance(by: Dispatcher<ManualClock>.doneGrace - .seconds(1))
            try await Task.sleep(for: .milliseconds(200))
            #expect(s.scheduler.ending("1") == nil)
            s.clock.advance(by: .seconds(1))
            try await waitFor { s.scheduler.ending("1") != nil }
            #expect(s.scheduler.ending("1") == .runnerLost, "runner lost, not timed out")
            #expect(s.logged.lines.contains("ended job 1: failed: runner lost"))
            await s.shutDown()
        }

        @Test func theJobsNameIsMarkedPrivateInItsStartAndEndLines() async throws {
            let s = try Served()
            s.scheduler.add("1")
            try await waitFor { s.jobBoots.count == 1 && s.clock.sleeping == 2 }
            s.scheduler.markStarted("1")
            s.scheduler.markDone("1")
            try await waitFor { s.clock.sleeping == 3 }
            s.clock.advance(by: Dispatcher<ManualClock>.doneGrace)
            try await waitFor { s.logged.lines.contains { $0.hasPrefix("ended ") } }
            #expect(s.logged.marked.contains("starting [job 1]"), "\(s.logged.marked)")
            #expect(s.logged.marked.contains { $0.hasPrefix("ended [job 1]: ") }, "\(s.logged.marked)")
            await s.shutDown()
        }

        @Test func aJobThatSucceededWhoseVMIsSlowToEndIsNotFailed() async throws {
            let s = try Served()
            s.scheduler.add("1")
            try await waitFor { s.jobBoots.count == 1 && s.clock.sleeping == 2 }
            s.scheduler.markStarted("1")
            s.scheduler.markDone("1", .succeeded)
            try await waitFor { s.clock.sleeping == 3 }
            s.clock.advance(by: Dispatcher<ManualClock>.doneGrace)
            try await waitFor { s.scheduler.ending("1") != nil }
            #expect(s.scheduler.ending("1") == .outcome(.exited(0)))
            #expect(s.logged.lines.contains { $0.contains("did not shut down by itself") && $0.contains("succeeded") })
            #expect(!s.logged.lines.contains { $0.contains("failed") })
            await s.shutDown()
        }

        @Test func aJobCancelledWhoseVMIsStillUpIsStopped() async throws {
            let s = try Served()
            s.scheduler.add("1")
            try await waitFor { s.jobBoots.count == 1 && s.clock.sleeping == 2 }
            s.scheduler.markStarted("1")
            s.scheduler.markDone("1", .cancelled)
            try await waitFor { s.clock.sleeping == 3 }
            s.clock.advance(by: Dispatcher<ManualClock>.doneGrace)
            try await waitFor { s.scheduler.ending("1") != nil }
            #expect(s.scheduler.ending("1") == .stopped)
            await s.shutDown()
        }

        @Test func aJobOfUnknownResultWhoseVMIsStillUpIsRunnerLost() async throws {
            let s = try Served()
            s.scheduler.add("1")
            try await waitFor { s.jobBoots.count == 1 && s.clock.sleeping == 2 }
            s.scheduler.markStarted("1")
            s.scheduler.markDone("1", .unknown)
            try await waitFor { s.clock.sleeping == 3 }
            s.clock.advance(by: Dispatcher<ManualClock>.doneGrace)
            try await waitFor { s.scheduler.ending("1") != nil }
            #expect(s.scheduler.ending("1") == .runnerLost)
            await s.shutDown()
        }

        @Test func aJobOverBeforeItStartedIsStoppedNotLost() async throws {
            let s = try Served()
            s.scheduler.add("1")
            try await waitFor { s.jobBoots.count == 1 && s.clock.sleeping == 2 }
            s.scheduler.markDone("1", .succeeded)
            try await waitFor { s.clock.sleeping == 3 }
            s.clock.advance(by: Dispatcher<ManualClock>.doneGrace)
            try await waitFor { s.scheduler.ending("1") != nil }
            #expect(s.scheduler.ending("1") == .stopped)
            await s.shutDown()
        }

        @Test func aVMThatEndsWithinTheGraceAfterItsJobEndsWithItsResult() async throws {
            let s = try Served()
            s.scheduler.add("1")
            try await waitFor { s.jobBoots.count == 1 && s.clock.sleeping == 2 }
            s.scheduler.markStarted("1")
            s.scheduler.markDone("1")
            try await waitFor { s.clock.sleeping == 3 }
            s.engine.exit(1)
            try await waitFor { s.scheduler.ending("1") != nil }
            #expect(s.scheduler.ending("1") == .jobFailed)
            await s.shutDown()
        }

        /// GitHub's runner exits 0 whatever its job did, and the result can come after the VM's end.
        @Test(arguments: [
            (.failed, 0, .jobFailed), (.unknown, 0, .jobFailed), (.cancelled, 0, .stopped),
            (.succeeded, 1, .outcome(.exited(0))),
        ] as [(JobResult, Int32, Ending)])
        func aResultThatComesAfterTheVMsEndDecidesAndHoldsNoSlot(result: JobResult, code: Int32, ending: Ending) async throws {
            let s = try Served(maxVMs: 1)
            s.scheduler.add("1")
            try await waitFor { s.jobBoots.count == 1 && s.clock.sleeping == 2 }
            s.scheduler.markStarted("1")
            try await waitFor { s.clock.sleeping(due: Settings.defaultJobLimit) == 2 }
            s.engine.exit(1, code: code)
            s.scheduler.add("2")
            try await waitFor { s.jobBoots.count == 2 }
            #expect(s.scheduler.ending("1") == nil, "the slot is free, the ending waits for the result")
            s.scheduler.markDone("1", result)
            try await waitFor { s.scheduler.ending("1") != nil }
            #expect(s.scheduler.ending("1") == ending)
            #expect(await s.state().recent.first?.ending == ending)
            await s.shutDown()
        }

        @Test(arguments: [(true, 0, .failed("no result")), (true, 3, .outcome(.exited(3))), (false, 0, .failed("no job"))]
            as [(Bool, Int32, Ending)])
        func withNoResultInTimeExitZeroIsNoPassAndAnotherCodeCounts(
            started: Bool, code: Int32, ending: Ending
        ) async throws {
            let s = try Served()
            s.scheduler.add("1")
            try await waitFor { s.jobBoots.count == 1 && s.clock.sleeping == 2 }
            if started {
                s.scheduler.markStarted("1")
                try await waitFor { s.clock.sleeping(due: Settings.defaultJobLimit) == 2 }
            }
            s.engine.exit(1, code: code)
            try await waitFor { s.clock.sleeping(due: Dispatcher<ManualClock>.resultWait) == 1 }
            #expect(s.scheduler.ending("1") == nil)
            s.clock.advance(by: Dispatcher<ManualClock>.resultWait)
            try await waitFor { s.scheduler.ending("1") != nil }
            #expect(s.scheduler.ending("1") == ending)
            await s.shutDown()
        }

        @Test func aStopWhileTheResultIsAwaitedEndsTheWait() async throws {
            let s = try Served()
            s.scheduler.add("1")
            try await waitFor { s.jobBoots.count == 1 && s.clock.sleeping == 2 }
            s.engine.exit(1)
            try await waitFor { s.clock.sleeping(due: Dispatcher<ManualClock>.resultWait) == 1 }
            await s.dispatcher.stop(try #require(await s.state().vms.first?.id))
            try await waitFor { s.scheduler.ending("1") != nil }
            #expect(s.scheduler.ending("1") == .stopped)
            await s.shutDown()
        }

        @Test func oneVMsFailureTouchesNoOther() async throws {
            // Boot 0 is the prep VM, 1 the first job, 2 the second.
            let s = try Served(engine: FakeEngine(hang: true, failBoots: [2]))
            s.scheduler.add("1")
            try await waitFor { s.jobBoots.count == 1 }
            s.scheduler.add("2")
            try await waitFor { s.scheduler.ending("2") != nil }
            #expect(s.scheduler.ending("2") == .failed("boot failed"))
            try await waitFor { s.clock.sleeping == 3 }
            s.clock.advance(by: Dispatcher<ManualClock>.pause)
            s.scheduler.add("3")
            try await waitFor { s.jobBoots.count == 3 }
            #expect(s.scheduler.ending("1") == nil)
            #expect(await s.state().vms.count == 2)
            await s.shutDown()
        }

        /// The next ask goes out while the VM still boots; its failure drops that ask.
        @Test func aFailedVMHoldsTheNextOfferForThePauseEvenWithAnAskInFlight() async throws {
            // Boot 0 is the prep VM, 1 the first job.
            let s = try Served(engine: FakeEngine(hang: true, failBoots: [1]))
            s.scheduler.add("1")
            try await waitFor { s.scheduler.ending("1") != nil }
            #expect(s.scheduler.ending("1") == .failed("boot failed"))
            try await waitFor { !s.scheduler.waiting && s.clock.sleeping == 1 }
            s.scheduler.add("2")
            #expect(s.jobBoots.count == 1)
            s.clock.advance(by: Dispatcher<ManualClock>.pause)
            try await waitFor { s.jobBoots.count == 2 }
            #expect(!s.logged.lines.contains { $0.hasPrefix("a scheduler failed") }, "\(s.logged.lines)")
            await s.shutDown()
        }

        @Test func stoppingServeStopsEveryVMAndLeavesNothing() async throws {
            let s = try Served()
            s.scheduler.add("1")
            s.scheduler.add("2")
            try await waitFor { s.jobBoots.count == 2 }
            s.task.cancel()
            _ = await s.task.result
            try await waitFor { s.scheduler.ended.count == 2 }
            #expect(s.scheduler.ending("1") == .stopped)
            #expect(s.scheduler.ending("2") == .stopped)
            #expect(s.engine.machines.allSatisfy { $0.stopCalls >= 1 })
            #expect(s.fixture.ourFiles().isEmpty)
            #expect(try await s.fixture.supervisor(s.engine).leftovers().isEmpty)
            s.fixture.remove()
        }

        @Test func theStateShowsRunningVMsAndTheLastFewEndedJobs() async throws {
            let s = try Served(engine: FakeEngine(console: "catflap-exit 0\n"))
            s.scheduler.givesResults = false
            s.scheduler.add("1", label: "repo · build")
            try await waitFor { s.scheduler.ending("1") != nil }
            var state = await s.state()
            #expect(state.vms.isEmpty)
            #expect(state.recent.first?.label == "repo · build")
            #expect(state.recent.first?.ending == .outcome(.exited(0)))
            #expect(state.recent.first?.startedAt != nil)
            for i in 2...8 { s.scheduler.add("\(i)") }
            try await waitFor { s.scheduler.ended.count == 8 }
            state = await s.state()
            #expect(state.recent.count == Dispatcher<ManualClock>.recentCount)
            #expect(!state.recent.contains { $0.label == "repo · build" }, "the oldest ended job ages out")
            await s.shutDown()
        }

        /// The image wrote its os-release, so the words are cleaned and cut like a label.
        @Test func aLinuxJobsSystemComesFromItsFirstConsoleLineCleanedAndCut() async throws {
            let line = "catflap-system Ubuntu\u{202E}\u{7} 24.04 " + String(repeating: "x", count: 100) + "\nhello\n"
            let s = try Served(engine: FakeEngine(console: line, hang: true))
            s.scheduler.add("1")
            try await waitForAsync { await s.state().vms.first?.system != nil }
            let vm = try #require(await s.state().vms.first)
            #expect(vm.guest == .linux)
            #expect(vm.system?.hasPrefix("Ubuntu 24.04 xxx") == true)
            #expect(vm.system?.count == Offer.maxSystem)
            await s.shutDown()
        }

        @Test func theStateStreamCarriesEachChange() async throws {
            let s = try Served()
            var it = s.dispatcher.states.makeAsyncIterator()
            #expect(await it.next()?.vms.isEmpty == true)
            s.scheduler.add("1", label: "streamed")
            var seen: Dispatcher<ManualClock>.State?
            while let next = await it.next() {
                if next.vms.first?.startedAt != nil {
                    seen = next
                    break
                }
            }
            #expect(seen?.vms.first?.label == "streamed")
            await s.shutDown()
        }

        @Test func aRunningVMShowsItsLabelStartAndWhatItWasGiven() async throws {
            let s = try Served()
            s.scheduler.add("1", label: "repo · test")
            try await waitForAsync { await s.state().vms.first?.startedAt != nil }
            let state = await s.state()
            let vm = try #require(state.vms.first)
            #expect(vm.label == "repo · test")
            #expect(vm.startedAt != nil)
            #expect(state.cpusGiven == 3 && state.memoryGiBGiven == 5)
            await s.shutDown()
        }
    }
}

@Suite struct SettingsTests {
    func load(_ json: String) throws -> Settings {
        let url = FileManager.default.temporaryDirectory.appending(path: "catflap-settings-\(UUID()).json")
        try json.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        return try Settings.load(url)
    }

    @Test func limitsDefaultToThirtyAndFiveMinutes() throws {
        let s = try load(#"{"image": "alpine:3", "command": ["true"]}"#)
        #expect(s.jobLimit == .seconds(1800))
        #expect(s.startLimit == .seconds(300))
        #expect(s.maxVMs == 1)
        #expect(s.schedulers.isEmpty)
    }

    @Test func readsEveryField() throws {
        let s = try load(
            #"""
            {"image": "ghcr.io/actions/actions-runner:latest", "setup": "actions-runner", "command": ["a", "b"],
             "cpus": 6, "memoryGiB": 12, "diskGiB": 40, "maxVMs": 3, "jobLimitMinutes": 45, "startLimitMinutes": 2,
             "schedulers": [{"kind": "x", "options": {"k": "v"}}]}
            """#)
        #expect(
            s == Settings(
                image: "ghcr.io/actions/actions-runner:latest", setup: "actions-runner", command: ["a", "b"], cpus: 6,
                memoryGiB: 12, diskGiB: 40, maxVMs: 3, jobLimit: .seconds(2700), startLimit: .seconds(120),
                schedulers: [SchedulerSettings(kind: "x", options: ["k": "v"])]))
    }

    @Test func refusesWhatCannotRun() {
        for json in [
            #"{"image": "-x", "command": ["true"]}"#, #"{"image": "alpine:3", "command": []}"#,
            #"{"image": "alpine:3", "command": ["true"], "maxVMs": 0}"#,
            #"{"image": "alpine:3", "command": ["true"], "jobLimitMinutes": 0}"#, "{",
        ] {
            #expect(throws: CatflapError.self, "\(json)") { try load(json) }
        }
    }

    func message(_ body: () throws -> Settings) -> String {
        do { _ = try body() } catch { return "\(error)" }
        return "no error"
    }

    @Test func anUnknownKeyIsRefusedByName() {
        #expect(message { try load(#"{"image": "alpine:3", "command": ["true"], "maxVM": 4}"#) }.contains("unknown key maxVM"))
        #expect(
            message { try load(#"{"image": "alpine:3", "command": ["true"], "schedulers": [{"kind": "x", "option": {}}]}"#) }
                .contains("unknown key option"))
    }

    @Test func aHugeNumberIsRefusedWithoutATrap() {
        for key in ["cpus", "memoryGiB", "diskGiB", "maxVMs", "jobLimitMinutes", "startLimitMinutes"] {
            let text = message { try load(#"{"image": "alpine:3", "command": ["true"], "\#(key)": 9223372036854775807}"#) }
            #expect(text.contains("\(key) must be"), "\(key)")
        }
    }

    @Test func aMissingFileSaysSoAndOnlyARefusalGivesTheSandboxHint() throws {
        let missing = FileManager.default.temporaryDirectory.appending(path: "catflap-none-\(UUID()).json")
        #expect(message { try Settings.load(missing) } == "no settings file \(missing.lastPathComponent)")
        let locked = FileManager.default.temporaryDirectory.appending(path: "catflap-locked-\(UUID()).json")
        try "{}".write(to: locked, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: locked) }
        chmod(locked.path, 0)
        #expect(message { try Settings.load(locked) }.contains("sandbox"))
    }
}

extension VMSuites {
    @Suite struct SetupScriptTests {
        @Test func aBaseIsKeyedByItsImageAndItsSetupScript() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let engine = FakeEngine(console: "catflap-exit 0\n")
            let s = f.supervisor(engine)
            var j = job()
            j.setup = SetupScript(name: "one", content: "echo one\n")
            _ = try await s.run(j) { _ in }
            _ = try await s.run(j) { _ in }
            j.setup = SetupScript(name: "one", content: "echo changed\n")
            _ = try await s.run(j) { _ in }
            j.setup = nil
            _ = try await s.run(j) { _ in }
            #expect(engine.modes == ["prep", "run", "run", "prep", "run", "prep", "run"])
            #expect(engine.boots[0].config.contains("setup_script='echo one\n'"))
            #expect(!engine.boots[5].config.contains("setup_script"))
        }

        @Test func onlyAPlainNameLoadsAScriptFromTheGivenFolder() throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "catflap-setup-\(UUID())")
            let dir = root.appending(path: "setup")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            try "echo hi\n".write(to: dir.appending(path: "runner-1.sh"), atomically: true, encoding: .utf8)
            // Files a bad name could reach if names were paths.
            try "echo out\n".write(to: root.appending(path: "outside.sh"), atomically: true, encoding: .utf8)
            try "echo up\n".write(to: dir.appending(path: "Up.sh"), atomically: true, encoding: .utf8)
            #expect(try SetupScript.load("runner-1", from: dir).content == "echo hi\n")
            for bad in ["../outside", "\(root.path)/outside", "Up", "", "-x", "missing"] {
                #expect(throws: CatflapError.self, "\(bad)") { try SetupScript.load(bad, from: dir) }
            }
        }
    }
}
