import Darwin
import Foundation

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

/// What the guest init does, given on the kernel command line.
enum GuestMode: String {
    case prep, run, check
}

/// The gate for image references, which a scheduler will supply. The guest
/// passes one to crane, and errors print it.
func validateImage(_ image: String) throws {
    guard image.utf8.count <= 512, !image.hasPrefix("-"), image.wholeMatch(of: /[A-Za-z0-9._:\/@+\-]+/) != nil
    else { throw CatflapError("bad image reference") }
}

/// Runs VMs: a fresh run folder, scratch and config disk, one relay, one VM,
/// and nothing a job wrote left afterwards on any path out.
public struct Supervisor: Sendable {
    public var engine: any Engine
    public var kernel: URL
    public var initrd: URL
    public var relay: URL
    /// Holds a `catflap-` folder per running VM, and nothing else of ours.
    public var stateDirectory: URL
    public var bases: BaseStore

    public init(engine: any Engine, kernel: URL, initrd: URL, relay: URL, stateDirectory: URL, bases: BaseStore) {
        self.engine = engine
        self.kernel = kernel
        self.initrd = initrd
        self.relay = relay
        self.stateDirectory = stateDirectory
        self.bases = bases
    }

    /// The setup scripts inside the signed app.
    public static var bundledSetupScripts: URL { Bundle.main.bundleURL.appending(path: "Contents/Resources/setup") }

    /// The supervisor for the signed app: assets from the bundle, run folders
    /// in the sandbox's temporary folder, base disks in its Application Support.
    public static func bundled() -> Supervisor {
        let macOS = Bundle.main.bundleURL.appending(path: "Contents/MacOS")
        let resources = Bundle.main.bundleURL.appending(path: "Contents/Resources")
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
        return Supervisor(
            engine: VZEngine(),
            kernel: resources.appending(path: "kernel"),
            initrd: resources.appending(path: "initrd"),
            relay: macOS.appending(path: Relay.processName),
            stateDirectory: FileManager.default.temporaryDirectory,
            bases: BaseStore(directory: (support.first ?? FileManager.default.temporaryDirectory).appending(path: "bases")))
    }

    /// Runs `job` in a fresh VM over the image's base disk, building that first
    /// if needed. Console output streams to `output` as it arrives and is not kept.
    public func run(_ job: Job, output: @escaping @Sendable (Data) -> Void) async throws -> Outcome {
        try await run(job, limit: { try await Task.sleep(for: job.timeout) }, output: output)
    }

    /// As `run`, with the VM stopped when `limit` returns. `limit` starts once
    /// the VM is running, and is cancelled when the VM stops first. `started`
    /// is called then too.
    func run(
        _ job: Job, limit: @escaping @Sendable () async throws -> Void, started: @escaping @Sendable () -> Void = {},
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
            mode: .run, image: job.image, setup: job.setup, config: Data(script.utf8), cpus: job.cpus,
            memoryGiB: job.memoryGiB, diskGiB: job.diskGiB, limit: limit, started: started, output: output
        ).0
    }

    /// Boots a job or check VM: base read-only, a fresh scratch disk, the config disk read-only.
    func runOnBase(
        mode: GuestMode, image: String, setup: SetupScript?, config: Data, cpus: Int, memoryGiB: Int, diskGiB: Int,
        limit: @escaping @Sendable () async throws -> Void, started: @escaping @Sendable () -> Void = {},
        output: @escaping @Sendable (Data) -> Void
    ) async throws -> (Outcome, started: Duration) {
        try validateImage(image)
        let lock = try await bases.lock()
        // Held until the VM has the base open, so no build replaces it in between.
        defer { lock.release() }
        let base = try await ensureBase(image, setup: setup)

        let folder = try RunFolder(in: stateDirectory)
        defer { folder.remove() }
        let scratch = try folder.makeDisk(name: "scratch.img", gib: diskGiB)
        let configDisk = try folder.makeConfig(config)
        return try await boot(
            mode: mode,
            disks: [
                Disk(url: base, readOnly: true), Disk(url: scratch, readOnly: false),
                Disk(url: configDisk.url, readOnly: true),
            ],
            scratch: [scratch], config: configDisk, cpus: cpus, memoryGiB: memoryGiB, limit: limit,
            output: output,
            started: {
                lock.release()
                started()
            })
    }

    /// Builds the base for `image` now if it is missing or stale.
    func prepare(_ image: String, setup: SetupScript?) async throws {
        try validateImage(image)
        let lock = try await bases.lock()
        defer { lock.release() }
        _ = try await ensureBase(image, setup: setup)
    }

    /// The base disk for `image`, built by a prep VM if it is missing or stale.
    /// The caller holds the store's lock.
    private func ensureBase(_ image: String, setup: SetupScript?) async throws -> URL {
        let base = bases.url(for: image, setup: setup?.content)
        if bases.isFresh(base) { return base }

        let folder = try RunFolder(in: stateDirectory)
        defer { folder.remove() }
        // Written in the run folder and moved into the store only on success, so a
        // half-written base is never used, and a crash leaves it to the sweep.
        let disk = try folder.makeDisk(name: "base.img", gib: BaseStore.diskGiB)
        var prep = "image=\(shellQuote(image))\n"
        if let setup { prep += "setup_script=\(shellQuote(setup.content))\n" }
        let config = try folder.makeConfig(Data(prep.utf8))
        let log = Buffer(limit: 64 * 1024)
        let (outcome, _) = try await boot(
            mode: .prep, disks: [Disk(url: disk, readOnly: false), Disk(url: config.url, readOnly: true)],
            scratch: [], config: config, cpus: 2, memoryGiB: 2, limit: { try await Task.sleep(for: BaseStore.prepTimeout) },
            output: { log.append($0) })
        // The prep VM's word only: a base is trusted no more than its image.
        guard outcome == .exited(0) else {
            // Filtered: the image shapes this output, and it may reach a terminal.
            var filter = TerminalFilter()
            let text = String(decoding: filter.filter(log.data), as: UTF8.self)
            throw CatflapError("preparing \(image) failed: \(outcome)\n\(text)")
        }
        guard rename(disk.path, base.path) == 0 else { throw CatflapError.errno("storing the base disk") }
        bases.pruneLocked()
        return base
    }

    /// Boots one VM. Once it has its disks open, the `scratch` files and the
    /// config file are unlinked, and only then is the config written.
    func boot(
        mode: GuestMode, disks: [Disk], scratch: [URL], config: ConfigDisk, cpus: Int, memoryGiB: Int,
        limit: @escaping @Sendable () async throws -> Void, output: @escaping @Sendable (Data) -> Void,
        started: @Sendable () -> Void = {}
    ) async throws -> (Outcome, started: Duration) {
        try Task.checkCancellation()
        let commandLine = "console=hvc0 rdinit=/init quiet loglevel=0 catflap.mode=\(mode.rawValue)"
        let relay = try Relay(executable: relay)
        defer { relay.stop() }
        let console = ConsoleReader(output: output)
        defer { console.stop() }

        let clock = ContinuousClock()
        let asked = clock.now
        let machine = try await engine.boot(
            BootSpec(
                kernel: kernel, initrd: initrd, commandLine: commandLine, cpus: cpus,
                memoryBytes: UInt64(memoryGiB) << 30, disks: disks, network: relay.vmEnd, console: console.writeEnd))
        let startedAfter = clock.now - asked
        // Virtualization.framework opens disk files during start, so this is the
        // first moment they can go. A kill -9 before it leaves files of zeros.
        for url in scratch + [config.url] { unlink(url.path) }
        do { try config.fill() } catch {
            await machine.stop()
            throw error
        }
        started()

        let timer = Task {
            do { try await limit() } catch { return false }
            await machine.stop()
            return true
        }
        // Cancelling the run (a signal, a closed output) stops the VM like a timeout.
        await withTaskCancellationHandler {
            await machine.wait()
        } onCancel: {
            Task { await machine.stop() }
        }
        timer.cancel()
        let timedOut = await timer.value
        await machine.stop()
        let code = console.stop()
        try Task.checkCancellation()
        if timedOut { return (.timedOut, startedAfter) }
        return (code.map(Outcome.exited) ?? .noExitCode, startedAfter)
    }

    /// Removes what a crashed run left: run folders no live process holds,
    /// relays whose parent is gone, and stale base disks. A VM cannot outlive
    /// its process. Call once when the process starts: a run's folder is not
    /// locked until it exists, so a sweep in a second process could remove it.
    public func sweep() {
        for url in unheldFolders() { try? FileManager.default.removeItem(at: url) }
        for p in relayProcesses() where p.parent == 1 { kill(p.pid, SIGKILL) }
        bases.prune()
    }

    /// What a run of ours would have left behind: run folders no live process
    /// holds, and relays that are ours or orphaned. Empty after every run.
    public func leftovers() -> [String] {
        unheldFolders().map(\.lastPathComponent)
            + relayProcesses().filter { $0.parent == 1 || $0.parent == getpid() }
            .map { "\(Relay.processName) pid \($0.pid)" }
    }

    private func unheldFolders() -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: stateDirectory.path)) ?? []
        return names.filter { $0.hasPrefix(RunFolder.prefix) }.map { stateDirectory.appending(path: $0) }.filter { url in
            let fd = open(url.path, O_RDONLY)
            guard fd >= 0 else { return true }
            defer { close(fd) }
            return flock(fd, LOCK_EX | LOCK_NB) == 0
        }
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
