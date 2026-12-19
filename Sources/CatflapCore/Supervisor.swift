import CatflapShared
import Darwin
import Foundation
import os

public struct Job: Sendable {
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
        image: String, setup: SetupScript? = nil, command: [String], environment: [String: String] = [:], cpus: Int,
        memoryGiB: Int, diskGiB: Int, timeout: Duration
    ) {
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
    let loss = HostLoss()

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

    init(host: any VMHost, relay: URL, hostBundle: URL, grace: @escaping @Sendable (Duration) async throws -> Void) {
        self.host = host
        self.relay = relay
        self.hostBundle = hostBundle
        self.grace = grace
    }

    /// The setup scripts inside the signed app.
    public static var bundledSetupScripts: URL { Bundle.main.bundleURL.appending(path: "Contents/Resources/setup") }

    /// The supervisor for the signed app, with the VM host's XPC service in its bundle.
    public static func bundled() -> Supervisor {
        let contents = Bundle.main.bundleURL.appending(path: "Contents")
        return Supervisor(
            host: HostConnection(service: vmHostService),
            relay: contents.appending(path: "MacOS/\(Relay.processName)"),
            hostBundle: contents.appending(path: "XPCServices/\(vmHostService).xpc"),
            // Not counting time asleep: a wait is always out during a job, and a
            // grace that ran through the Mac's sleep would be over at wake.
            grace: { try await SuspendingClock().sleep(for: $0) })
    }

    /// Runs `job` in a fresh VM over the image's base disk, building that first
    /// if needed. The boot gets `job.timeout`, and so does the run. Console
    /// output streams to `output` as it arrives and is not kept.
    public func run(_ job: Job, output: @escaping @Sendable (Data) -> Void) async throws -> Outcome {
        let timeout = job.timeout
        return try await run(
            job, bootLimit: { try await Task.sleep(for: timeout) }, limit: { try await Task.sleep(for: timeout) },
            lifetime: timeout * 2, output: output)
    }

    /// As `run`. A boot ask is cancelled when `bootLimit` returns, which it
    /// starts at that ask; the VM is stopped when `limit` returns, which
    /// starts once the VM runs and is cancelled when it stops first. `started`
    /// is called then too, and `prepared` when a stale base was rebuilt before
    /// the boot. `lifetime` is the most the two may add up to. The VM host
    /// knows the VM by `id`, the prep before it excepted.
    func run(
        _ job: Job, id: UUID = UUID(), bootLimit: @escaping @Sendable () async throws -> Void,
        limit: @escaping @Sendable () async throws -> Void, lifetime: Duration,
        prepared: @escaping @Sendable () -> Void = {}, started: @escaping @Sendable () -> Void = {},
        output: @escaping @Sendable (Data) -> Void
    ) async throws -> Outcome {
        guard !job.command.isEmpty else { throw CatflapError("no command") }
        var script = ""
        for (key, value) in job.environment.sorted(by: { $0.key < $1.key }) {
            guard key.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil else { throw CatflapError("bad variable name") }
            script += "export \(shellQuote("\(key)=\(value)"))\n"
        }
        script += "exec \(job.command.map(shellQuote).joined(separator: " "))\n"
        return try await runOnBase(
            id: id, mode: .run, image: job.image, setup: job.setup, config: Data(script.utf8), cpus: job.cpus,
            memoryGiB: job.memoryGiB, diskGiB: job.diskGiB, bootLimit: bootLimit, limit: limit, lifetime: lifetime,
            prepared: prepared, started: started, output: output
        ).0
    }

    /// Boots a job or check VM over the image's base, building the base first if
    /// the host has none fresh. The build has its own bounds.
    func runOnBase(
        id: UUID = UUID(), mode: GuestMode, image: String, setup: SetupScript?, config: Data, cpus: Int,
        memoryGiB: Int, diskGiB: Int,
        bootLimit: @escaping @Sendable () async throws -> Void, limit: @escaping @Sendable () async throws -> Void,
        lifetime: Duration, prepared: @Sendable () -> Void = {}, started: @escaping @Sendable () -> Void = {},
        output: @escaping @Sendable (Data) -> Void
    ) async throws -> (Outcome, started: Duration) {
        try validateImage(image)
        let request = VMRequest(
            mode: mode, image: image, setup: setup?.content, config: config, cpus: cpus, memoryGiB: memoryGiB,
            diskGiB: diskGiB, lifetime: lifetime + Self.hostMargin)
        let attempt = {
            guard
                let ran = try await runVM(
                    id, request, bootLimit: bootLimit, limit: limit, started: started, output: output)
            else { throw CatflapError("the VM host started no VM") }
            return ran
        }
        do {
            return try await attempt()
        } catch is NoBase {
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

    private enum End { case stopped, timedOut }

    /// Runs one VM to its end. Nil if a prep found its base fresh. A prep VM's
    /// disk becomes the base only if it exits 0. Once the host is lost, every
    /// run fails with `hostLost`, a cancelled one too.
    private func runVM(
        _ id: UUID, _ request: VMRequest, bootLimit: @escaping @Sendable () async throws -> Void,
        limit: @escaping @Sendable () async throws -> Void, started: @Sendable () -> Void = {},
        output: @escaping @Sendable (Data) -> Void
    ) async throws -> (Outcome, started: Duration)? {
        do {
            return try await runVMOnHost(id, request, bootLimit: bootLimit, limit: limit, started: started, output: output)
        } catch {
            if loss.isLost { throw CatflapError.hostLost }
            throw error
        }
    }

    private func runVMOnHost(
        _ id: UUID, _ request: VMRequest, bootLimit: @escaping @Sendable () async throws -> Void,
        limit: @escaping @Sendable () async throws -> Void, started: @Sendable () -> Void,
        output: @escaping @Sendable (Data) -> Void
    ) async throws -> (Outcome, started: Duration)? {
        try Task.checkCancellation()
        let relay = try Relay(executable: relay)
        defer { relay.stop() }
        let console = ConsoleReader(output: output)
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
            let first = await group.next() ?? .failure(CancellationError())
            group.cancelAll()
            return first
        }
        switch end {
        case .success(.stopped):
            let code = console.stop()
            let keep = request.mode == .prep && code == 0
            try await ask(.ignore, bound: keep ? Self.keepBaseBound : Self.answerBound) {
                try await host.finish(id, keepBase: keep)
            }
            try Task.checkCancellation()
            return (code.map(Outcome.exited) ?? .noExitCode, startedAfter)
        case .success(.timedOut):
            try await ask(.ignore) { try await host.finish(id, keepBase: false) }
            console.stop()
            try Task.checkCancellation()
            return (.timedOut, startedAfter)
        case .failure(let error):
            // A dead host took its VMs with it; a cancelled run still stops its VM.
            if !Task.isCancelled { throw error }
            try await ask(.ignore) { try await host.finish(id, keepBase: false) }
            throw CancellationError()
        }
    }

    /// Runs `body`, an ask that may rightly take minutes, and pings the host
    /// every `pingEvery` meanwhile. An unanswered ping loses the host, which
    /// ends the open asks, so a host lost during `body` shows within the
    /// grace, as it does while a VM runs.
    private func pinging<T: Sendable>(_ body: () async throws -> T) async throws -> T {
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
    private enum OnCancel { case ignore, giveUp, forward }

    /// Asks the VM host. The host gets `grace` to answer: from the start, or
    /// with `.forward` from the moment the ask is cancelled or `cut` returns.
    /// A host that does not answer in time is lost. The ask runs in a task of
    /// its own, so a cancelled caller does not cancel a stop.
    private func ask<T: Sendable>(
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

    /// Kills relays a crashed run of this app left. Call once when the process starts.
    public func sweep() {
        for p in relayProcesses() where p.parent == 1 { kill(p.pid, SIGKILL) }
    }

    /// What a run of ours would have left behind: run folders no live run
    /// holds, and relays that are ours or orphaned. Empty after every run.
    public func leftovers() async throws -> [String] {
        let host = host
        return try await ask(.ignore) { try await host.leftovers() }
            + relayProcesses().filter { $0.parent == 1 || $0.parent == getpid() }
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

    init(output: @escaping @Sendable (Data) -> Void) {
        let pipe = Pipe()
        writeEnd = pipe.fileHandleForWriting
        readFD = dup(pipe.fileHandleForReading.fileDescriptor)
        _ = fcntl(readFD, F_SETFD, FD_CLOEXEC)
        let thread = Thread { [self] in
            var buf = [UInt8](repeating: 0, count: 65536)
            while true {
                var pfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pfd, 1, 100)
                let n = ready > 0 ? read(readFD, &buf, buf.count) : 0
                if n > 0 {
                    let shown = lock.withLock { parser.feed(Data(buf[0..<n])) }
                    if !shown.isEmpty { output(shown) }
                    continue
                }
                // Drained: stop once asked to, or at end of file.
                if n < 0 && errno == EINTR { continue }
                if lock.withLock({ stopping }) || ready > 0 { break }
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

/// This user's processes named `catflap-relay`.
func relayProcesses() -> [RelayProcess] {
    var pids = [pid_t](repeating: 0, count: 8192)
    let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    guard count > 0 else { return [] }
    var found: [RelayProcess] = []
    for pid in pids.prefix(Int(count)) where pid > 0 {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == getuid() else { continue }
        let name = withUnsafeBytes(of: info.pbi_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        if name == Relay.processName { found.append(RelayProcess(pid: pid, parent: pid_t(info.pbi_ppid))) }
    }
    return found
}
