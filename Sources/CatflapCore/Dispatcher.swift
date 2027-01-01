import CatflapShared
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
    /// What the menu bar shows. CPU and memory are what each VM was given.
    public struct State: Sendable, Equatable {
        public var vms: [VM]
        /// Offers that wait for a free slot.
        public var queued: [Queued]
        /// A base disk is being built before any scheduler is asked.
        public var building: Bool
        /// One per scheduler, in the settings' order.
        public var connections: [Connection]
        /// The last few ended jobs, newest first. Kept in memory only.
        public var recent: [Ended]
        /// No new offer is taken; running VMs go on.
        public var paused: Bool
        /// A scheduler takes no offer: the Mac's disk lacks room for one more VM.
        public var lowOnDisk: Bool
        /// No job starts: the last isolation check did not pass.
        public var held: Bool
        public var cpusGiven: Int { vms.reduce(0) { $0 + $1.cpus } }
        public var memoryGiBGiven: Int { vms.reduce(0) { $0 + $1.memoryGiB } }

        public init(
            vms: [VM] = [], queued: [Queued] = [], building: Bool = false, connections: [Connection] = [],
            recent: [Ended] = [], paused: Bool = false, lowOnDisk: Bool = false, held: Bool = false
        ) {
            self.vms = vms
            self.queued = queued
            self.building = building
            self.connections = connections
            self.recent = recent
            self.paused = paused
            self.lowOnDisk = lowOnDisk
            self.held = held
        }
    }

    public struct Queued: Sendable, Equatable, Identifiable {
        public var id: UUID
        public var job: JobLabel
        public var label: String { job.text }

        public init(id: UUID, job: JobLabel) {
            self.id = id
            self.job = job
        }

        public init(id: UUID, label: String) { self.init(id: id, job: JobLabel(name: label)) }
    }

    public struct VM: Sendable, Equatable, Identifiable {
        public var id: UUID
        public var job: JobLabel
        public var label: String { job.text }
        /// Once the VM is running; nil while it is prepared or boots.
        public var startedAt: Date?
        public var cpus: Int
        public var memoryGiB: Int
        /// The time limit it started with; it runs from `startedAt`.
        public var jobLimit: Duration
        public var guest: Guest
        /// A Linux guest's image as its os-release names it, like `Ubuntu 24.04`.
        /// The guest prints it, so it is shown and never acted on.
        public var system: String?

        public init(
            id: UUID, job: JobLabel, startedAt: Date?, cpus: Int, memoryGiB: Int,
            jobLimit: Duration = Settings.defaultJobLimit, guest: Guest = .linux, system: String? = nil
        ) {
            self.id = id
            self.job = job
            self.startedAt = startedAt
            self.cpus = cpus
            self.memoryGiB = memoryGiB
            self.jobLimit = jobLimit
            self.guest = guest
            self.system = system
        }

        public init(
            id: UUID, label: String, startedAt: Date?, cpus: Int, memoryGiB: Int,
            jobLimit: Duration = Settings.defaultJobLimit, guest: Guest = .linux
        ) {
            self.init(
                id: id, job: JobLabel(name: label), startedAt: startedAt, cpus: cpus, memoryGiB: memoryGiB,
                jobLimit: jobLimit, guest: guest)
        }
    }

    public struct Ended: Sendable, Equatable {
        public var id: UUID
        public var job: JobLabel
        public var label: String { job.text }
        public var startedAt: Date?
        public var endedAt: Date
        public var ending: Ending
        /// The VM host found the job's scratch disk filled.
        public var diskFull: Bool

        public init(id: UUID, job: JobLabel, startedAt: Date?, endedAt: Date, ending: Ending, diskFull: Bool = false) {
            self.id = id
            self.job = job
            self.startedAt = startedAt
            self.endedAt = endedAt
            self.ending = ending
            self.diskFull = diskFull
        }

        public init(id: UUID, label: String, startedAt: Date?, endedAt: Date, ending: Ending, diskFull: Bool = false) {
            self.init(
                id: id, job: JobLabel(name: label), startedAt: startedAt, endedAt: endedAt, ending: ending,
                diskFull: diskFull)
        }
    }

    public static var recentCount: Int { 5 }
    /// How long a scheduler waits after a failed VM, a refused offer or a thrown error.
    public static var pause: Duration { .seconds(5) }
    /// How long a VM may keep running after its scheduler says the job is over.
    public static var doneGrace: Duration { .seconds(30) }
    /// How long a job whose VM ended by itself waits for its scheduler's result.
    public static var resultWait: Duration { .seconds(10) }
    /// How long `serve` waits at shutdown for a scheduler to close its connection.
    public static var cleanupGrace: Duration { .seconds(10) }
    public static var diskRecheck: Duration { Supervisor.diskRecheck }
    /// Virtualization.framework runs at most two macOS guests at once.
    public static var macVMs: Int { MacSlots.most }
    /// What a macOS guest runs: the base's runner, given `CATFLAP_OFFER`.
    static var macCommand: [String] { ["/usr/local/libexec/catflap-runner"] }

    /// Every change of state, newest only, for one reader: the menu bar.
    public nonisolated let states: AsyncStream<State>
    public var current: State { state }
    private let publish: AsyncStream<State>.Continuation

    private let supervisor: Supervisor
    private var settings: Settings
    private var setup: SetupScript?
    /// What `run` starts; `apply` before then replaces it.
    private var initial: [any Scheduler]
    private let clock: C
    private let check: @Sendable () async throws -> CheckReport
    private let log: @Sendable (LogLine) -> Void
    private let output: @Sendable (UUID, Data) -> Void
    /// Called once a VM's output is over.
    private let ended: @Sendable (UUID) -> Void
    /// Called when a job starts running and when it ends.
    private let announce: @Sendable (JobEvent) -> Void

    /// Below zero after `apply` lowered the cap while more VMs ran.
    private var free: Int { didSet { publishSlots() } }
    /// macOS guests have slots of their own, over both macOS runners and a base build.
    private var macFree: Int { supervisor.macSlots.free }
    private let slots: FreeSlots
    private var macVMs: Set<UUID> = []
    /// The kinds of job held for room on the disk, by `Guest.isMac`.
    private var low: Set<Bool> = []
    /// No offer is taken before the first look at the disk.
    private var roomRead = false
    private let recheck: @Sendable () async throws -> Void
    private var rechecking: Task<Void, Never>?
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var tasks: [UUID: Task<Void, Never>] = [:]
    /// Offer ids with a VM, per entry.
    private var live: Set<LiveOffer> = []
    /// By entry.
    private var pausedUntil: [Int: C.Instant] = [:]
    private var started = false
    private var stopping = false
    private let stopped = Latch()
    private var state = State()
    /// The running schedulers, in the settings' order.
    private var entries: [Entry] = []
    /// Each entry's task, also of a retired entry until it has cleaned up.
    private var entryTasks: [Int: Task<Void, Never>] = [:]
    private var connections: [Int: Connection] = [:]
    private var nextEntry = 0
    /// Builds the base for the image and setup script of now; a new entry waits for it.
    private var base: Task<Void, Never>?
    /// The `nextOffer` calls in flight, dropped by a pause or a lack of room.
    private var asking: [UUID: (entry: Int, mac: Bool, task: Task<Offer, Error>)] = [:]

    /// One scheduler while it runs. A retired one is asked for nothing more,
    /// and its VMs go on.
    private struct Entry {
        var id: Int
        var scheduler: any Scheduler
        var retired: Flag
    }

    private struct LiveOffer: Hashable {
        var entry: Int
        var id: Offer.ID
    }

    /// `check` defaults to the isolation check, and `recheck` sleeps `diskRecheck`; tests give their own.
    public init(
        supervisor: Supervisor, settings: Settings, setup: SetupScript?, schedulers: [any Scheduler], clock: C,
        check: (@Sendable () async throws -> CheckReport)? = nil,
        log: @escaping @Sendable (LogLine) -> Void = { _ in }, output: @escaping @Sendable (UUID, Data) -> Void = { _, _ in },
        ended: @escaping @Sendable (UUID) -> Void = { _ in },
        announce: @escaping @Sendable (JobEvent) -> Void = { _ in }, slots: FreeSlots,
        recheck: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: Supervisor.diskRecheck) }
    ) {
        self.slots = slots
        self.recheck = recheck
        slots.set(
            linux: settings.maxVMs, mac: supervisor.macSlots.free, building: supervisor.macSlots.building, paused: false,
            low: [], stopping: false)
        self.ended = ended
        self.announce = announce
        self.supervisor = supervisor
        self.settings = settings
        self.setup = setup
        initial = schedulers
        self.clock = clock
        self.check = check ?? { try await supervisor.check() }
        self.log = log
        self.output = output
        free = settings.maxVMs
        (states, publish) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        publish.yield(state)
        supervisor.macSlots.onChange { [weak self] in Task { await self?.macSlotsChanged() } }
    }

    /// Runs the isolation check and prepares the base, then runs until
    /// cancelled. Stops every VM and returns once all have ended. Throws
    /// `CheckFailed` if the check fails; no scheduler started.
    public func run() async throws {
        defer { publish.finish() }
        let report = try await check()
        guard report.passed else { throw CheckFailed(report: report) }
        log("the isolation check passed")
        started = true
        replaceEntries(initial)
        prepareBase()
        rechecking = Task { [recheck] in
            await self.checkRoom()
            while (try? await recheck()) != nil { await self.checkRoom() }
        }
        let loss = supervisor.loss
        let stopped = stopped
        let lost = await withTaskCancellationHandler {
            await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    try? await loss.wait()
                    return loss.isLost
                }
                group.addTask {
                    await stopped.wait()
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
        // Each gives its scheduler at most `cleanupGrace` to close.
        while let task = entryTasks.values.first {
            await task.value
        }
        // VM tasks are ours and never wait on a scheduler.
        while let task = tasks.values.first {
            await task.value
        }
        // The app cannot kill a lost host; ending this process ends it.
        if lost { throw CatflapError.hostLost }
    }

    /// Starts an entry for each scheduler not running yet, and retires each
    /// running one not in `schedulers`. A kept entry goes on untouched. A new
    /// one starts once the retired ones have closed and the base is built.
    private func replaceEntries(_ schedulers: [any Scheduler]) {
        let keep = Set(schedulers.map { ObjectIdentifier($0) })
        var retired: [Task<Void, Never>] = []
        for e in entries where !keep.contains(ObjectIdentifier(e.scheduler)) {
            e.retired.set()
            pausedUntil[e.id] = nil
            connections[e.id] = nil
            if let task = entryTasks[e.id] {
                task.cancel()
                retired.append(task)
            }
        }
        let running = Dictionary(entries.map { (ObjectIdentifier($0.scheduler), $0) }, uniquingKeysWith: { a, _ in a })
        entries = schedulers.map { running[ObjectIdentifier($0)] ?? startEntry($0, after: retired) }
        publishConnections()
    }

    private func startEntry(_ scheduler: any Scheduler, after retired: [Task<Void, Never>]) -> Entry {
        let entry = Entry(id: nextEntry, scheduler: scheduler, retired: Flag())
        nextEntry += 1
        connections[entry.id] = .notConnected(nil)
        let (reports, report) = AsyncStream.makeStream(of: Connection.self)
        entryTasks[entry.id] = Task {
            // A token change reopens one scale set's session: the old must close first.
            for task in retired { await task.value }
            // A macOS runner starts only once its base is sealed, which the menu bar waits for.
            if !scheduler.guest.isMac { await self.baseReady() }
            if !Task.isCancelled {
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { await self.serve(entry) }
                    group.addTask {
                        await self.keepRunning(scheduler) { report.yield($0) }
                        report.finish()
                    }
                    group.addTask {
                        for await c in reports { await self.setConnection(entry.id, c) }
                    }
                }
            }
            self.entryEnded(entry.id)
        }
        return entry
    }

    private func entryEnded(_ id: Int) {
        entryTasks[id] = nil
    }

    private func setConnection(_ id: Int, _ c: Connection) {
        guard connections[id] != nil else { return }
        // Shown in the menu: cleaned and cut like a label.
        if case .notConnected(let reason?) = c {
            connections[id] = .notConnected(Offer.cleanLabel(reason))
        } else {
            connections[id] = c
        }
        publishConnections()
    }

    private func publishConnections() {
        let now = entries.map { connections[$0.id] ?? .notConnected(nil) }
        guard now != state.connections else { return }
        state.connections = now
        publish.yield(state)
    }

    /// Returns once the base is built, or its build was cancelled. So no job's
    /// time limit holds a first-time prep. A Mac may start Catflap before its
    /// network is up, so a failed build is tried again.
    private func baseReady() async {
        startBase()
        await base?.value
    }

    /// Settings that name a scheduler get their base at once, so a scheduler
    /// that cannot be made yet, like one waiting for the token, holds no build.
    private func prepareBase() {
        if !settings.schedulers.isEmpty { startBase() }
    }

    private func startBase() {
        guard base == nil else { return }
        let settings = settings, setup = setup
        base = Task { await self.buildBase(settings.image, setup) }
    }

    private func buildBase(_ image: String, _ setup: SetupScript?) async {
        setBuilding(true)
        defer { setBuilding(false) }
        var backoff = Backoff(first: Self.pause, most: .seconds(120))
        while true {
            do {
                try await supervisor.prepare(image, setup: setup)
                log("the base disk is ready")
                return
            } catch {
                if Task.isCancelled || supervisor.loss.isLost { return }
                let wait = backoff.next()
                log("the base disk could not be built, trying again in \(wait): \(Offer.cleanLabel("\(error)"))")
                try? await clock.sleep(for: wait)
                if Task.isCancelled { return }
            }
        }
    }

    private func setBuilding(_ on: Bool) {
        state.building = on
        publish.yield(state)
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
        log(paused ? "paused: no new job starts" : "resumed")
        publish.yield(state)
        publishSlots()
        if paused {
            for ask in asking.values { ask.task.cancel() }
        }
        wakeAll()
    }

    /// Held while the last isolation check did not pass: as paused, and a
    /// queued job waits too. Running VMs go on.
    public func setHeld(_ held: Bool) {
        guard state.held != held else { return }
        state.held = held
        publish.yield(state)
        publishSlots()
        if held {
            for ask in asking.values { ask.task.cancel() }
        }
        wakeAll()
    }

    /// New settings for VMs started from now on. No running or starting VM
    /// is stopped or resized: each keeps what it was given. A lower cap only
    /// holds the next start. With `schedulers`, one already running goes on
    /// untouched, one not in the list stops asking, and a new one starts.
    /// A stopped scheduler's VMs go on, and their ending goes to it.
    public func apply(_ settings: Settings, setup: SetupScript?, schedulers: [any Scheduler]?) {
        free += settings.maxVMs - self.settings.maxVMs
        if settings.image != self.settings.image || setup?.content != self.setup?.content {
            base?.cancel()
            base = nil
        }
        self.settings = settings
        self.setup = setup
        if started && !stopping { prepareBase() }
        if let schedulers {
            // Before `run`, the check has not passed: nothing may start yet.
            if !started {
                initial = schedulers
            } else if !stopping {
                replaceEntries(schedulers)
            }
        }
        // A new disk size or kind of runner changes the room.
        if started && !stopping { Task { await self.checkRoom() } }
        wakeAll()
    }

    private func stopAll() {
        stopping = true
        publishSlots()
        base?.cancel()
        rechecking?.cancel()
        for task in entryTasks.values { task.cancel() }
        for task in tasks.values { task.cancel() }
        wakeAll()
        stopped.open()
    }

    private func serve(_ entry: Entry) async {
        let scheduler = entry.scheduler, index = entry.id, mac = scheduler.guest.isMac
        while !Task.isCancelled && !stopping {
            await waitForSlot(mac: mac)
            if let until = pausedUntil[index], clock.now < until {
                try? await clock.sleep(until: until, tolerance: nil)
                // Another scheduler may have taken the slot meanwhile.
                continue
            }
            if Task.isCancelled || stopping { break }
            let offer: Offer
            do {
                offer = try await ask(scheduler, entry: index, mac: mac)
            } catch {
                if Task.isCancelled || stopping { break }
                if state.paused || state.held || low.contains(mac) || pausedUntil[index].map({ clock.now < $0 }) == true { continue }
                log("a scheduler failed: \(Offer.cleanLabel("\(error)"))")
                pause(index)
                continue
            }
            let key = LiveOffer(entry: index, id: offer.id)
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
            let queued = Queued(id: UUID(), job: offer.label.cleaned)
            if (mac ? macFree : free) <= 0 {
                state.queued.append(queued)
                publish.yield(state)
            }
            let took = await takeSlot(mac: mac, within: settings.startLimit)
            if let i = state.queued.firstIndex(where: { $0.id == queued.id }) {
                state.queued.remove(at: i)
                if !took { publish.yield(state) }
            }
            guard took else {
                if stopping || Task.isCancelled {
                    tell(scheduler, offer.id, .stopped)
                    break
                }
                tell(scheduler, offer.id, .failed("no free slot within the start limit"))
                continue
            }
            // A VM may have started while this offer waited.
            let room = await readRoom(mac: mac)
            let id = UUID()
            let held = state.held
            guard !held, supervisor.reserve.claim(id, writes(mac: mac, room), free: room.free, held: low.contains(mac)) == nil
            else {
                if mac { supervisor.macSlots.give() } else { free += 1 }
                setRoom(room)
                // Catflap's own doing: it says nothing about the scheduler's next runner.
                log("refused \(name: offer.label.cleaned.text): \(held ? "the last isolation check did not pass" : "low on disk")")
                tell(scheduler, offer.id, .stopped)
                continue
            }
            start(id, offer, key, scheduler, retired: entry.retired, taken: clock.now)
            await checkRoom()
        }
    }

    /// The scheduler's next offer, in a task a pause can drop. An offer that
    /// comes after the drop ends as stopped, so the scheduler can clean up.
    private func ask(_ scheduler: any Scheduler, entry: Int, mac: Bool) async throws -> Offer {
        let id = UUID()
        let task = Task {
            try await untrusted { try await scheduler.nextOffer() } dropped: { self.tell(scheduler, $0.id, .stopped) }
        }
        asking[id] = (entry, mac, task)
        defer { asking[id] = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Runs `scheduler.run` until cancelled, then gives it `cleanupGrace` of
    /// real time to clean up before abandoning it.
    private nonisolated func keepRunning(
        _ scheduler: any Scheduler, _ report: @escaping @Sendable (Connection) -> Void
    ) async {
        let done = OneShot<Void>(), closed = Flag()
        let task = Task.detached {
            await scheduler.run(report)
            closed.set()
            done.set(.success(()))
        }
        let log = log
        await withTaskCancellationHandler {
            _ = try? await done.value()
        } onCancel: {
            task.cancel()
            Task.detached {
                try? await Task.sleep(for: Self.cleanupGrace)
                if !closed.isSet { log("a scheduler did not finish stopping within \(Self.cleanupGrace); left it") }
                done.set(.success(()))
            }
        }
    }

    /// Drops the entry's ask in flight too: it went out while the VM that failed was still booting.
    private func pause(_ index: Int) {
        pausedUntil[index] = clock.now.advanced(by: Self.pause)
        for ask in asking.values where ask.entry == index { ask.task.cancel() }
    }

    /// Never awaited: a scheduler's `ended` cannot hold anything up.
    private nonisolated func tell(_ scheduler: any Scheduler, _ id: Offer.ID, _ ending: Ending) {
        Task.detached { await scheduler.ended(id, ending) }
    }

    // MARK: Slots

    private func publishSlots() {
        slots.set(
            linux: free, mac: macFree, building: supervisor.macSlots.building, paused: state.paused, low: low,
            stopping: stopping || state.held)
        // The word only where the disk is what holds a job: a kind at its cap could start none anyway.
        let shown = low.contains { ($0 ? macFree : free) > 0 }
        if state.lowOnDisk != shown {
            state.lowOnDisk = shown
            publish.yield(state)
        }
    }

    // MARK: Room on the disk

    private struct Room {
        var free: Result<FreeDisk, any Error>
        /// What one more macOS clone can write; nil when not read.
        var macWrites: UInt64?
    }

    private func readRoom(mac: Bool) async -> Room {
        Room(free: await supervisor.readFreeDisk(), macWrites: mac ? await supervisor.macCanWrite() : nil)
    }

    /// A Linux scratch disk starts empty, so it can write all of it.
    private func writes(mac: Bool, _ room: Room) -> UInt64 {
        mac ? room.macWrites ?? UInt64(VMRequest.macDiskGiB) << 30 : UInt64(settings.diskGiB) << 30
    }

    /// Nil if one more VM of this kind fits once every running VM and a base
    /// build wrote all they can; else why not.
    private func short(mac: Bool, _ room: Room) -> String? {
        Supervisor.shortOfDisk(
            free: room.free, needing: supervisor.reserve.total + writes(mac: mac, room), held: low.contains(mac))
    }

    /// At start, when a VM starts or ends, and each `diskRecheck`.
    private func checkRoom() async {
        guard !stopping else { return }
        let kinds = Set(entries.map { $0.scheduler.guest.isMac })
        setRoom(await readRoom(mac: kinds.contains(true)))
    }

    /// Holds each kind of runner that lacks room, and drops its asks in
    /// flight as a pause does, so the free slots its scheduler reports are right.
    /// A kind at its cap is held too, so a slot that frees is never offered before a read.
    private func setRoom(_ room: Room) {
        let kinds = Set(entries.map { $0.scheduler.guest.isMac })
        var now: Set<Bool> = []
        for mac in kinds {
            let kind = mac ? "macOS" : "Linux"
            if let why = short(mac: mac, room) {
                now.insert(mac)
                if !low.contains(mac) { log("low on disk: \(why): no new \(kind) job starts") }
            } else if low.contains(mac) {
                log("room on disk again for a \(kind) job")
            }
        }
        let lost = now.subtracting(low)
        low = now
        roomRead = true
        publishSlots()
        for ask in asking.values where lost.contains(ask.mac) { ask.task.cancel() }
        wakeAll()
    }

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

    private func waitForSlot(mac: Bool) async {
        while ((mac ? macFree : free) <= 0 || state.paused || state.held || low.contains(mac) || !roomRead) && !stopping
            && !Task.isCancelled
        {
            await waitForChange()
        }
    }

    /// False if Catflap is stopping or no slot came free in time.
    private func takeSlot(mac: Bool, within limit: Duration) async -> Bool {
        let deadline = clock.now.advanced(by: limit)
        let timer = Task { [clock] in
            try await clock.sleep(until: deadline, tolerance: nil)
            self.wakeAll()
        }
        defer { timer.cancel() }
        while true {
            if stopping || Task.isCancelled { return false }
            if !state.held, mac, supervisor.macSlots.take() {
                publishSlots()
                return true
            }
            if !state.held, !mac, free > 0 {
                free -= 1
                return true
            }
            if deadline <= clock.now { return false }
            await waitForChange()
        }
    }

    private func releaseSlot(_ id: UUID) {
        supervisor.reserve.release(id)
        if macVMs.remove(id) != nil {
            supervisor.macSlots.give()
            publishSlots()
        } else {
            free += 1
        }
        wakeAll()
    }

    /// A base build took or gave back a macOS slot.
    private func macSlotsChanged() {
        publishSlots()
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

    /// `id` holds the VM's room on the disk already.
    private func start(
        _ id: UUID, _ offer: Offer, _ key: LiveOffer, _ scheduler: any Scheduler, retired: Flag, taken: C.Instant
    ) {
        let shown = offer.label.cleaned
        let guest = scheduler.guest
        live.insert(key)
        state.vms.append(
            VM(
                id: id, job: shown, startedAt: nil, cpus: settings.cpus, memoryGiB: settings.memoryGiB,
                jobLimit: settings.jobLimit, guest: guest))
        publish.yield(state)
        log("starting \(name: shown.text)")
        if guest.isMac { macVMs.insert(id) }
        // The settings of this moment: a later `apply` does not change a running VM.
        let job = Job(
            guest: guest, image: settings.image, setup: guest.isMac ? nil : setup,
            command: guest.isMac ? Self.macCommand : settings.command,
            environment: ["CATFLAP_OFFER": offer.config.base64EncodedString()], cpus: settings.cpus,
            memoryGiB: settings.memoryGiB, diskGiB: settings.diskGiB, timeout: settings.jobLimit)
        let startLimit = settings.startLimit, jobLimit = settings.jobLimit
        tasks[id] = Task {
            await self.runVM(
                id, job, offer, key, scheduler, retired: retired, startBy: taken.advanced(by: startLimit),
                startLimit: startLimit, jobLimit: jobLimit)
        }
    }

    /// `startBy` ends the start limit, which covers the wait for the store and
    /// the boot. A base rebuilt for the job starts the limit again.
    private func runVM(
        _ id: UUID, _ job: Job, _ offer: Offer, _ key: LiveOffer, _ scheduler: any Scheduler, retired: Flag,
        startBy: C.Instant, startLimit: Duration, jobLimit: Duration
    ) async {
        let startBy = OSAllocatedUnfairLock(initialState: startBy)
        let began = Flag(), over = Over(), filled = Flag()
        let ran: Result<Outcome, any Error>
        do {
            let clock = clock
            ran = .success(
                try await supervisor.run(
                    job, id: id, bootLimit: { try await clock.sleep(until: startBy.withLock { $0 }, tolerance: nil) },
                    limit: limit(
                        for: offer.id, vm: id, scheduler, retired: retired, began: began, over: over, startBy: startBy,
                        jobLimit: jobLimit),
                    lifetime: startLimit + jobLimit,
                    prepared: { startBy.withLock { $0 = clock.now.advanced(by: startLimit) } },
                    started: { Task { await self.markStarted(id) } }, filled: { filled.set() },
                    system: { s in Task { await self.setSystem(id, s) } },
                    output: { [output] in output(id, $0) }))
        } catch {
            ran = .failure(error)
        }
        let endedAt = Date()
        // The VM is gone: the wait for the scheduler's result holds no slot.
        releaseSlot(id)
        Task { await self.checkRoom() }
        let ending: Ending
        do {
            switch try ran.get() {
            case .timedOut: ending = cutEnding(offer, began: began.isSet, over.result)
            case let outcome: ending = try await endingByItself(outcome, id, offer, scheduler, began: began, over: over)
            }
        } catch is CancellationError {
            ending = .stopped
        } catch let error as DiskAlmostFull {
            // Catflap's own doing, as a stop is: GitHub is told at once.
            log("stopping \(name: offer.label.cleaned.text): \(error)")
            ending = .stopped
        } catch {
            ending = .failed(Offer.cleanLabel("\(error)"))
            if !retired.isSet { pause(key.entry) }
        }
        live.remove(key)
        // A job that succeeded has nothing for the note to explain.
        finish(id, ending, at: endedAt, diskFull: filled.isSet && ending != .outcome(.exited(0)))
        tell(scheduler, offer.id, ending)
    }

    /// The ending of a VM that Catflap ended at a limit. With a result, its job
    /// was over: one that succeeded finished and only its VM was slow; one
    /// cancelled, or over before it started, was stopped; a started job that
    /// failed or has no known result lost its runner.
    private func cutEnding(_ offer: Offer, began: Bool, _ result: JobResult?) -> Ending {
        switch (began, result) {
        case (_, nil): return .outcome(.timedOut)
        case (true, .succeeded):
            log("the VM of \(name: offer.label.text) did not shut down by itself after its job succeeded, and was ended")
            return .outcome(.exited(0))
        case (true, .failed), (true, .unknown): return .runnerLost
        default: return .stopped
        }
    }

    /// The ending of a VM that ended by itself: its scheduler's result. The exit
    /// code counts only without one, since a runner can exit 0 whatever its job did.
    private func endingByItself(
        _ outcome: Outcome, _ id: UUID, _ offer: Offer, _ scheduler: any Scheduler, began: Flag, over: Over
    ) async throws -> Ending {
        var silent = false
        if over.result == nil || !began.isSet {
            silent = await !waitForResult(offer.id, vm: id, scheduler, began: began, over: over)
            try Task.checkCancellation()
        }
        switch over.result {
        case .succeeded: return .outcome(.exited(0))
        case .cancelled: return .stopped
        case .failed, .unknown: return .jobFailed
        case nil:
            if silent { return .outcome(outcome) }
            log("no result for \(name: offer.label.cleaned.text) within \(Self.resultWait) of its VM's end")
            // Exit 0 says nothing of the job.
            return outcome != .exited(0) ? .outcome(outcome) : .failed(began.isSet ? "no result" : "no job")
        }
    }

    /// Waits at most `resultWait` for the result, and for the start if that is
    /// not known either: both can come just after a short job's VM ended.
    /// False if the scheduler gives no results.
    private nonisolated func waitForResult(
        _ offer: Offer.ID, vm: UUID, _ scheduler: any Scheduler, began: Flag, over: Over
    ) async -> Bool {
        let clock = clock
        let start: @Sendable () async -> Void = {
            guard !began.isSet, let label = try? await untrusted({ try await scheduler.started(offer) }) else { return }
            await self.jobStarted(vm, label, began)
        }
        return await withTaskGroup(of: Bool?.self) { group in
            group.addTask {
                try? await clock.sleep(for: Self.resultWait)
                return true
            }
            group.addTask {
                await start()
                return nil
            }
            group.addTask {
                do { over.set(try await untrusted { try await scheduler.done(offer) }) } catch { return Task.isCancelled }
                await start()
                return true
            }
            defer { group.cancelAll() }
            for await gives in group {
                if let gives { return gives }
            }
            return true
        }
    }

    /// Returns when the VM must stop: at the job limit, at `startBy` unless
    /// the scheduler said the job started before it or was retired, or
    /// `doneGrace` after the scheduler said the job is over. A retired
    /// scheduler hears nothing more, so its VMs run to their end.
    private nonisolated func limit(
        for offer: Offer.ID, vm: UUID, _ scheduler: any Scheduler, retired: Flag, began: Flag, over: Over,
        startBy: OSAllocatedUnfairLock<C.Instant>, jobLimit: Duration
    ) -> @Sendable () async throws -> Void {
        let clock = clock
        return {
            let startBy = startBy.withLock { $0 }
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await clock.sleep(for: jobLimit) }
                group.addTask {
                    let result: JobResult
                    do {
                        result = try await untrusted { try await scheduler.done(offer) }
                    } catch {
                        if Task.isCancelled { throw CancellationError() }
                        // A scheduler that cannot say leaves the other limits.
                        while true { try await Task.sleep(for: .seconds(3600)) }
                    }
                    over.set(result)
                    try await clock.sleep(for: Self.doneGrace)
                }
                group.addTask {
                    let startedInTime = try await withThrowingTaskGroup(of: Bool.self) { race in
                        race.addTask {
                            do {
                                let label = try await untrusted { try await scheduler.started(offer) }
                                await self.jobStarted(vm, label, began)
                                return true
                            } catch {
                                // Only our own cancellation ends the race; a scheduler's
                                // error, even a CancellationError, means not started.
                                if Task.isCancelled { throw CancellationError() }
                                try await clock.sleep(until: startBy, tolerance: nil)
                                return retired.isSet
                            }
                        }
                        race.addTask {
                            try await clock.sleep(until: startBy, tolerance: nil)
                            return retired.isSet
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

    private func setSystem(_ id: UUID, _ raw: String) {
        guard let i = state.vms.firstIndex(where: { $0.id == id }) else { return }
        state.vms[i].system = Offer.cleanSystem(raw)
        publish.yield(state)
    }

    /// The scheduler said the job started, with its label if it learned that only now.
    private func jobStarted(_ id: UUID, _ label: JobLabel?, _ began: Flag) {
        guard !began.isSet else { return }
        began.set()
        guard let i = state.vms.firstIndex(where: { $0.id == id }) else { return }
        if let job = label?.cleaned, job != state.vms[i].job {
            state.vms[i].job = job
            publish.yield(state)
        }
        announce(.started(label: state.vms[i].job.titled))
    }

    /// The VM runs. Its job may be another than the row's until the scheduler says it started.
    private func markStarted(_ id: UUID) {
        guard let i = state.vms.firstIndex(where: { $0.id == id }) else { return }
        state.vms[i].startedAt = Date()
        publish.yield(state)
    }

    private func finish(_ id: UUID, _ ending: Ending, at endedAt: Date, diskFull: Bool) {
        tasks[id] = nil
        ended(id)
        if let i = state.vms.firstIndex(where: { $0.id == id }) {
            let vm = state.vms.remove(at: i)
            state.recent.insert(
                Ended(id: id, job: vm.job, startedAt: vm.startedAt, endedAt: endedAt, ending: ending, diskFull: diskFull),
                at: 0)
            state.recent = Array(state.recent.prefix(Self.recentCount))
            log("ended \(name: vm.label): \(ending)\(diskFull ? ", disk full" : "")")
            announce(
                .ended(
                    label: vm.job.titled, ending: ending, diskFull: diskFull,
                    runTime: vm.startedAt.map { endedAt.timeIntervalSince($0) }))
        }
        publish.yield(state)
    }
}

/// The scheduler's result for a job, once it has come.
final class Over: Sendable {
    private let value = OSAllocatedUnfairLock<JobResult?>(initialState: nil)
    func set(_ result: JobResult) { value.withLock { $0 = result } }
    var result: JobResult? { value.withLock { $0 } }
}

/// Set once, read from any task.
final class Flag: Sendable {
    private let value = OSAllocatedUnfairLock(initialState: false)
    func set() { value.withLock { $0 = true } }
    var isSet: Bool { value.withLock { $0 } }
}
