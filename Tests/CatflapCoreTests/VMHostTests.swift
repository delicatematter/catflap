import Darwin
import Foundation
import Testing
import XPC
import os

@testable import CatflapCore
@testable import CatflapHost
@testable import CatflapShared

/// A VM host behind an anonymous XPC listener in this process. It serves
/// with the service's own code; only what happens when the app is gone
/// differs: it ends the VMs and counts, where the service also exits.
final class XPCHost: @unchecked Sendable {
    let core: VMHostCore
    private let listener: xpc_connection_t
    private let lock = NSLock()
    private var peers: [xpc_connection_t] = []
    private var _gone = 0
    var gone: Int { lock.withLock { _gone } }

    init(_ core: VMHostCore) {
        self.core = core
        listener = xpc_connection_create(nil, nil)
        xpc_connection_set_event_handler(listener) { [self] peer in
            guard xpc_get_type(peer) == XPC_TYPE_CONNECTION else { return }
            lock.withLock { peers.append(peer) }
            HostService.accept(peer, core: core) { core in
                self.lock.withLock { self._gone += 1 }
                Task { await core.endAll() }
            }
        }
        xpc_connection_activate(listener)
    }

    func connection() -> HostConnection {
        let endpoint = XPCObject(raw: xpc_endpoint_create(listener))
        return HostConnection { xpc_connection_create_from_endpoint(endpoint.raw) }
    }

    /// As if the VM host process died: its end of every connection closes.
    func die() {
        for peer in lock.withLock({ peers }) { xpc_connection_cancel(peer) }
    }
}

/// A VM host whose chosen asks never answer, until it is abandoned. Its VMs
/// run until stopped. A stuck ask gives up
/// after 30 s, so a failing test still ends.
final class StuckHost: VMHost, @unchecked Sendable {
    enum Ask { case boot, finish, leftovers, ping, usage, freeDisk }
    let stuck: Set<Ask>
    /// A boot that waits for its cancel, then answers it.
    let slowBoot: Bool
    /// When set, the first job finds its base stale, and the prep that follows
    /// calls this; the job's boot then waits for `bootGate`.
    let stalePrep: (@Sendable () -> Void)?
    let bootGate = Latch()
    private var _staleGiven = false
    private let lock = NSLock()
    private var _boots = 0
    private var _finishes = 0
    private var _finished: Set<UUID> = []
    private var _abandoned = 0
    private var _usageAsks = 0
    var usageAsks: Int { lock.withLock { _usageAsks } }
    private let dropped = Latch()
    var boots: Int { lock.withLock { _boots } }
    var finishes: Int { lock.withLock { _finishes } }
    var abandoned: Int { lock.withLock { _abandoned } }

    init(stuck: Set<Ask> = [], slowBoot: Bool = false, stalePrep: (@Sendable () -> Void)? = nil) {
        self.stuck = stuck
        self.slowBoot = slowBoot
        self.stalePrep = stalePrep
    }

    /// Deaf to cancellation, like a host that is stuck.
    private func hang() async throws -> Never {
        let dropped = dropped
        await Task.detached {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { _ = try? await untrusted { await dropped.wait() } }
                group.addTask { try? await Task.sleep(for: .seconds(30)) }
                await group.next()
                group.cancelAll()
            }
        }.value
        throw CatflapError.hostGone
    }

    func boot(_ id: UUID, _ request: VMRequest, network: FileHandle, console: FileHandle) async throws -> Booted {
        let given = lock.withLock { _staleGiven }
        if request.mode == .prep {
            if given { stalePrep?() }
            return .fresh
        }
        if stalePrep != nil {
            if !given {
                lock.withLock { _staleGiven = true }
                throw NoBase()
            }
            let gate = bootGate
            try await untrusted { await gate.wait() }
        }
        lock.withLock { _boots += 1 }
        if stuck.contains(.boot) { try await hang() }
        if slowBoot { try await Task.sleep(for: .seconds(30)) }
        return .running
    }

    func wait(_ id: UUID) async throws {
        while !lock.withLock({ _finished.contains(id) || _abandoned > 0 }) { try await Task.sleep(for: .milliseconds(20)) }
    }

    func requestStop(_ id: UUID) async throws -> Bool { false }
    func finish(_ id: UUID, keepBase: Bool) async throws -> Bool {
        lock.withLock {
            _finishes += 1
            _finished.insert(id)
        }
        if stuck.contains(.finish) { try await hang() }
        return false
    }

    func leftovers() async throws -> [String] {
        if stuck.contains(.leftovers) { try await hang() }
        return []
    }

    func probe() async throws -> [CheckReport.Probe] { [] }

    func usage() async throws -> [UUID: VMUsage] {
        lock.withLock { _usageAsks += 1 }
        if stuck.contains(.usage) { try await hang() }
        return [:]
    }

    func ping() async throws {
        if stuck.contains(.ping) { try await hang() }
    }

    func abandon() {
        lock.withLock { _abandoned += 1 }
        dropped.open()
    }

    func macState() async throws -> MacState { MacState() }
    func freeDisk() async throws -> FreeDisk {
        if stuck.contains(.freeDisk) { try await hang() }
        return Space.plenty
    }
    func macReceive(build: String, size: Int64, from: FileHandle) async throws {}
    func macReceiveXcode(build: String, version: String, from: FileHandle) async throws {}
    func macAccept(build: String) async throws {}
    func macKeep(base: String?, image: String?) async throws {}
}

/// `inner`, except that a finish keeping a base waits for `release`, deaf
/// to cancellation, as a slow prune would.
final class SlowKeepHost: VMHost, @unchecked Sendable {
    let inner: any VMHost
    let release = Latch()
    private let lock = NSLock()
    private var _keeping = 0
    var keeping: Int { lock.withLock { _keeping } }

    init(_ inner: any VMHost) { self.inner = inner }

    func boot(_ id: UUID, _ request: VMRequest, network: FileHandle, console: FileHandle) async throws -> Booted {
        try await inner.boot(id, request, network: network, console: console)
    }
    func wait(_ id: UUID) async throws { try await inner.wait(id) }
    func requestStop(_ id: UUID) async throws -> Bool { try await inner.requestStop(id) }
    func finish(_ id: UUID, keepBase: Bool) async throws -> Bool {
        if keepBase {
            lock.withLock { _keeping += 1 }
            let release = release
            await Task.detached { await release.wait() }.value
        }
        return try await inner.finish(id, keepBase: keepBase)
    }
    func leftovers() async throws -> [String] { try await inner.leftovers() }
    func probe() async throws -> [CheckReport.Probe] { try await inner.probe() }
    func usage() async throws -> [UUID: VMUsage] { try await inner.usage() }
    func ping() async throws { try await inner.ping() }
    func abandon() { inner.abandon() }
    func macState() async throws -> MacState { try await inner.macState() }
    func freeDisk() async throws -> FreeDisk { try await inner.freeDisk() }
    func macReceive(build: String, size: Int64, from: FileHandle) async throws {
        try await inner.macReceive(build: build, size: size, from: from)
    }
    func macReceiveXcode(build: String, version: String, from: FileHandle) async throws {
        try await inner.macReceiveXcode(build: build, version: version, from: from)
    }
    func macAccept(build: String) async throws { try await inner.macAccept(build: build) }
    func macKeep(base: String?, image: String?) async throws { try await inner.macKeep(base: base, image: image) }
}

/// A dispatcher on `host`. The grace runs on a clock of its own, so moving
/// the dispatcher's clock never ends one.
struct StuckServed {
    let host: StuckHost
    let grace = ManualClock()
    let served: Served

    init(_ host: StuckHost, clock: ManualClock = ManualClock()) throws {
        self.host = host
        let fixture = try Fixture()
        let grace = grace
        served = try Served(
            maxVMs: 1, clock: clock, fixture: fixture,
            supervisor: Supervisor(
                host: host, relay: fixture.relay, hostBundle: fixture.root,
                grace: { try await grace.sleep(for: $0) }))
    }

    var clock: ManualClock { served.clock }
    var scheduler: FakeScheduler { served.scheduler }

    /// The host is lost: the job failed, and `run` ended with the error.
    func expectLost() async throws {
        try await waitFor { scheduler.ending("1") != nil }
        #expect(scheduler.ending("1") == .failed("the VM host stopped answering"))
        #expect(host.abandoned == 1)
        // Bounded, so a run that never ends fails the test instead of hanging it.
        let task = served.task
        let ended = OneShot<Result<Void, Error>>()
        Task { ended.set(.success(await task.result)) }
        Task {
            try? await Task.sleep(for: .seconds(10))
            ended.set(.failure(CatflapError("run did not end")))
        }
        let result = try await ended.value()
        #expect(throws: CatflapError.self) { try result.get() }
        #expect("\(result)".contains("the VM host stopped answering"))
        #expect(await served.state().vms.isEmpty)
        task.cancel()
        served.fixture.remove()
    }
}

extension VMSuites {
    @Suite struct VMHostTests {
        @Test func theVMHostReadsTheFreeDiskOfItsVolume() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            var s = fixture.supervisor(FakeEngine())
            s.freeDisk = nil
            let free = try await s.readFreeDisk().get()
            #expect(free.now > 0 && free.purging >= free.now)
        }

        @Test func whenTheVMHostDiesItsJobFailsAndItsSlotIsFree() async throws {
            let fixture = try Fixture()
            let engine = FakeEngine(hang: true)
            let host = XPCHost(fixture.host(engine))
            let s = try Served(maxVMs: 1, engine: engine, fixture: fixture, supervisor: fixture.supervisor(host))
            s.scheduler.add("1")
            try await waitFor { s.jobBoots.count == 1 && s.clock.sleeping == 2 }

            host.die()

            try await waitFor { s.scheduler.ending("1") != nil }
            #expect(s.scheduler.ending("1") == .failed("the VM host stopped"))
            #expect(await s.state().vms.isEmpty)
            #expect(engine.machines.last?.stopCalls ?? 0 >= 1)
            // A failed VM pauses its scheduler; then the freed slot takes the next job.
            try await waitFor { s.clock.sleeping == 1 }
            s.clock.advance(by: Dispatcher<ManualClock>.pause)
            s.scheduler.add("2")
            try await waitFor { s.jobBoots.count == 2 }
            await s.shutDown()
        }


        @Test func aHostStoppedDuringAStopIsLostAndEndsServe() async throws {
            let s = try StuckServed(StuckHost(stuck: [.finish, .ping]))
            s.scheduler.add("1")
            try await waitFor { s.host.boots == 1 }
            // The start limit passes; the host is asked to stop the VM and never answers.
            s.clock.advance(by: .seconds(5 * 60))
            try await waitFor { s.host.finishes == 1 && s.grace.sleeping == 1 }
            s.grace.advance(by: Supervisor.pingEvery)
            try await waitFor { s.grace.sleeping(due: .seconds(10)) == 1 }
            s.grace.advance(by: .seconds(9))
            try await Task.sleep(for: .milliseconds(200))
            #expect(s.scheduler.ending("1") == nil)
            s.grace.advance(by: .seconds(1))
            try await s.expectLost()
        }

        enum End: CaseIterable { case guestStops, ownerStops, bootIsCancelled }

        /// A ping does not go through the actor, so the host's own deadline ends a host whose actor is stuck.
        @Test(arguments: End.allCases)
        func aStuckActorEndsTheHostTenSecondsAfterAVMShouldHaveEnded(_ end: End) async throws {
            let f = try Fixture()
            defer { f.remove() }
            try freshBase(f, "alpine:3")
            let now = OSAllocatedUnfairLock(initialState: Duration.zero)
            let host = OSAllocatedUnfairLock<XPCHost?>(initialState: nil), left = Flag()
            let engine = FakeEngine(hang: true)
            let core = VMHostCore(
                engine: engine, kernel: f.root, initrd: f.root, stateDirectory: f.state, bases: BaseStore(directory: f.bases),
                ownProbes: { [] }, now: { now.withLock { $0 } }, leave: {
                    left.set()
                    host.withLock { $0 }?.die()
                })
            let served = XPCHost(core)
            host.withLock { $0 = served }
            var s = Supervisor(
                host: served.connection(), relay: f.relay, hostBundle: f.root, grace: { try await Task.sleep(for: $0 / 20) })
            s.stopGrace = .seconds(4)
            let stuck = Stuck()
            defer { stuck.release() }
            let started = Flag(), supervisor = s
            func start() -> Task<Outcome, Error> {
                Task {
                    try await supervisor.run(
                        job(), bootLimit: { try await Task.sleep(for: .seconds(60)) }, limit: { try await Task.sleep(for: .seconds(60)) },
                        lifetime: .seconds(120), started: { started.set() }, output: { _ in })
                }
            }
            let running = end == .bootIsCancelled ? nil : start()
            if running != nil { try await waitFor { started.isSet } }
            Task { await core.block(stuck) }
            try await waitFor { stuck.isBlocking }
            let run = running ?? start()
            // Longer than a ping has on this clock: the pings are answered.
            try await Task.sleep(for: .seconds(1))
            #expect(!supervisor.loss.isLost)

            if end == .guestStops { engine.exit(0) } else { run.cancel() }
            // Overdue before the VM's own two minutes: the app asked for the stop. The clock never
            // goes back, since the deadline is set from it at a moment this test does not see.
            try await waitFor {
                now.withLock { $0 += .milliseconds(500) }
                return core.deadlines.overdue
            }
            #expect(now.withLock { $0 } < .seconds(120))
            core.checkDeadlines()
            #expect(left.isSet)
            // Lets a run on a host that did not leave end, so the test fails and does not hang.
            stuck.release()
            _ = await run.result
        }

        /// A slow finish of one VM, as when it deletes tens of GB, is no other VM's trouble.
        @Test func aVMStopsWhileTheHostsFileWorkForAnotherIsStuck() async throws {
            let f = try Fixture()
            defer { f.remove() }
            try freshBase(f, "alpine:3")
            let gate = Latch()
            let engine = FakeEngine(hang: true, prepGate: gate)
            let s = f.supervisor(engine)
            let run = Task { try await s.run(job()) { _ in } }
            try await waitFor { engine.modes == ["run"] }
            let prep = Task { try await s.prepare("debian:12", setup: nil) }
            try await waitFor { engine.modes == ["run", "prep"] }
            // The host reads the new base's first bytes: from a pipe, it waits until they are written.
            let disk = engine.boots[1].spec.disks[0].url.path
            #expect(unlink(disk) == 0 && mkfifo(disk, 0o600) == 0)
            gate.open()
            var pipe: Int32 = -1
            try await waitFor {
                pipe = open(disk, O_WRONLY | O_NONBLOCK)
                return pipe >= 0
            }

            let ended = Flag()
            run.cancel()
            let watch = Task {
                _ = await run.result
                ended.set()
            }
            try await waitFor { ended.isSet }
            #expect(engine.machines[0].stopCalls >= 1)

            #expect(write(pipe, "base", 4) == 4)
            close(pipe)
            try await prep.value
            await watch.value
        }

        @Test func theHostAnswersWhileItDeletesAMacOSBase() async throws {
            let f = try Fixture()
            defer { f.remove() }
            try sealFakeBase(f)
            let macos = f.root.appending(path: "macos")
            for i in 0..<5000 { _ = FileManager.default.createFile(atPath: macos.appending(path: "base-26C62/\(i)").path, contents: nil) }
            let host = f.supervisor(FakeEngine()).host
            let keep = Task { try await host.macKeep(base: nil, image: nil) }
            try await eventually {
                let state = try await host.macState()
                let names = try FileManager.default.contentsOfDirectory(atPath: macos.path)
                return state.bases.isEmpty && names.contains { $0.hasPrefix("old-") }
            }
            try await keep.value
            #expect(try FileManager.default.contentsOfDirectory(atPath: macos.path).isEmpty)
        }

        @Test func aBootThatOutlastsTheStartLimitFailsAndFreesItsSlot() async throws {
            let s = try StuckServed(StuckHost(slowBoot: true))
            s.scheduler.add("1")
            try await waitFor { s.host.boots == 1 }
            s.clock.advance(by: .seconds(5 * 60 - 1))
            try await Task.sleep(for: .milliseconds(200))
            #expect(s.scheduler.ending("1") == nil)
            s.clock.advance(by: .seconds(1))
            try await waitFor { s.scheduler.ending("1") != nil }
            #expect(s.scheduler.ending("1") == .failed("the VM did not start in time"))
            #expect(s.host.abandoned == 0)
            try await waitFor { s.clock.sleeping == 1 }
            s.clock.advance(by: Dispatcher<ManualClock>.pause)
            s.scheduler.add("2")
            try await waitFor { s.host.boots == 2 }
            await s.served.shutDown()
        }

        @Test func aBaseRebuiltForAJobStartsTheStartLimitAgain() async throws {
            let clock = ManualClock()
            let s = try StuckServed(StuckHost(stalePrep: { clock.advance(by: .seconds(6 * 60)) }), clock: clock)
            s.scheduler.add("1")
            // The prep took 6 minutes; the boot now takes 4 more.
            try await waitFor { clock.now.offset >= .seconds(6 * 60) }
            try await waitFor { clock.sleeping(due: Settings.defaultStartLimit) == 1 }
            s.clock.advance(by: .seconds(4 * 60))
            try await Task.sleep(for: .milliseconds(200))
            s.host.bootGate.open()
            try await waitForAsync { await s.served.state().vms.first?.startedAt != nil }
            #expect(s.scheduler.ending("1") == nil)
            await s.served.shutDown()
        }

        @Test func timeTheMacSpentAsleepDoesNotLoseAHostThatAnswers() async throws {
            let s = try StuckServed(StuckHost())
            s.scheduler.add("1")
            try await waitFor { s.host.boots == 1 }
            s.scheduler.markStarted("1")
            try await waitFor { s.clock.sleeping(due: Settings.defaultJobLimit) == 2 }
            // Twenty minutes asleep: wall time only, with a wait out the whole time.
            s.clock.advance(by: .seconds(20 * 60))
            try await Task.sleep(for: .milliseconds(500))
            #expect(s.host.abandoned == 0)
            #expect(s.scheduler.ending("1") == nil)
            try await waitForAsync { await s.served.state().vms.first?.startedAt != nil }
            await s.served.shutDown()
        }

        @Test func aSlowFinishIsWaitedForWhileThePingsAnswer() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let host = SlowKeepHost(XPCHost(f.host(FakeEngine())).connection())
            let grace = ManualClock()
            let s = Supervisor(host: host, relay: f.relay, hostBundle: f.root, grace: { try await grace.sleep(for: $0) })
            let prep = Task { try await s.prepare("alpine:3", setup: nil) }
            try await waitFor { host.keeping == 1 && grace.sleeping == 1 }
            for _ in 0..<13 {
                try await waitFor { grace.sleeping(due: Supervisor.pingEvery) == 1 }
                grace.advance(by: Supervisor.pingEvery)
            }
            try await waitFor { grace.sleeping(due: Supervisor.pingEvery) == 1 }
            #expect(!s.loss.isLost)
            host.release.open()
            try await prep.value
            #expect(f.ourFiles().isEmpty)
        }

        @Test func aWaitForTheStoreThatOutlastsTheStartLimitFailsAndFreesItsSlot() async throws {
            let s = try Served(maxVMs: 1)
            try await waitFor { s.logged.lines.contains("the base disk is ready") }
            let held = open(s.fixture.bases.path, O_RDONLY)
            #expect(flock(held, LOCK_EX) == 0)
            s.scheduler.add("1")
            try await waitForAsync { await s.state().vms.count == 1 }
            s.clock.advance(by: .seconds(5 * 60))
            try await waitFor { s.scheduler.ending("1") != nil }
            #expect(s.scheduler.ending("1") == .failed("the VM did not start in time"))
            #expect(s.jobBoots.isEmpty)
            close(held)
            try await waitFor { s.clock.sleeping == 1 }
            s.clock.advance(by: Dispatcher<ManualClock>.pause)
            s.scheduler.add("2")
            try await waitFor { s.jobBoots.count == 1 }
            await s.shutDown()
        }

        /// The store is held throughout, as while a job's base is built.
        @Test func theCheckBootsOneVMOverABlankReadOnlyBaseAndNeedsNoStore() async throws {
            let f = try Fixture()
            defer { f.remove() }
            try FileManager.default.createDirectory(at: f.bases, withIntermediateDirectories: true)
            let held = open(f.bases.path, O_RDONLY)
            #expect(flock(held, LOCK_EX) == 0)
            defer { close(held) }
            let engine = FakeEngine(console: "probe public github.com:443 open\n\ncatflap-exit 0\n")

            let check = Task { try await f.supervisor(engine).linuxProbe() }
            let limit = Task {
                try await Task.sleep(for: .seconds(20))
                check.cancel()
            }
            defer { limit.cancel() }
            let (probes, outcome, _) = try await check.value

            #expect(outcome == .exited(0))
            #expect(probes.map(\.target) == ["github.com:443"])
            #expect(engine.modes == ["check"], "no prep VM, which would download")
            let boot = try #require(engine.boots.first)
            #expect(boot.spec.disks.map(\.readOnly) == [true, false, true], "as a job VM's")
            #expect(boot.contents(0).count == 64 * 1024 && boot.contents(0).allSatisfy { $0 == 0 })
            #expect(f.baseFiles().isEmpty && f.ourFiles().isEmpty)
        }

        @Test func aHostThatStopsAnsweringDuringTheChecksBootIsLostWithinFifteenSeconds() async throws {
            let f = try Fixture()
            defer { f.remove() }
            // Stopped whole, like SIGSTOP: neither the boot nor a ping answers.
            let host = StuckHost(stuck: [.boot, .ping])
            let grace = ManualClock()
            let s = Supervisor(
                host: host, relay: f.relay, hostBundle: f.root, grace: { try await grace.sleep(for: $0) })
            let check = Task { _ = try await s.linuxProbe() }
            try await waitFor { host.boots == 1 && grace.sleeping == 1 }
            grace.advance(by: .seconds(5))
            try await waitFor { grace.sleeping == 1 }
            #expect(!s.loss.isLost, "a ping has its 10 s to answer")
            grace.advance(by: .seconds(10))
            let error = await #expect(throws: CatflapError.self) { try await check.value }
            #expect(error?.description == "the VM host stopped answering")
            #expect(host.abandoned == 1)
        }

        @Test func theServiceAnswersAPing() async throws {
            let f = try Fixture()
            defer { f.remove() }
            try await XPCHost(f.host(FakeEngine())).connection().ping()
        }

        @Test func aBootThatWaitsLongIsNotLostWhileThePingsAnswer() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let host = StuckHost(stuck: [.boot])
            let grace = ManualClock()
            let s = Supervisor(
                host: host, relay: f.relay, hostBundle: f.root, grace: { try await grace.sleep(for: $0) })
            let check = Task { _ = try await s.linuxProbe() }
            try await waitFor { host.boots == 1 }
            for _ in 0..<12 {
                try await waitFor { grace.sleeping == 1 }
                grace.advance(by: .seconds(5))
            }
            try await Task.sleep(for: .milliseconds(200))
            #expect(!s.loss.isLost && host.abandoned == 0)
            check.cancel()
            host.abandon()
            _ = try? await check.value
        }

        @Test func aHostStoppedDuringTheLeftoversAskIsLostAndEveryLaterAskFailsAtOnce() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let host = StuckHost(stuck: [.leftovers, .ping])
            let grace = ManualClock()
            let s = Supervisor(
                host: host, relay: f.relay, hostBundle: f.root, grace: { try await grace.sleep(for: $0) })
            let ask = Task { try await s.leftovers() }
            try await waitFor { grace.sleeping == 1 }
            grace.advance(by: Supervisor.pingEvery)
            try await waitFor { grace.sleeping(due: .seconds(10)) == 1 }
            grace.advance(by: .seconds(10))
            await #expect(throws: CatflapError.self) { try await ask.value }
            #expect(host.abandoned == 1)
            let error = await #expect(throws: CatflapError.self) { try await s.run(job()) { _ in } }
            #expect(error?.description == "the VM host stopped answering")
            #expect(host.boots == 0)
        }

        @Test func aVMPastItsLifetimeMakesTheHostLeave() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let now = OSAllocatedUnfairLock(initialState: Duration.zero)
            let left = OSAllocatedUnfairLock(initialState: 0)
            let core = deadmanHost(f, FakeEngine(prepDelay: .seconds(30)), now: now, left: left)
            let id = UUID()
            #expect(try await core.boot(id, prepRequest(lifetime: .seconds(60)), network: devNull(), console: devNull()) == .running)
            now.withLock { $0 = .seconds(59) }
            core.checkDeadlines()
            #expect(left.withLock { $0 } == 0)
            now.withLock { $0 = .seconds(61) }
            core.checkDeadlines()
            #expect(left.withLock { $0 } == 1)
        }

        @Test func aVMThatOutlivesItsStopByTenSecondsMakesTheHostLeave() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let now = OSAllocatedUnfairLock(initialState: Duration.zero)
            let left = OSAllocatedUnfairLock(initialState: 0)
            let engine = FakeEngine(prepDelay: .seconds(30), stopHangs: true)
            let core = deadmanHost(f, engine, now: now, left: left)
            let id = UUID()
            _ = try await core.boot(id, prepRequest(lifetime: .seconds(3600)), network: devNull(), console: devNull())
            now.withLock { $0 = .seconds(100) }
            // Virtualization.framework's queue is stuck: the stop never comes back.
            let stop = Task { try await core.finish(id, keepBase: false) }
            try await waitFor { engine.machines.first?.stopCalls == 1 }
            now.withLock { $0 = .seconds(109) }
            core.checkDeadlines()
            #expect(left.withLock { $0 } == 0)
            now.withLock { $0 = .seconds(111) }
            core.checkDeadlines()
            #expect(left.withLock { $0 } == 1)
            stop.cancel()
        }


        @Test func whenTheAppIsGoneTheVMHostStopsEveryVMAndLeavesNothing() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let engine = FakeEngine(hang: true)
            let host = XPCHost(f.host(engine))
            let connection = host.connection()
            let s = Supervisor(host: connection, relay: f.relay, hostBundle: f.root, grace: { try await Task.sleep(for: $0) })
            let a = Task { try await s.run(job()) { _ in } }
            let b = Task { try await s.run(job()) { _ in } }
            try await waitFor { engine.modes.filter { $0 == "run" }.count == 2 }

            // What the host sees when the app's process dies.
            connection.abandon()

            try await waitFor { engine.machines.filter { $0.stopCalls > 0 }.count == 3 }
            #expect(host.gone >= 1)
            try await waitFor { f.ourFiles().isEmpty }
            for run in [a, b] {
                await #expect(throws: CatflapError.self) { try await run.value }
            }
        }

        @Test func stoppingABootingVMLeavesTheHostServing() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let gate = Latch()
            let engine = FakeEngine(hang: true, jobBootGate: gate)
            let host = XPCHost(f.host(engine))
            let s = Supervisor(host: host.connection(), relay: f.relay, hostBundle: f.root, grace: { try await Task.sleep(for: $0) })
            let run = Task { try await s.run(job()) { _ in } }
            try await waitFor { engine.modes.contains("run") }

            run.cancel()
            gate.open()
            await #expect(throws: CancellationError.self) { try await run.value }
            // Answered after the boot's cancel, which travels on the same connection.
            #expect(try await s.leftovers().isEmpty)
            #expect(host.gone == 0, "the host ended every VM, as if the app were gone")
        }

        @Test func aFinishThatOvertakesItsBootLeavesNoVM() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let engine = FakeEngine(hang: true)
            let core = f.host(engine)
            let id = UUID()
            let request = VMRequest(
                mode: .prep, image: "alpine:3", setup: nil, config: Data("x".utf8), cpus: 1, memoryGiB: 1, diskGiB: 1,
                lifetime: .seconds(60))
            let pipe = Pipe()

            try await core.finish(id, keepBase: false)
            await #expect(throws: CancellationError.self) {
                try await core.boot(id, request, network: pipe.fileHandleForWriting, console: pipe.fileHandleForWriting)
            }
            #expect(engine.boots.isEmpty)
            #expect(f.ourFiles().isEmpty)
        }

        @Test func theVMHostsProbesComeFromItsOwnProcess() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let core = VMHostCore(
                engine: FakeEngine(), kernel: f.root, initrd: f.root, stateDirectory: f.state,
                bases: BaseStore(directory: f.bases),
                ownProbes: { [CheckReport.Probe(kind: .host, target: "network", result: "pid-\(getpid())")] })
            let probes = try await XPCHost(core).connection().probe()
            #expect(probes.first { $0.target == "network" }?.result == "pid-\(getpid())")
        }

        @Test func aConnectionTryIsOpenOnlyWhenSomethingAnswers() throws {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            defer { close(fd) }
            var sa = sockaddr_in()
            sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sa.sin_family = sa_family_t(AF_INET)
            inet_pton(AF_INET, "127.0.0.1", &sa.sin_addr)
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let bound = withUnsafeMutablePointer(to: &sa) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, len) == 0 && listen(fd, 1) == 0 && getsockname(fd, $0, &len) == 0
                }
            }
            #expect(bound)
            let port = UInt16(bigEndian: sa.sin_port)
            #expect(tryConnect("127.0.0.1", port) == "open")
            close(fd)
            #expect(tryConnect("127.0.0.1", port) == "failed")
        }

        @Test func theCheckReadsTheEntitlementsFromTheSignature() throws {
            let f = try Fixture()
            defer { f.remove() }
            let binary = f.root.appending(path: "signed")
            try FileManager.default.copyItem(at: f.relay, to: binary)
            func sign(_ keys: [String]) throws -> String {
                let plist = f.root.appending(path: "e.plist")
                try PropertyListSerialization.data(
                    fromPropertyList: Dictionary(uniqueKeysWithValues: keys.map { ($0, true) }), format: .xml, options: 0
                ).write(to: plist)
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
                p.arguments = ["-s", "-", "-f", "--entitlements", plist.path, binary.path]
                p.standardError = FileHandle.nullDevice
                try p.run()
                p.waitUntilExit()
                return signedEntitlements(binary)
            }
            let host = ["com.apple.security.app-sandbox", "com.apple.security.virtualization"]
            #expect(try sign(host) == "app-sandbox,virtualization")
            #expect(try sign(host + ["com.apple.security.network.client"]) == "app-sandbox,network.client,virtualization")
            #expect(try sign(host + ["keychain-access-groups"]) == "app-sandbox,keychain-access-groups,virtualization")
            #expect(signedEntitlements(f.root.appending(path: "missing")) == "unreadable")
        }
    }
}

/// Blocks the VM host's actor until released, as a hung system call would.
final class Stuck: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let blocking = Flag()
    var isBlocking: Bool { blocking.isSet }
    func block() {
        blocking.set()
        semaphore.wait()
    }
    func release() { semaphore.signal() }
}

extension VMHostCore {
    func block(_ stuck: Stuck) { stuck.block() }
}

/// A built base for `image`, so a job starts with no prep.
func freshBase(_ f: Fixture, _ image: String) throws {
    try FileManager.default.createDirectory(at: f.bases, withIntermediateDirectories: true)
    try Data("base".utf8).write(to: BaseStore(directory: f.bases).url(for: image))
}

func deadmanHost(
    _ f: Fixture, _ engine: FakeEngine, now: OSAllocatedUnfairLock<Duration>, left: OSAllocatedUnfairLock<Int>
) -> VMHostCore {
    VMHostCore(
        engine: engine, kernel: f.root, initrd: f.root, stateDirectory: f.state, bases: BaseStore(directory: f.bases),
        ownProbes: { [] }, now: { now.withLock { $0 } }, leave: { left.withLock { $0 += 1 } })
}

func prepRequest(lifetime: Duration) -> VMRequest {
    VMRequest(
        mode: .prep, image: "alpine:3", setup: nil, config: Data("x".utf8), cpus: 1, memoryGiB: 1, diskGiB: 1,
        lifetime: lifetime)
}

func devNull() -> FileHandle { FileHandle(forWritingAtPath: "/dev/null")! }
