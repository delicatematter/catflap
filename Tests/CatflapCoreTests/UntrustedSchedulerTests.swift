import Foundation
import Testing

@testable import CatflapCore
@testable import CatflapHost
@testable import CatflapShared

/// A scheduler that misbehaves as told. Where it hangs it ignores
/// cancellation: it awaits a continuation that only `release` resumes.
final class Hostile: Scheduler, @unchecked Sendable {
    enum Call { case normal, hang, throwing }

    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    let inner = FakeScheduler()
    let nextOfferCall: Call
    let startedCall: Call
    let hangEnded: Bool
    /// Offered at once on every ask, each with a new id.
    let flood: Offer?
    let failure: String

    private let lock = NSLock()
    private var held: [CheckedContinuation<Void, Never>] = []
    private var _asked = 0
    var asked: Int { lock.withLock { _asked } }

    init(
        nextOffer: Call = .normal, started: Call = .normal, hangEnded: Bool = false, flood: Offer? = nil,
        failure: String = "no"
    ) {
        nextOfferCall = nextOffer
        startedCall = started
        self.hangEnded = hangEnded
        self.flood = flood
        self.failure = failure
    }

    private func hang() async {
        await withCheckedContinuation { c in lock.withLock { held.append(c) } }
    }

    /// Resumes every hung call.
    func release() {
        for c in lock.withLock({ () -> [CheckedContinuation<Void, Never>] in
            defer { held = [] }
            return held
        }) { c.resume() }
    }

    func nextOffer() async throws -> Offer {
        let n = lock.withLock {
            _asked += 1
            return _asked
        }
        switch nextOfferCall {
        case .hang: await hang()
        case .throwing: throw Failure(description: failure)
        case .normal: break
        }
        if var flood {
            flood.id = Offer.ID("flood-\(n)")
            return flood
        }
        return try await inner.nextOffer()
    }

    func started(_ id: Offer.ID) async throws -> JobLabel? {
        switch startedCall {
        case .hang: await hang()
        case .throwing: throw Failure(description: failure)
        case .normal: return try await inner.started(id)
        }
        return nil
    }

    func ended(_ id: Offer.ID, _ ending: Ending) async {
        if hangEnded { await hang() }
        await inner.ended(id, ending)
    }
}

/// True if `task` ends within `seconds` of real time.
func ends<T>(_ task: Task<T, Error>, within seconds: Double) async -> Bool {
    let done = TestFlag()
    let watcher = Task {
        _ = await task.result
        done.set()
    }
    defer { watcher.cancel() }
    for _ in 0..<Int(seconds * 20) {
        if done.isSet { return true }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return done.isSet
}

final class TestFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

extension VMSuites {
    @Suite struct UntrustedSchedulerTests {
        @Test func aStartedThatIgnoresCancellationStillStopsTheVMAtFiveMinutes() async throws {
            let h = Hostile(started: .hang)
            let s = try Served(schedulers: [h])
            h.inner.add("1")
            try await waitFor { s.jobBoots.count == 1 && s.clock.sleeping == 2 }
            s.clock.advance(by: .seconds(5 * 60 - 1))
            try await Task.sleep(for: .milliseconds(200))
            #expect(h.inner.ending("1") == nil)
            s.clock.advance(by: .seconds(1))
            try await waitFor { h.inner.ending("1") != nil }
            #expect(h.inner.ending("1") == .outcome(.timedOut))
            await s.shutDown()
            h.release()
        }

        @Test func aStartedThatIgnoresCancellationAndAnswersRunsToThirtyMinutes() async throws {
            let h = Hostile(started: .hang)
            let s = try Served(schedulers: [h])
            h.inner.add("1")
            try await waitFor { s.jobBoots.count == 1 && s.clock.sleeping == 2 }
            h.release()
            // The start limit's sleep gives way to a second job limit sleep.
            try await waitFor { s.clock.sleeping(due: Settings.defaultJobLimit) == 2 }
            #expect(s.clock.sleeping == 2)
            s.clock.advance(by: .seconds(29 * 60))
            try await Task.sleep(for: .milliseconds(200))
            #expect(h.inner.ending("1") == nil)
            s.clock.advance(by: .seconds(60))
            try await waitFor { h.inner.ending("1") != nil }
            #expect(h.inner.ending("1") == .outcome(.timedOut))
            await s.shutDown()
        }

        @Test func aStartedThatThrowsCountsAsNotStarted() async throws {
            let h = Hostile(started: .throwing)
            let s = try Served(schedulers: [h])
            h.inner.add("1")
            try await waitFor { s.jobBoots.count == 1 && s.clock.sleeping == 3 }
            #expect(h.inner.ending("1") == nil, "the VM is not stopped at once")
            s.clock.advance(by: .seconds(5 * 60))
            try await waitFor { h.inner.ending("1") != nil }
            #expect(h.inner.ending("1") == .outcome(.timedOut))
            await s.shutDown()
        }

        @Test func shutdownDoesNotWaitForANextOfferThatIgnoresCancellation() async throws {
            let h = Hostile(nextOffer: .hang)
            let s = try Served(schedulers: [h])
            try await waitFor { h.asked == 1 }
            s.task.cancel()
            #expect(await ends(s.task, within: 5))
            s.fixture.remove()
            h.release()
        }

        @Test func shutdownDoesNotWaitForAnEndedThatIgnoresCancellation() async throws {
            let h = Hostile(hangEnded: true)
            let s = try Served(schedulers: [h])
            h.inner.add("1")
            try await waitFor { s.jobBoots.count == 1 }
            s.task.cancel()
            #expect(await ends(s.task, within: 5))
            #expect(s.engine.machines.allSatisfy { $0.stopCalls >= 1 })
            #expect(try await s.fixture.supervisor(s.engine).leftovers().isEmpty)
            s.fixture.remove()
            h.release()
        }

        @Test func anOfferWhoseIdAlreadyHasAVMIsDropped() async throws {
            let s = try Served()
            s.scheduler.add("1\u{1b}[2J")
            s.scheduler.add("1\u{1b}[2J")
            try await waitFor { s.logged.lines.contains { $0.hasPrefix("dropped") } }
            #expect(s.jobBoots.count == 1)
            #expect(s.scheduler.ended.isEmpty, "the duplicate hears nothing")
            #expect(s.logged.lines.filter { $0.hasPrefix("dropped") } == ["dropped an offer whose id already has a VM: 1[2J"])
            await s.shutDown()
        }

        @Test func whatASchedulerThrowsReachesTheLogCleanAndShort() async throws {
            let h = Hostile(nextOffer: .throwing, failure: "\u{1b}]0;owned\u{7}" + String(repeating: "x", count: 1 << 20))
            let s = try Served(schedulers: [h])
            try await waitFor { s.logged.lines.contains { $0.hasPrefix("a scheduler failed") } }
            let line = try #require(s.logged.lines.first { $0.hasPrefix("a scheduler failed") })
            #expect(!line.unicodeScalars.contains { $0.value == 0x1b || $0.value == 0x07 })
            #expect(line.count <= "a scheduler failed: ".count + Offer.maxLabel)
            await s.shutDown()
        }

        @Test func aNextOfferThatThrowsIsAskedAgainAfterFiveSeconds() async throws {
            let h = Hostile(nextOffer: .throwing)
            let s = try Served(schedulers: [h])
            try await waitFor { h.asked == 1 && s.clock.sleeping == 1 }
            s.clock.advance(by: .seconds(4))
            try await Task.sleep(for: .milliseconds(200))
            #expect(h.asked == 1)
            s.clock.advance(by: .seconds(1))
            try await waitFor { h.asked == 2 }
            await s.shutDown()
        }

        @Test func aSchedulerThatRefusedOffersFloodDoesNotSpin() async throws {
            let h = Hostile(flood: Offer(id: Offer.ID("x"), label: "big", config: Data(count: Offer.maxConfig + 1)))
            let s = try Served(schedulers: [h])
            try await waitFor { h.asked == 1 && s.clock.sleeping == 1 }
            try await Task.sleep(for: .milliseconds(200))
            #expect(h.asked == 1)
            s.clock.advance(by: .seconds(5))
            try await waitFor { h.asked == 2 }
            await s.shutDown()
        }

        @Test func aSchedulerWhoseVMsFailAtOnceDoesNotSpin() async throws {
            // Boot 0 is the prep VM; every job VM fails to boot.
            let h = Hostile(flood: Offer(id: Offer.ID("x"), label: "ok", config: Data("c".utf8)))
            let s = try Served(maxVMs: 1, engine: FakeEngine(hang: true, failBoots: Set(1...100)), schedulers: [h])
            try await waitFor { s.jobBoots.count == 1 && s.clock.sleeping == 1 }
            try await Task.sleep(for: .milliseconds(200))
            #expect(h.asked == 1)
            #expect(s.jobBoots.count == 1)
            s.clock.advance(by: .seconds(5))
            try await waitFor { s.jobBoots.count == 2 }
            await s.shutDown()
        }

        @Test func anOfferThatGetsNoSlotWithinTheStartLimitEndsFailed() async throws {
            let a = FakeScheduler()
            let b = FakeScheduler()
            let s = try Served(maxVMs: 1, schedulers: [a, b])
            // Both ask while the slot is free; a scheduler asks only then.
            try await waitFor { a.asked == 1 && b.asked == 1 }
            a.add("a")
            b.add("b")
            // The winner's two limits, and the loser's wait for a slot.
            try await waitFor { s.jobBoots.count == 1 && s.clock.sleeping == 3 }
            let running = try #require(await s.state().vms.first?.label)
            let (winner, loser) = running == "job a" ? (a, b) : (b, a)
            winner.markStarted(running == "job a" ? "a" : "b")
            // The winner's start limit gives way to a second job limit sleep.
            try await waitFor { s.clock.sleeping(due: Settings.defaultJobLimit) == 2 && s.clock.sleeping == 3 }
            s.clock.advance(by: .seconds(5 * 60))
            try await waitFor { !loser.ended.isEmpty }
            #expect(loser.ended.first?.1 == .failed("no free slot within the start limit"))
            #expect(winner.ended.isEmpty)
            #expect(s.jobBoots.count == 1)
            await s.shutDown()
        }

        @Test func stopByIdStopsOnlyThatVM() async throws {
            let s = try Served()
            s.scheduler.add("1")
            s.scheduler.add("2")
            try await waitFor { s.jobBoots.count == 2 }
            let first = try #require(await s.state().vms.first { $0.label == "job 1" })
            await s.dispatcher.stop(first.id)
            try await waitFor { s.scheduler.ending("1") != nil }
            #expect(s.scheduler.ending("1") == .stopped)
            #expect(s.scheduler.ending("2") == nil)
            #expect(await s.state().vms.map(\.label) == ["job 2"])
            await s.shutDown()
        }

        @Test func serveStartsNoSchedulerUnlessTheCheckPasses() async throws {
            let s = try Served(check: .fake(passing: false))
            let result = await s.task.result
            #expect(throws: CheckFailed.self) { try result.get() }
            #expect(s.scheduler.asked == 0)
            #expect(s.engine.boots.isEmpty, "not even the base is built")
            #expect(CheckReport.fake(passing: false).failures == ["probe guest config:write accepted"])
            s.fixture.remove()
        }

        @Test func aBaseThatCannotBeBuiltAtStartIsTriedAgainWithBackoff() async throws {
            let s = try Served(engine: FakeEngine(hang: true, prepFailures: 2))
            try await waitFor { s.engine.modes == ["prep"] && s.clock.sleeping == 1 }
            #expect(s.logged.lines.filter { $0.hasPrefix("the base disk could not be built") }.count == 1)
            #expect(s.logged.lines.allSatisfy { !$0.contains("\n") })
            #expect(s.scheduler.asked == 0, "no scheduler before the base is built")
            s.clock.advance(by: .seconds(5))
            try await waitFor { s.engine.modes == ["prep", "prep"] && s.clock.sleeping == 1 }
            s.clock.advance(by: .seconds(9))
            try await Task.sleep(for: .milliseconds(200))
            #expect(s.engine.modes.count == 2, "the second wait is 10 s")
            s.clock.advance(by: .seconds(1))
            try await waitFor { s.scheduler.asked == 1 }
            #expect(s.engine.modes == ["prep", "prep", "prep"])
            await s.shutDown()
        }

        @Test func aSignalEndsTheWaitForTheBaseAtOnce() async throws {
            let s = try Served(engine: FakeEngine(hang: true, prepFailures: 1000))
            try await waitFor { s.clock.sleeping == 1 }
            s.task.cancel()
            #expect(await ends(s.task, within: 2))
            #expect(s.scheduler.asked == 0)
            s.fixture.remove()
        }

        @Test func afterItsPauseASchedulerIsAskedOnlyIfASlotIsStillFree() async throws {
            let a = Hostile(nextOffer: .throwing)
            let b = FakeScheduler()
            let s = try Served(maxVMs: 1, schedulers: [a, b])
            try await waitFor { a.asked == 1 && b.asked == 1 }
            b.add("b")
            try await waitFor { s.jobBoots.count == 1 }
            s.clock.advance(by: .seconds(5))
            try await Task.sleep(for: .milliseconds(300))
            #expect(a.asked == 1, "the slot went to the other scheduler")
            await s.shutDown()
        }

        @Test func aVMsOutputStateGoesWhenItEnds() async throws {
            let out = VMOutput(tty: true)
            let s = try Served(engine: FakeEngine(console: "hi\ncatflap-exit 0\n"), output: out)
            s.scheduler.givesResults = false
            s.scheduler.add("1")
            try await waitFor { s.scheduler.ending("1") != nil }
            #expect(out.count == 0)
            await s.shutDown()
        }

        @Test func serveBuildsTheBaseBeforeTakingAnOffer() async throws {
            let s = try Served(engine: FakeEngine(hang: true, prepDelay: .milliseconds(500)))
            try await waitFor { s.engine.modes == ["prep"] }
            #expect(s.scheduler.asked == 0, "no offer is asked for while the base is built")
            try await waitFor { s.scheduler.asked == 1 }
            s.scheduler.add("1")
            try await waitFor { s.jobBoots.count == 1 }
            #expect(s.engine.modes == ["prep", "run"])
            await s.shutDown()
        }
    }
}

@Suite struct LinePrefixTests {
    @Test func eachLineOfAVMsOutputStartsWithItsShortId() throws {
        let id = try #require(UUID(uuidString: "ABCDEF12-0000-0000-0000-000000000000"))
        var p = LinePrefix(id)
        let out = p.feed(Data("one\ntw".utf8)) + p.feed(Data("o\n\nthree".utf8))
        #expect(String(decoding: out, as: UTF8.self) == "[abcdef12] one\n[abcdef12] two\n[abcdef12] \n[abcdef12] three")
    }
}
