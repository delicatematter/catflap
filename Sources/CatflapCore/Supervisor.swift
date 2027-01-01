import CatflapShared
import Darwin
import Foundation
import os

/// The kind of guest a job runs in. Each is a runner name of its own.
public enum Guest: String, Sendable, CaseIterable {
    case linux
    /// A clone of the macOS base, with no graphics device and nobody logged in.
    case macOS = "macos"
    /// A clone of the macOS base with a graphics device, its user logged in.
    case macOSGPU = "macos-gpu"

    public var isMac: Bool { self != .linux }
    /// What the runner name gets after the settings' name: `catflap-macos`.
    public var suffix: String { self == .linux ? "" : "-\(rawValue)" }
}

public struct Job: Sendable {
    public var guest: Guest
    /// Unused in a macOS guest, which runs on the macOS base.
    public var image: String
    /// Run once in the prep VM, as part of the image's base disk.
    public var setup: SetupScript?
    public var command: [String]
    /// Added to the image's environment. Travels only on the config disk, so it may hold a secret.
    public var environment: [String: String]
    public var cpus: Int
    public var memoryGiB: Int
    public var diskGiB: Int
    public var timeout: Duration

    public init(
        guest: Guest = .linux, image: String, setup: SetupScript? = nil, command: [String],
        environment: [String: String] = [:], cpus: Int, memoryGiB: Int, diskGiB: Int, timeout: Duration
    ) {
        self.guest = guest
        self.image = image
        self.setup = setup
        self.command = command
        self.environment = environment
        self.cpus = cpus
        self.memoryGiB = memoryGiB
        self.diskGiB = diskGiB
        self.timeout = timeout
    }
}

public enum Outcome: Sendable, Equatable, CustomStringConvertible {
    case exited(Int32)
    case timedOut
    /// The VM stopped without printing an exit code.
    case noExitCode

    public var description: String {
        switch self {
        case .exited(let code): "exit code \(code)"
        case .timedOut: "timed out"
        case .noExitCode: "no exit code"
        }
    }
}

/// A script of ours that the prep VM runs once as root in the image's root,
/// before the base is stored. It ships in the app and is trusted like the
/// guest init; settings name it, and no scheduler or job can supply one.
public struct SetupScript: Sendable, Equatable {
    public var name: String
    public var content: String

    public init(name: String, content: String) {
        self.name = name
        self.content = content
    }

    /// `<name>.sh` from `directory`, the app's own scripts.
    public static func load(_ name: String, from directory: URL) throws -> SetupScript {
        guard name.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,63}/) != nil else { throw CatflapError("bad setup script name") }
        let url = directory.appending(path: "\(name).sh")
        guard let content = try? String(contentsOf: url, encoding: .utf8) else {
            throw CatflapError("no setup script \(name)")
        }
        return SetupScript(name: name, content: content)
    }
}

extension CatflapError {
    /// The VM host did not answer in time. The app cannot kill it, so
    /// Catflap stops, and the system ends the host with it.
    static let hostLost = CatflapError("the VM host stopped answering")
    /// A boot outlasted its bound and the host answered the cancel.
    static let notStarted = CatflapError("the VM did not start in time")
}

/// The bytes free on the volume that holds `path`.
func freeBytes(at path: String) throws -> UInt64 {
    var s = statfs()
    guard statfs(path, &s) == 0 else { throw CatflapError.errno("reading the free disk") }
    return s.f_bavail * UInt64(s.f_bsize)
}

/// Catflap stopped a VM because the Mac's disk was almost full.
struct DiskAlmostFull: Error, CustomStringConvertible {
    var description: String { "the Mac's disk is almost full, so the VM was stopped" }
}

/// Set once the VM host has not answered in time. Then every ask fails at
/// once, since a host that hangs may hang the next ask too.
final class HostLoss: Sendable {
    private let lost = OSAllocatedUnfairLock(initialState: false)
    private let latch = Latch()

    var isLost: Bool { lost.withLock { $0 } }

    func lose(_ host: any VMHost) {
        guard lost.withLock({ was in defer { was = true }; return !was }) else { return }
        host.abandon()
        latch.open()
    }

    /// Returns once the host is lost. Cancelling ends the wait.
    func wait() async throws {
        let latch = latch
        try await untrusted { await latch.wait() }
    }
}

/// The Mac's macOS guests: Virtualization.framework runs at most two at once.
/// One count for everything a supervisor runs, so a dispatcher started again
/// still counts a base build that outlived the one before it.
final class MacSlots: Sendable {
    static let most = 2

    private struct State {
        var free = MacSlots.most
        var building = false
        var builds: [(id: UUID, c: CheckedContinuation<Void, Error>)] = []
        var changed: @Sendable () -> Void = {}
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    var free: Int { state.withLock { $0.free } }
    /// A base build holds a slot.
    var building: Bool { state.withLock { $0.building } }

    /// Called after each change of `free` or `building`. One dispatcher at a time listens.
    func onChange(_ f: @escaping @Sendable () -> Void) { state.withLock { $0.changed = f } }

    /// A job's slot, if one is free.
    func take() -> Bool {
        let changed = state.withLock { s -> (@Sendable () -> Void)? in
            guard s.free > 0 else { return nil }
            s.free -= 1
            return s.changed
        }
        changed?()
        return changed != nil
    }

    /// A slot freed while a build waits goes to the build, ahead of any job.
    func give() {
        let (build, changed) = state.withLock { s in
            if s.builds.isEmpty {
                s.free = min(s.free + 1, Self.most)
                return (nil as CheckedContinuation<Void, Error>?, s.changed)
            }
            s.building = true
            return (s.builds.removeFirst().c, s.changed)
        }
        build?.resume()
        changed()
    }

    /// A base build's slot, for the whole build: it waits ahead of any job.
    /// `waiting` is called once it is queued. `endBuild` gives the slot back.
    func takeForBuild(waiting: @Sendable () -> Void = {}) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                // Decided under the lock: once queued, only `give` or `onCancel` resumes it.
                let (took, changed) = state.withLock { s -> (Bool?, @Sendable () -> Void) in
                    if Task.isCancelled { return (false, {}) }
                    guard s.free > 0 else {
                        s.builds.append((id, c))
                        return (nil, {})
                    }
                    s.free -= 1
                    s.building = true
                    return (true, s.changed)
                }
                switch took {
                case true?:
                    c.resume()
                    changed()
                case false?: c.resume(throwing: CancellationError())
                case nil: waiting()
                }
            }
        } onCancel: {
            let queued = state.withLock { s -> CheckedContinuation<Void, Error>? in
                guard let i = s.builds.firstIndex(where: { $0.id == id }) else { return nil }
                return s.builds.remove(at: i).c
            }
            queued?.resume(throwing: CancellationError())
        }
    }

    /// Builds waiting for a slot.
    var buildsWaiting: Int { state.withLock { $0.builds.count } }

    func endBuild() {
        state.withLock { $0.building = false }
        give()
    }
}

/// The bytes each running job and a macOS base build may still write to the
/// Mac's disk. One reserve for all a supervisor runs, so none counts on
/// another's room.
final class DiskReserve: Sendable {
    private let held = OSAllocatedUnfairLock(initialState: [UUID: UInt64]())

    var total: UInt64 { held.withLock { $0.values.reduce(0, +) } }

    /// Nil once `bytes` are held for `id`; else why there is no room. One
    /// step, so two that ask at once cannot both take the last of it.
    func claim(_ id: UUID, _ bytes: UInt64, free: Result<FreeDisk, any Error>, held low: Bool = false) -> String? {
        held.withLock { h in
            let why = Supervisor.shortOfDisk(free: free, needing: h.values.reduce(0, +) + bytes, held: low)
            if why == nil { h[id] = bytes }
            return why
        }
    }

    func lower(_ id: UUID, to bytes: UInt64) { held.withLock { $0[id] = bytes } }
    func release(_ id: UUID) { held.withLock { $0[id] = nil } }
}

/// Runs VMs in the VM host, each with one relay and a console here, on this
/// process's clock, and nothing a job wrote left afterwards on any path out.
public struct Supervisor: Sendable {
    var host: any VMHost
    var relay: URL
    /// The VM host's signed bundle, whose entitlements the check reads.
    var hostBundle: URL
    /// Sleeps for how long the VM host has to answer an ask, or a cancel. A
    /// host that does not is lost.
    var grace: @Sendable (Duration) async throws -> Void
    /// This bundle's relays; nil if the processes could not be listed. Tests give their own.
    var listRelays: @Sendable () -> [RelayProcess]?
    /// Bytes free where the VMs' disks are; nil asks the VM host. Tests give their own.
    var freeDisk: (@Sendable () async throws -> FreeDisk)?
    /// How long a stopped run waits for its job VM to end by itself once its
    /// guest was asked to end the job. A runner given TERM ends its job on
    /// GitHub; one powered off leaves it in progress for minutes. Zero: no ask.
    var stopGrace: Duration = .zero
    let loss = HostLoss()
    let macSlots = MacSlots()
    let reserve = DiskReserve()
    /// How often a running VM looks at the free disk. Tests give their own.
    var diskWatch: Duration = .seconds(2)
    /// Bytes free now, read by the app itself: asking a VM host that is slow
    /// on a busy disk would lose it, and every VM with it. Tests give their own.
    var freeNow: @Sendable () async throws -> UInt64 = { try freeBytes(at: NSHomeDirectory()) }
    /// The relays of the runs going on now: not leftovers.
    let liveRelays = OSAllocatedUnfairLock(initialState: Set<pid_t>())

    /// Added to a VM's own bounds for the VM host's deadline, so the app's
    /// clock always acts first.
    static let hostMargin: Duration = .seconds(60)
    static let prepTimeout: Duration = .seconds(15 * 60)
    static let answerBound: Duration = .seconds(10)
    static let usageBound: Duration = .seconds(2)
    /// How often a boot, which may wait minutes for the store, checks that
    /// the host still answers.
    static let pingEvery: Duration = .seconds(5)
    /// Keeping a base prunes old ones; removing a fragmented 16 GiB base took 2.6 s.
    static let keepBaseBound: Duration = .seconds(60)
    /// What a VM never takes of the Mac's free disk ([limits.md](limits.md)).
    static let diskFloorGiB = 20
    /// Under this much free, every running VM is stopped.
    static let diskStopGiB = 8

    /// How often the room on the disk is read again, besides when a VM starts or ends.
    public static let diskRecheck: Duration = .seconds(60)

    func readFreeDisk(_ onCancel: OnCancel = .ignore) async -> Result<FreeDisk, any Error> {
        do {
            if let freeDisk { return .success(try await freeDisk()) }
            let host = host
            return .success(try await ask(onCancel) { try await host.freeDisk() })
        } catch {
            return .failure(error)
        }
    }

    /// Nil if the floor is free now, and stays free counting what macOS can
    /// purge once VMs that can write `bytes` more have done so; else why not,
    /// for the log. `held`: room must exceed that by `diskSlack` to release a hold.
    static func shortOfDisk(free read: Result<FreeDisk, any Error>, needing bytes: UInt64, held: Bool = false) -> String? {
        let slack: UInt64 = held ? diskSlack : 0
        let floor = UInt64(diskFloorGiB) << 30 + slack
        let need = floor + bytes
        let free: FreeDisk
        switch read {
        case .success(let f): free = f
        case .failure(let error): return "free disk cannot be read: \(error)"
        }
        func gibs(_ b: UInt64) -> String { String(format: "%.1f", Double(b) / Double(1 << 30)) }
        if free.now < floor { return "\(gibs(free.now)) GiB free now, \(gibs(floor)) GiB needed" }
        guard free.purging < need else { return nil }
        return "\(gibs(free.purging)) GiB free, \(gibs(need)) GiB needed"
    }

    /// Keeps a hold from flipping each minute as other files on the Mac come and go.
    static let diskSlack: UInt64 = 1 << 30

    /// What a macOS clone can write past the blocks it shares: its disk less
    /// what the base `runMac` clones takes on the Mac. The whole disk if that cannot be read.
    func macCanWrite() async -> UInt64 {
        let host = host
        let state = try? await ask(.ignore) { try await host.macState() }
        let base = state.flatMap { s in Self.cloned(s).flatMap { s.bases[$0] } } ?? 0
        let disk = UInt64(VMRequest.macDiskGiB) << 30
        return disk - min(base, disk)
    }

    init(host: any VMHost, relay: URL, hostBundle: URL, grace: @escaping @Sendable (Duration) async throws -> Void) {
        self.host = host
        self.relay = relay
        self.hostBundle = hostBundle
        self.grace = grace
        listRelays = { relayProcesses(running: relay) }
    }

    /// The setup scripts inside the signed app.
    public static var bundledSetupScripts: URL { Bundle.main.bundleURL.appending(path: "Contents/Resources/setup") }

    /// The version of the kernel the VM host boots, which the build reads from
    /// the kernel and writes in the app's Info.plist.
    public static var bundledKernel: String? { kernelVersion(Bundle.main.object(forInfoDictionaryKey: "CatflapKernel")) }

    static func kernelVersion(_ value: Any?) -> String? {
        guard let v = value as? String, v.wholeMatch(of: /[0-9][0-9A-Za-z.+_-]{0,63}/) != nil else { return nil }
        return v
    }

    /// The supervisor for the signed app, with the VM host's XPC service in its bundle.
    public static func bundled() -> Supervisor {
        let contents = Bundle.main.bundleURL.appending(path: "Contents")
        var s = Supervisor(
            host: HostConnection(service: vmHostService),
            relay: contents.appending(path: "MacOS/\(Relay.processName)"),
            hostBundle: contents.appending(path: "XPCServices/\(vmHostService).xpc"),
            // Not counting time asleep: a wait is always out during a job, and a
            // grace that ran through the Mac's sleep would be over at wake.
            grace: { try await SuspendingClock().sleep(for: $0) })
        // A runner's steps get SIGINT, then SIGTERM 7.5 s later; then it reports the job.
        s.stopGrace = .seconds(10)
        return s
    }

    /// Runs `job` once the isolation check has passed (invariant 6). Throws
    /// `CheckFailed`, and starts no job, if it has not.
    public func runChecked(
        _ job: Job, check: (@Sendable () async throws -> CheckReport)? = nil, output: @escaping @Sendable (Data) -> Void
    ) async throws -> Outcome {
        let report = if let check { try await check() } else { try await self.check() }
        guard report.passed else { throw CheckFailed(report: report) }
        return try await run(job, output: output)
    }

    /// Runs `job` in a fresh VM over the image's base disk, building that first
    /// if needed. The boot gets `job.timeout`, and so does the run. Console
    /// output streams to `output` as it arrives and is not kept.
    func run(_ job: Job, output: @escaping @Sendable (Data) -> Void) async throws -> Outcome {
        let timeout = job.timeout
        return try await run(
            job, bootLimit: { try await Task.sleep(for: timeout) }, limit: { try await Task.sleep(for: timeout) },
            lifetime: timeout * 2, output: output)
    }

    /// As `run`. A boot ask is cancelled when `bootLimit` returns, which it
    /// starts at that ask; the VM is stopped when `limit` returns, which
    /// starts once the VM runs and is cancelled when it stops first. `started`
    /// is called then too, and `prepared` when a stale base was rebuilt before
    /// the boot. `filled` is called when the VM host found the job filled its
    /// disk. `system` gets a Linux guest's system line, raw; only a Linux job passes it.
    /// `lifetime` is the most the two may add up to. The VM host knows
    /// the VM by `id`, the prep before it excepted.
    func run(
        _ job: Job, id: UUID = UUID(), bootLimit: @escaping @Sendable () async throws -> Void,
        limit: @escaping @Sendable () async throws -> Void, lifetime: Duration,
        prepared: @escaping @Sendable () -> Void = {}, started: @escaping @Sendable () -> Void = {},
        filled: @escaping @Sendable () -> Void = {}, system: @escaping @Sendable (String) -> Void = { _ in },
        output: @escaping @Sendable (Data) -> Void
    ) async throws -> Outcome {
        guard !job.command.isEmpty else { throw CatflapError("no command") }
        var script = ""
        for (key, value) in job.environment.sorted(by: { $0.key < $1.key }) {
            guard key.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil else { throw CatflapError("bad variable name") }
            script += "export \(shellQuote("\(key)=\(value)"))\n"
        }
        script += "exec \(job.command.map(shellQuote).joined(separator: " "))\n"
        if job.guest.isMac {
            return try await runMac(
                job, id: id, script: script, bootLimit: bootLimit, limit: limit, lifetime: lifetime, started: started,
                output: output)
        }
        return try await runOnBase(
            id: id, mode: .run, image: job.image, setup: job.setup, config: Data(script.utf8), cpus: job.cpus,
            memoryGiB: job.memoryGiB, diskGiB: job.diskGiB, bootLimit: bootLimit, limit: limit, lifetime: lifetime,
            prepared: prepared, started: started, filled: filled, system: system, output: output
        ).0
    }

    /// A clone of the macOS base runs `script` as the guest user. A GPU
    /// runner's script starts with the line that tells the guest to log in.
    func runMac(
        _ job: Job, id: UUID, script: String, bootLimit: @escaping @Sendable () async throws -> Void,
        limit: @escaping @Sendable () async throws -> Void, lifetime: Duration, started: @escaping @Sendable () -> Void,
        output: @escaping @Sendable (Data) -> Void
    ) async throws -> Outcome {
        let host = host
        let state = try await ask(.ignore) { try await host.macState() }
        guard let build = Self.cloned(state) else { throw CatflapError("no macOS base") }
        let gpu = job.guest == .macOSGPU
        let request = VMRequest(
            mode: gpu ? .macGPU : .mac, image: build, setup: nil,
            config: Data(((gpu ? Self.gpuLine + "\n" : "") + script).utf8), cpus: job.cpus, memoryGiB: job.memoryGiB,
            diskGiB: 1, lifetime: lifetime + Self.hostMargin)
        guard let (outcome, _) = try await runVM(id, request, bootLimit: bootLimit, limit: limit, started: started, output: output)
        else { throw CatflapError("the VM host started no VM") }
        return outcome
    }

    /// The base a macOS job is cloned from.
    static func cloned(_ state: MacState) -> String? { state.bases.keys.sorted().last }

    /// The first line of a GPU runner's script: `catflap-job` logs the guest
    /// user in and runs the script in that desktop session.
    static let gpuLine = "#catflap-gpu"

    /// Boots a job or check VM over the image's base, building the base first if
    /// the host has none fresh. The build has its own bounds.
    func runOnBase(
        id: UUID = UUID(), mode: GuestMode, image: String, setup: SetupScript?, config: Data, cpus: Int,
        memoryGiB: Int, diskGiB: Int,
        bootLimit: @escaping @Sendable () async throws -> Void, limit: @escaping @Sendable () async throws -> Void,
        lifetime: Duration, preparing: @Sendable () -> Void = {}, prepared: @Sendable () -> Void = {},
        started: @escaping @Sendable () -> Void = {}, filled: @escaping @Sendable () -> Void = {},
        system: (@Sendable (String) -> Void)? = nil, output: @escaping @Sendable (Data) -> Void
    ) async throws -> (Outcome, started: Duration) {
        try validateImage(image)
        let request = VMRequest(
            mode: mode, image: image, setup: setup?.content, config: config, cpus: cpus, memoryGiB: memoryGiB,
            diskGiB: diskGiB, lifetime: lifetime + Self.hostMargin)
        let attempt = {
            guard
                let ran = try await runVM(
                    id, request, bootLimit: bootLimit, limit: limit, started: started, filled: filled, system: system,
                    output: output)
            else { throw CatflapError("the VM host started no VM") }
            return ran
        }
        do {
            return try await attempt()
        } catch is NoBase {
            preparing()
            try await prepare(image, setup: setup)
            prepared()
            return try await attempt()
        }
    }

    /// Builds the base for `image` now if it is missing or stale. The host
    /// holds the store's lock for the whole prep, so two runs never build one base.
    func prepare(_ image: String, setup: SetupScript?) async throws {
        try validateImage(image)
        var prep = "image=\(shellQuote(image))\n"
        if let setup { prep += "setup_script=\(shellQuote(setup.content))\n" }
        let log = Buffer(limit: 64 * 1024)
        let request = VMRequest(
            mode: .prep, image: image, setup: setup?.content, config: Data(prep.utf8), cpus: 2, memoryGiB: 2,
            diskGiB: VMRequest.prepDiskGiB, lifetime: Self.prepTimeout * 2 + Self.hostMargin)
        let bound: @Sendable () async throws -> Void = { try await Task.sleep(for: Self.prepTimeout) }
        guard
            let (outcome, _) = try await runVM(
                UUID(), request, bootLimit: bound, limit: bound, output: { log.append($0) })
        else { return }
        // The prep VM's word only: a base is trusted no more than its image.
        guard outcome == .exited(0) else {
            // Filtered: the image shapes this output, and it may reach a terminal.
            var filter = TerminalFilter()
            let text = String(decoding: filter.filter(log.data), as: UTF8.self)
            throw CatflapError("preparing \(image) failed: \(outcome)\n\(text)")
        }
    }

    private enum End { case stopped, timedOut, diskAlmostFull }

    /// Runs one VM to its end. Nil if a prep found its base fresh. A prep VM's
    /// disk becomes the base only if it exits 0. Once the host is lost, every
    /// run fails with `hostLost`, a cancelled one too. With `bake`, the relay
    /// joins a stream to the guest's SSH port, and `bake` gets this end once
    /// the VM runs.
    func runVM(
        _ id: UUID, _ request: VMRequest, bootLimit: @escaping @Sendable () async throws -> Void,
        limit: @escaping @Sendable () async throws -> Void, started: @Sendable () -> Void = {},
        filled: @Sendable () -> Void = {}, system: (@Sendable (String) -> Void)? = nil,
        bake: (@Sendable (FileHandle) -> Void)? = nil,
        output: @escaping @Sendable (Data) -> Void
    ) async throws -> (Outcome, started: Duration)? {
        do {
            return try await runVMOnHost(
                id, request, bootLimit: bootLimit, limit: limit, started: started, filled: filled, system: system, bake: bake,
                output: output)
        } catch {
            if loss.isLost { throw CatflapError.hostLost }
            throw error
        }
    }

    private func runVMOnHost(
        _ id: UUID, _ request: VMRequest, bootLimit: @escaping @Sendable () async throws -> Void,
        limit: @escaping @Sendable () async throws -> Void, started: @Sendable () -> Void,
        filled: @Sendable () -> Void, system: (@Sendable (String) -> Void)?,
        bake: (@Sendable (FileHandle) -> Void)?,
        output: @escaping @Sendable (Data) -> Void
    ) async throws -> (Outcome, started: Duration)? {
        try Task.checkCancellation()
        let relay = try Relay(executable: relay, bake: bake != nil)
        liveRelays.withLock { _ = $0.insert(relay.pid) }
        defer {
            relay.stop()
            liveRelays.withLock { _ = $0.remove(relay.pid) }
        }
        let console = ConsoleReader(output: output, system: system)
        defer { console.stop() }
        let host = host

        let clock = ContinuousClock()
        let asked = clock.now
        let booted = try await pinging {
            try await ask(.forward, cut: bootLimit) {
                try await host.boot(id, request, network: relay.vmEnd, console: console.writeEnd)
            }
        }
        if booted == .fresh { return nil }
        let startedAfter = clock.now - asked
        started()
        if let bake, let end = relay.bakeEnd { bake(end) }

        // Cancelling the run (a signal, a closed output) stops the VM like a timeout.
        let end = await withTaskGroup(of: Result<End, Error>.self) { group in
            group.addTask {
                do {
                    // Each wait is answered within the slice, so a hung host shows within the grace.
                    while try await !ask(.giveUp, { try await host.wait(id) }) {}
                    return .success(.stopped)
                } catch { return .failure(error) }
            }
            group.addTask {
                do {
                    try await limit()
                    return .success(.timedOut)
                } catch { return .failure(error) }
            }
            group.addTask {
                do {
                    while true {
                        try await Task.sleep(for: diskWatch)
                        // A read that fails stops nothing, and one that hangs is left behind when the VM ends.
                        if let free = try? await untrusted(freeNow), free < UInt64(Self.diskStopGiB) << 30 {
                            return .success(.diskAlmostFull)
                        }
                    }
                } catch { return .failure(error) }
            }
            let first = await group.next() ?? .failure(CancellationError())
            group.cancelAll()
            return first
        }
        switch end {
        case .success(.stopped):
            let code = console.stop()
            let keep = request.mode.keepsDisk && code == 0
            if try await ask(.ignore, bound: keep ? Self.keepBaseBound : Self.answerBound, {
                try await host.finish(id, keepBase: keep)
            }) { filled() }
            try Task.checkCancellation()
            return (code.map(Outcome.exited) ?? .noExitCode, startedAfter)
        case .success(.timedOut):
            if try await ask(.ignore, { try await host.finish(id, keepBase: false) }) { filled() }
            console.stop()
            try Task.checkCancellation()
            return (.timedOut, startedAfter)
        case .success(.diskAlmostFull):
            _ = try await ask(.ignore) { try await host.finish(id, keepBase: false) }
            throw DiskAlmostFull()
        case .failure(let error):
            // A dead host took its VMs with it; a cancelled run still stops its VM.
            if !Task.isCancelled { throw error }
            await endByItself(id)
            if try await ask(.ignore, { try await host.finish(id, keepBase: false) }) { filled() }
            throw CancellationError()
        }
    }

    /// Asks the guest to end its job, then waits up to `stopGrace` for the VM to stop.
    private func endByItself(_ id: UUID) async {
        guard stopGrace > .zero else { return }
        let host = host, grace = grace, wait = stopGrace
        guard (try? await ask(.ignore, { try await host.requestStop(id) })) == true else { return }
        // Detached: the run is cancelled, so a sleep in its task would end at once.
        await Task.detached {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { while (try? await self.ask(.giveUp, { try await host.wait(id) })) == false {} }
                group.addTask { try? await grace(wait) }
                await group.next()
                group.cancelAll()
            }
        }.value
    }

    /// Runs `body`, an ask that may rightly take minutes, and pings the host
    /// every `pingEvery` meanwhile. An unanswered ping loses the host, which
    /// ends the open asks, so a host lost during `body` shows within the
    /// grace, as it does while a VM runs.
    func pinging<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        let host = host, grace = grace
        let pinger = Task.detached {
            while !Task.isCancelled {
                guard (try? await grace(Self.pingEvery)) != nil, !Task.isCancelled,
                    (try? await ask(.giveUp) { try await host.ping() }) != nil
                else { return }
            }
        }
        defer { pinger.cancel() }
        return try await body()
    }

    /// What an ask does when its caller is cancelled: carry on, so a stop
    /// still gets through; give up at once; or pass the cancel to the host
    /// and wait for its answer.
    enum OnCancel { case ignore, giveUp, forward }

    /// Asks the VM host. The host gets `grace` to answer: from the start, or
    /// with `.forward` from the moment the ask is cancelled or `cut` returns.
    /// A host that does not answer in time is lost. The ask runs in a task of
    /// its own, so a cancelled caller does not cancel a stop.
    func ask<T: Sendable>(
        _ onCancel: OnCancel, cut: (@Sendable () async throws -> Void)? = nil, bound: Duration = answerBound,
        _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        if loss.isLost { throw CatflapError.hostLost }
        let result = OneShot<T>()
        let call = Task.detached {
            do { result.set(.success(try await body())) } catch { result.set(.failure(error)) }
        }
        let host = host, grace = grace, loss = loss
        let timers = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])
        let startGrace: @Sendable () -> Void = {
            let t = Task.detached {
                guard (try? await grace(bound)) != nil, !Task.isCancelled else { return }
                loss.lose(host)
                result.set(.failure(CatflapError.hostLost))
            }
            timers.withLock { $0.append(t) }
        }
        let forward: @Sendable () -> Void = {
            call.cancel()
            startGrace()
        }
        if onCancel != .forward { startGrace() }
        let cutPassed = Flag()
        if let cut {
            let t = Task.detached {
                guard (try? await cut()) != nil, !Task.isCancelled else { return }
                cutPassed.set()
                forward()
            }
            timers.withLock { $0.append(t) }
        }
        defer { timers.withLock { $0.forEach { $0.cancel() } } }
        do {
            return try await withTaskCancellationHandler {
                try await result.value()
            } onCancel: {
                switch onCancel {
                case .ignore: break
                case .giveUp: result.set(.failure(CancellationError()))
                case .forward: forward()
                }
            }
        } catch is CancellationError where cutPassed.isSet && !Task.isCancelled {
            throw CatflapError.notStarted
        }
    }

    /// What a run of ours would have left behind: run folders no live run
    /// holds, and relays of this bundle that no run going on now holds:
    /// orphaned, or this process's own. Empty after every run.
    /// Relays that cannot be listed are a leftover too, so the check fails.
    public func leftovers() async throws -> [String] {
        let host = host
        let folders = try await ask(.ignore) { try await host.leftovers() }
        // Read on both sides of the listing, so a run starting or ending meanwhile is not a leftover.
        let before = liveRelays.withLock { $0 }
        guard let relays = listRelays() else { return folders + ["relays unlisted"] }
        let live = before.union(liveRelays.withLock { $0 })
        return folders
            + relays.filter { $0.parent == 1 || ($0.parent == getpid() && !live.contains($0.pid)) }
            .map { "\(Relay.processName) pid \($0.pid)" }
    }

    /// By the id each VM was run with. A display number: an ask not answered
    /// within `usageBound` gives no reading, and never loses the host.
    func usage() async -> [UUID: VMUsage] {
        if loss.isLost { return [:] }
        let host = host, grace = grace
        let result = OneShot<[UUID: VMUsage]>()
        let call = Task.detached { result.set(.success((try? await host.usage()) ?? [:])) }
        let timer = Task.detached {
            try? await grace(Self.usageBound)
            result.set(.success([:]))
        }
        defer {
            call.cancel()
            timer.cancel()
        }
        return await withTaskCancellationHandler {
            (try? await result.value()) ?? [:]
        } onCancel: {
            result.set(.success([:]))
        }
    }

    func probe() async throws -> [CheckReport.Probe] {
        let host = host
        return try await ask(.ignore) { try await host.probe() }
    }
}

/// A locked buffer of a VM's output. With a limit it keeps the last bytes.
final class Buffer: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int?
    private var bytes = Data()

    init(limit: Int? = nil) { self.limit = limit }

    func append(_ d: Data) {
        lock.withLock {
            bytes.append(d)
            if let limit, bytes.count > limit { bytes = bytes.suffix(limit) }
        }
    }

    var data: Data { lock.withLock { bytes } }
}

/// Reads the console pipe on its own thread so a VM that floods it never blocks.
private final class ConsoleReader: @unchecked Sendable {
    let writeEnd: FileHandle
    private let readFD: Int32
    private let done = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var stopping = false
    private var parser = ConsoleParser()

    /// `system` is nil for a guest whose init prints no system line: then a job's own stays in its output.
    init(output: @escaping @Sendable (Data) -> Void, system: (@Sendable (String) -> Void)? = nil) {
        parser.takesSystem = system != nil
        let pipe = Pipe()
        writeEnd = pipe.fileHandleForWriting
        readFD = dup(pipe.fileHandleForReading.fileDescriptor)
        _ = fcntl(readFD, F_SETFD, FD_CLOEXEC)
        let thread = Thread { [self] in
            var buf = [UInt8](repeating: 0, count: 65536)
            while true {
                // Read before the poll: what the VM wrote before `stop` is then
                // in the pipe, and a poll that finds it empty ends the drain.
                let draining = lock.withLock { stopping }
                var pfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pfd, 1, draining ? 0 : 100)
                let n = ready > 0 ? read(readFD, &buf, buf.count) : 0
                if n > 0 {
                    let (shown, said) = lock.withLock { parser.feed(Data(buf[0..<n])) }
                    if let said { system?(said) }
                    if !shown.isEmpty { output(shown) }
                    continue
                }
                // Drained: stop once asked to, or at end of file.
                if n < 0 && errno == EINTR { continue }
                if draining || ready > 0 { break }
            }
            let rest = lock.withLock { parser.finish() }
            if !rest.isEmpty { output(rest) }
            close(readFD)
            done.signal()
        }
        thread.start()
    }

    /// Drains what the VM wrote, ends the reader, and returns the exit code
    /// the guest printed.
    @discardableResult
    func stop() -> Int32? {
        let first = lock.withLock {
            defer { stopping = true }
            return !stopping
        }
        if first {
            try? writeEnd.close()
            done.wait()
        }
        return lock.withLock { parser.exitCode }
    }
}

func shellQuote(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

struct RelayProcess {
    var pid: pid_t
    var parent: pid_t
}

/// This user's processes running `executable`, matched by its path, not by
/// name: another copy of Catflap has relays of its own. Nil if the
/// processes cannot be listed. Inside the App Sandbox `proc_listpids` is
/// refused, while `sysctl` and `proc_pidpath` answer.
func relayProcesses(running executable: URL) -> [RelayProcess]? {
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: getuid())]
    var size = 0
    guard sysctl(&mib, 4, nil, &size, nil, 0) == 0 else { return nil }
    // Room for processes started between the two calls.
    size += 32 * MemoryLayout<kinfo_proc>.stride
    var procs = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride)
    guard sysctl(&mib, 4, &procs, &size, nil, 0) == 0 else { return nil }
    // Not `resolvingSymlinksInPath`, which drops `/private` where the kernel's path keeps it.
    guard let real = realpath(executable.path, nil) else { return nil }
    let wanted = String(cString: real)
    free(real)
    var found: [RelayProcess] = []
    for p in procs.prefix(size / MemoryLayout<kinfo_proc>.stride) {
        let name = withUnsafeBytes(of: p.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        guard name == Relay.processName else { continue }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let n = proc_pidpath(p.kp_proc.p_pid, &path, UInt32(path.count))
        // A relay that ended since the listing has no path; any other refusal is a failed listing.
        guard n > 0 else {
            if errno == ESRCH { continue }
            return nil
        }
        if String(cString: path) == wanted { found.append(RelayProcess(pid: p.kp_proc.p_pid, parent: p.kp_eproc.e_ppid)) }
    }
    return found
}
