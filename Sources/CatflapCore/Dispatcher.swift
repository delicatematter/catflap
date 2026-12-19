import Foundation
import os

/// Runs the configured schedulers: takes an offer only while a slot is free,
/// and runs each in its own VM with the settings' limits. Nothing runs while
/// no job waits.
///
/// A scheduler is not trusted (invariant 5). No limit, VM stop or shutdown
/// waits on one: each call runs in its own task, which is abandoned when
/// Catflap stops waiting.
public actor Dispatcher<C: Clock> where C.Duration == Duration {
    /// What the menu bar shows. CPU and memory are what each VM was given;
    /// use is not measured.
    public struct State: Sendable, Equatable {
        public var vms: [VM]
        /// The last few ended jobs, newest first. Kept in memory only.
        public var recent: [Ended]
        /// No new offer is taken; running VMs go on.
        public var paused: Bool
        public var cpusGiven: Int { vms.reduce(0) { $0 + $1.cpus } }
        public var memoryGiBGiven: Int { vms.reduce(0) { $0 + $1.memoryGiB } }

        public init(vms: [VM] = [], recent: [Ended] = [], paused: Bool = false) {
            self.vms = vms
            self.recent = recent
            self.paused = paused
        }
    }

    public struct VM: Sendable, Equatable, Identifiable {
        public var id: UUID
        public var label: String
        /// Once the VM is running; nil while it boots.
        public var startedAt: Date?
        public var cpus: Int
        public var memoryGiB: Int

        public init(id: UUID, label: String, startedAt: Date?, cpus: Int, memoryGiB: Int) {
            self.id = id
            self.label = label
            self.startedAt = startedAt
            self.cpus = cpus
            self.memoryGiB = memoryGiB
        }
    }

    public struct Ended: Sendable, Equatable {
        public var id: UUID
        public var label: String
        public var startedAt: Date?
        public var endedAt: Date
        public var ending: Ending

        public init(id: UUID, label: String, startedAt: Date?, endedAt: Date, ending: Ending) {
            self.id = id
            self.label = label
            self.startedAt = startedAt
            self.endedAt = endedAt
            self.ending = ending
        }
    }

    /// `run` throws this when the isolation check fails; no scheduler started.
    public struct CheckFailed: Error, CustomStringConvertible {
        public var report: CheckReport
        public var description: String { "the isolation check failed" }
    }

    public static var recentCount: Int { 5 }
    /// How long a scheduler waits after a failed VM, a refused offer or a thrown error.
    public static var pause: Duration { .seconds(5) }
    /// How long a VM may keep running after its scheduler says the job is over.
    public static var doneGrace: Duration { .seconds(30) }
    /// How long `serve` waits at shutdown for a scheduler to close its connection.
    public static var cleanupGrace: Duration { .seconds(10) }

    /// Every change of state, newest only, for one reader: the menu bar.
    public nonisolated let states: AsyncStream<State>
    public var current: State { state }
    private let publish: AsyncStream<State>.Continuation

    private let supervisor: Supervisor
    private var settings: Settings
    private var setup: SetupScript?
    private var schedulers: [any Scheduler]
    private let clock: C
    private let check: @Sendable () async throws -> CheckReport
    private let log: @Sendable (String) -> Void
    private let output: @Sendable (UUID, Data) -> Void
    /// Called once a VM's output is over.
    private let ended: @Sendable (UUID) -> Void

    /// Below zero after `apply` lowered the cap while more VMs ran.
    private var free: Int
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var tasks: [UUID: Task<Void, Never>] = [:]
    /// Offer ids with a VM, per scheduler by its settings and place in the list.
    private var live: Set<LiveOffer> = []
    private var pausedUntil: [Int: C.Instant] = [:]
    private var stopping = false
    private var state = State()
    /// Counts `apply` calls, so a VM of earlier settings touches no later scheduler.
    private var generation = 0
    /// Prepares the base and runs the schedulers of one generation.
    private var phase: Task<Void, Never>?
    /// The `nextOffer` calls in flight, dropped by a pause.
    private var asking: [UUID: Task<Offer, Error>] = [:]

    private struct LiveOffer: Hashable {
        var generation: Int
        var scheduler: Int
        var id: Offer.ID
    }

    /// `check` defaults to the isolation check; tests give their own.
    public init(
        supervisor: Supervisor, settings: Settings, setup: SetupScript?, schedulers: [any Scheduler], clock: C,
        check: (@Sendable () async throws -> CheckReport)? = nil,
        log: @escaping @Sendable (String) -> Void = { _ in }, output: @escaping @Sendable (UUID, Data) -> Void = { _, _ in },
        ended: @escaping @Sendable (UUID) -> Void = { _ in }
    ) {
        self.ended = ended
        self.supervisor = supervisor
        self.settings = settings
        self.setup = setup
        self.schedulers = schedulers
        self.clock = clock
        self.check = check ?? { try await supervisor.check() }
        self.log = log
        self.output = output
        free = settings.maxVMs
        (states, publish) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        publish.yield(state)
    }

    /// Runs the isolation check and prepares the base, then runs until
    /// cancelled. Stops every VM and returns once all have ended.
    public func run() async throws {
        defer { publish.finish() }
        let report = try await check()
        guard report.passed else { throw CheckFailed(report: report) }
        log("the isolation check passed")
        let loss = supervisor.loss
        let lost = await withTaskCancellationHandler {
            await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    try? await loss.wait()
                    return loss.isLost
                }
                group.addTask {
                    await self.runPhases()
                    return false
                }
                // The first to end, a lost host or a stop, ends the other.
                var lost = false
                for await ended in group {
                    if ended {
                        lost = true
                        stopAll()
                    }
                    group.cancelAll()
                }
                return lost
            }
        } onCancel: {
            Task { await self.stopAll() }
        }
        stopAll()
        // VM tasks are ours and never wait on a scheduler.
        while let task = tasks.values.first {
            await task.value
        }
        // The app cannot kill a lost host; ending this process ends it.
        if lost { throw CatflapError.hostLost }
    }

    /// A phase ends when cancelled, by `apply` or by a stop.
    private func runPhases() async {
        while !stopping && !Task.isCancelled && !supervisor.loss.isLost {
            let phase = Task { await self.runPhase() }
            self.phase = phase
            await withTaskCancellationHandler {
                await phase.value
            } onCancel: {
                phase.cancel()
            }
        }
    }

    private func runPhase() async {
        let generation = generation, settings = settings, setup = setup, schedulers = schedulers
        // So no job's time limit holds a first-time prep. A Mac may start
        // Catflap before its network is up, so a failed build is tried again.
        // With no scheduler no job comes, so nothing is built.
        var backoff = Backoff(first: Self.pause, most: .seconds(120))
        while !schedulers.isEmpty {
            do {
                try await supervisor.prepare(settings.image, setup: setup)
                log("the base disk is ready")
                break
            } catch {
                if Task.isCancelled || supervisor.loss.isLost { return }
                let wait = backoff.next()
                log("the base disk could not be built, trying again in \(wait): \(Offer.cleanLabel("\(error)"))")
                try? await clock.sleep(for: wait)
                if Task.isCancelled { return }
            }
        }
        await withTaskGroup(of: Void.self) { group in
            // Until cancelled, even with no scheduler.
            group.addTask {
                while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
            }
            for (i, scheduler) in schedulers.enumerated() {
                group.addTask { await self.serve(generation, i, scheduler) }
                group.addTask { await self.keepRunning(scheduler) }
            }
        }
    }

    /// Stops one VM. Its scheduler hears `stopped`.
    public func stop(_ id: UUID) {
        tasks[id]?.cancel()
    }

    /// While paused no scheduler is asked for an offer, and an ask in flight
    /// is dropped. Running VMs go on.
    public func setPaused(_ paused: Bool) {
        guard state.paused != paused else { return }
        state.paused = paused
        publish.yield(state)
        if paused {
            for task in asking.values { task.cancel() }
        }
        wakeAll()
    }

    /// New settings for VMs started from now on. With `schedulers`, the old
    /// schedulers stop and these start, after their base is built; with nil,
    /// the running schedulers go on. Running VMs go on with what they were
    /// given, and their ending goes to the scheduler that offered them.
    public func apply(_ settings: Settings, setup: SetupScript?, schedulers: [any Scheduler]?) {
        free += settings.maxVMs - self.settings.maxVMs
        self.settings = settings
        self.setup = setup
        if let schedulers {
            self.schedulers = schedulers
            generation += 1
            pausedUntil = [:]
            phase?.cancel()
        }
        wakeAll()
    }

    private func stopAll() {
        stopping = true
        phase?.cancel()
        for task in tasks.values { task.cancel() }
        wakeAll()
    }

    private func serve(_ generation: Int, _ index: Int, _ scheduler: any Scheduler) async {
        while !Task.isCancelled && !stopping {
            await waitForSlot()
            if let until = pausedUntil[index], clock.now < until {
                try? await clock.sleep(until: until, tolerance: nil)
                // Another scheduler may have taken the slot meanwhile.
                continue
            }
            if Task.isCancelled || stopping { break }
            let offer: Offer
            do {
                offer = try await ask(scheduler)
            } catch {
                if Task.isCancelled || stopping { break }
                if state.paused { continue }
                log("a scheduler failed: \(Offer.cleanLabel("\(error)"))")
                pause(index)
                continue
            }
            let key = LiveOffer(generation: generation, scheduler: index, id: offer.id)
            if live.contains(key) {
                log("dropped an offer whose id already has a VM: \(Offer.cleanLabel(offer.id.raw))")
                pause(index)
                continue
            }
            guard offer.config.count <= Offer.maxConfig else {
                log("refused an offer: its config is over \(Offer.maxConfig) bytes")
                tell(scheduler, offer.id, .failed("config too large"))
                pause(index)
                continue
            }
            // Another scheduler may have taken the last slot meanwhile.
            guard await takeSlot(within: settings.startLimit) else {
                if stopping || Task.isCancelled {
                    tell(scheduler, offer.id, .stopped)
                    break
                }
                tell(scheduler, offer.id, .failed("no free slot within the start limit"))
                continue
            }
            start(offer, key, scheduler, taken: clock.now)
        }
    }

    /// The scheduler's next offer, in a task a pause can drop.
    private func ask(_ scheduler: any Scheduler) async throws -> Offer {
        let id = UUID()
        let task = Task { try await untrusted { try await scheduler.nextOffer() } }
        asking[id] = task
        defer { asking[id] = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Runs `scheduler.run` until cancelled, then gives it `cleanupGrace` of
    /// real time to clean up before abandoning it.
    private nonisolated func keepRunning(_ scheduler: any Scheduler) async {
        let done = OneShot<Void>()
        let task = Task.detached {
            await scheduler.run()
            done.set(.success(()))
        }
        await withTaskCancellationHandler {
            _ = try? await done.value()
        } onCancel: {
            task.cancel()
            Task.detached {
                try? await Task.sleep(for: Self.cleanupGrace)
                done.set(.success(()))
            }
        }
    }

    private func pause(_ index: Int) {
        pausedUntil[index] = clock.now.advanced(by: Self.pause)
    }

    /// Never awaited: a scheduler's `ended` cannot hold anything up.
    private nonisolated func tell(_ scheduler: any Scheduler, _ id: Offer.ID, _ ending: Ending) {
        Task.detached { await scheduler.ended(id, ending) }
    }

    // MARK: Slots

    /// Returns at the next slot release, stop or deadline.
    private func waitForChange() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                if Task.isCancelled || stopping { c.resume() } else { waiters[id] = c }
            }
        } onCancel: {
            Task { await self.wake(id) }
        }
    }

    private func waitForSlot() async {
        while (free <= 0 || state.paused) && !stopping && !Task.isCancelled { await waitForChange() }
    }

    /// False if Catflap is stopping or no slot came free in time.
    private func takeSlot(within limit: Duration) async -> Bool {
        let deadline = clock.now.advanced(by: limit)
        let timer = Task { [clock] in
            try await clock.sleep(until: deadline, tolerance: nil)
            self.wakeAll()
        }
        defer { timer.cancel() }
        while true {
            if stopping || Task.isCancelled { return false }
            if free > 0 {
                free -= 1
                return true
            }
            if deadline <= clock.now { return false }
            await waitForChange()
        }
    }

    private func releaseSlot() {
        free += 1
        wakeAll()
    }

    private func wakeAll() {
        for waiter in waiters.values { waiter.resume() }
        waiters = [:]
    }

    private func wake(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume()
    }

    // MARK: VMs

    private func start(_ offer: Offer, _ key: LiveOffer, _ scheduler: any Scheduler, taken: C.Instant) {
        let label = Offer.cleanLabel(offer.label)
        let id = UUID()
        live.insert(key)
        state.vms.append(VM(id: id, label: label, startedAt: nil, cpus: settings.cpus, memoryGiB: settings.memoryGiB))
        publish.yield(state)
        log("starting \(label)")
        // The settings of this moment: a later `apply` does not change a running VM.
        let job = Job(
            image: settings.image, setup: setup, command: settings.command,
            environment: ["CATFLAP_OFFER": offer.config.base64EncodedString()], cpus: settings.cpus,
            memoryGiB: settings.memoryGiB, diskGiB: settings.diskGiB, timeout: settings.jobLimit)
        let startLimit = settings.startLimit, jobLimit = settings.jobLimit
        tasks[id] = Task {
            await self.runVM(
                id, job, offer, key, scheduler, startBy: taken.advanced(by: startLimit), startLimit: startLimit,
                jobLimit: jobLimit)
        }
    }

    /// `startBy` ends the start limit, which covers the wait for the store and
    /// the boot. A base rebuilt for the job starts the limit again.
    private func runVM(
        _ id: UUID, _ job: Job, _ offer: Offer, _ key: LiveOffer, _ scheduler: any Scheduler, startBy: C.Instant,
        startLimit: Duration, jobLimit: Duration
    ) async {
        let startBy = OSAllocatedUnfairLock(initialState: startBy)
        let ending: Ending
        let over = Flag()
        do {
            let clock = clock
            let outcome = try await supervisor.run(
                job, bootLimit: { try await clock.sleep(until: startBy.withLock { $0 }, tolerance: nil) },
                limit: limit(for: offer.id, scheduler, over: over, startBy: startBy, jobLimit: jobLimit),
                lifetime: startLimit + jobLimit,
                prepared: { startBy.withLock { $0 = clock.now.advanced(by: startLimit) } },
                started: { Task { await self.markStarted(id) } },
                output: { [output] in output(id, $0) })
            // Stopped after the job was over is not a timeout.
            ending = outcome == .timedOut && over.isSet ? .stopped : .outcome(outcome)
        } catch is CancellationError {
            ending = .stopped
        } catch {
            ending = .failed(Offer.cleanLabel("\(error)"))
        }
        if case .failed = ending, key.generation == generation { pause(key.scheduler) }
        live.remove(key)
        finish(id, ending)
        tell(scheduler, offer.id, ending)
    }

    /// Returns when the VM must stop: at the job limit, at `startBy` unless
    /// the scheduler said the job started before it, or `doneGrace` after the
    /// scheduler said the job is over.
    private nonisolated func limit(
        for offer: Offer.ID, _ scheduler: any Scheduler, over: Flag, startBy: OSAllocatedUnfairLock<C.Instant>,
        jobLimit: Duration
    ) -> @Sendable () async throws -> Void {
        let clock = clock
        return {
            let startBy = startBy.withLock { $0 }
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await clock.sleep(for: jobLimit) }
                group.addTask {
                    do {
                        try await untrusted { try await scheduler.done(offer) }
                    } catch {
                        if Task.isCancelled { throw CancellationError() }
                        // A scheduler that cannot say leaves the other limits.
                        while true { try await clock.sleep(for: jobLimit) }
                    }
                    try await clock.sleep(for: Self.doneGrace)
                    over.set()
                }
                group.addTask {
                    let startedInTime = try await withThrowingTaskGroup(of: Bool.self) { race in
                        race.addTask {
                            do {
                                try await untrusted { try await scheduler.started(offer) }
                                return true
                            } catch {
                                // Only our own cancellation ends the race; a scheduler's
                                // error, even a CancellationError, means not started.
                                if Task.isCancelled { throw CancellationError() }
                                try await clock.sleep(until: startBy, tolerance: nil)
                                return false
                            }
                        }
                        race.addTask {
                            try await clock.sleep(until: startBy, tolerance: nil)
                            return false
                        }
                        let first = try await race.next() ?? false
                        race.cancelAll()
                        return first
                    }
                    // Started: only the job limit is left, which the other task holds.
                    if startedInTime { try await clock.sleep(for: jobLimit) }
                }
                _ = try await group.next()
                group.cancelAll()
            }
        }
    }

    private func markStarted(_ id: UUID) {
        guard let i = state.vms.firstIndex(where: { $0.id == id }) else { return }
        state.vms[i].startedAt = Date()
        publish.yield(state)
    }

    private func finish(_ id: UUID, _ ending: Ending) {
        tasks[id] = nil
        ended(id)
        if let i = state.vms.firstIndex(where: { $0.id == id }) {
            let vm = state.vms.remove(at: i)
            state.recent.insert(
                Ended(id: id, label: vm.label, startedAt: vm.startedAt, endedAt: Date(), ending: ending), at: 0)
            state.recent = Array(state.recent.prefix(Self.recentCount))
            log("ended \(vm.label): \(ending)")
        }
        publish.yield(state)
        releaseSlot()
    }
}

/// Runs `body` in its own task and returns its result, or throws
/// CancellationError as soon as the caller is cancelled. The task is then
/// cancelled and abandoned, so a body that ignores cancellation holds nothing.
func untrusted<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
    let result = OneShot<T>()
    let task = Task.detached {
        do { result.set(.success(try await body())) } catch { result.set(.failure(error)) }
    }
    return try await withTaskCancellationHandler {
        try await result.value()
    } onCancel: {
        task.cancel()
        result.set(.failure(CancellationError()))
    }
}

/// A result set once; later sets are ignored.
final class OneShot<T: Sendable>: Sendable {
    private struct State {
        var result: Result<T, Error>?
        var waiter: CheckedContinuation<T, Error>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func set(_ r: Result<T, Error>) {
        let waiter = state.withLock { s -> CheckedContinuation<T, Error>? in
            guard s.result == nil else { return nil }
            s.result = r
            defer { s.waiter = nil }
            return s.waiter
        }
        waiter?.resume(with: r)
    }

    func value() async throws -> T {
        try await withCheckedThrowingContinuation { c in
            let ready = state.withLock { s -> Result<T, Error>? in
                if s.result == nil { s.waiter = c }
                return s.result
            }
            if let ready { c.resume(with: ready) }
        }
    }
}

/// Set once, read from any task.
final class Flag: Sendable {
    private let value = OSAllocatedUnfairLock(initialState: false)
    func set() { value.withLock { $0 = true } }
    var isSet: Bool { value.withLock { $0 } }
}
