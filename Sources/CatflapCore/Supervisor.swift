import Darwin
import Foundation

public struct Job: Sendable {
    public var image: String
    public var command: [String]
    public var cpus: Int
    public var memoryGiB: Int
    public var diskGiB: Int
    public var timeout: Duration

    public init(image: String, command: [String], cpus: Int, memoryGiB: Int, diskGiB: Int, timeout: Duration) {
        self.image = image
        self.command = command
        self.cpus = cpus
        self.memoryGiB = memoryGiB
        self.diskGiB = diskGiB
        self.timeout = timeout
    }
}

public enum Outcome: Sendable, Equatable {
    case exited(Int32)
    case timedOut
    /// The VM stopped without printing an exit code.
    case noExitCode
}

/// Runs one VM at a time: a fresh run folder and disk, one relay, one VM, and
/// nothing left afterwards on any path out.
public struct Supervisor: Sendable {
    public var engine: any Engine
    public var kernel: URL
    public var initrd: URL
    public var relay: URL
    /// Holds a `catflap-` folder per running VM, and nothing else of ours.
    public var stateDirectory: URL

    public init(engine: any Engine, kernel: URL, initrd: URL, relay: URL, stateDirectory: URL) {
        self.engine = engine
        self.kernel = kernel
        self.initrd = initrd
        self.relay = relay
        self.stateDirectory = stateDirectory
    }

    /// The supervisor for the signed app: assets from the bundle, state in the
    /// sandbox's temporary folder.
    public static func bundled() -> Supervisor {
        let macOS = Bundle.main.bundleURL.appending(path: "Contents/MacOS")
        let resources = Bundle.main.bundleURL.appending(path: "Contents/Resources")
        return Supervisor(
            engine: VZEngine(),
            kernel: resources.appending(path: "kernel"),
            initrd: resources.appending(path: "initrd"),
            relay: macOS.appending(path: Relay.processName),
            stateDirectory: FileManager.default.temporaryDirectory)
    }

    /// Runs `job` in a fresh VM. Console output streams to `output` as it
    /// arrives and is not kept.
    public func run(_ job: Job, output: @escaping @Sendable (Data) -> Void) async throws -> Outcome {
        guard !job.image.isEmpty, !job.image.contains(where: \.isWhitespace) else { throw CatflapError("bad image name") }
        let command = Data(job.command.map(shellQuote).joined(separator: " ").utf8).base64EncodedString()
        return try await boot(
            commandLine: "mode=run image=\(job.image) cmd=\(command)",
            cpus: job.cpus, memoryGiB: job.memoryGiB, diskGiB: job.diskGiB, timeout: job.timeout, output: output
        ).0
    }

    /// Boots one VM with `catflap.`-prefixed kernel arguments for the guest's init.
    func boot(
        commandLine guestArgs: String, cpus: Int, memoryGiB: Int, diskGiB: Int?, timeout: Duration,
        output: @escaping @Sendable (Data) -> Void
    ) async throws -> (Outcome, started: Duration) {
        let args = guestArgs.split(separator: " ").map { "catflap.\($0)" }.joined(separator: " ")
        let commandLine = "console=hvc0 rdinit=/init quiet loglevel=0 \(args)"
        // The arm64 kernel cuts its command line at 2048 bytes.
        guard commandLine.utf8.count < 2048 else { throw CatflapError("command too long for the kernel command line") }

        let folder = try RunFolder(in: stateDirectory)
        defer { folder.remove() }
        var disk: URL?
        if let diskGiB { disk = try folder.makeDisk(gib: diskGiB) }

        let relay = try Relay(executable: relay)
        defer { relay.stop() }
        let console = ConsoleReader(output: output)
        defer { console.stop() }

        let clock = ContinuousClock()
        let asked = clock.now
        let machine = try await engine.boot(
            BootSpec(
                kernel: kernel, initrd: initrd, commandLine: commandLine, cpus: cpus,
                memoryBytes: UInt64(memoryGiB) << 30, disk: disk, network: relay.vmEnd, console: console.writeEnd))
        let started = clock.now - asked
        // The VM holds the disk open; unlinked now, even a kill -9 of this
        // process leaves no job data behind.
        if let disk { unlink(disk.path) }

        let timer = Task {
            do { try await Task.sleep(for: timeout) } catch { return false }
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
        if timedOut { return (.timedOut, started) }
        return (code.map(Outcome.exited) ?? .noExitCode, started)
    }

    /// Removes what a crashed run left: run folders no live process holds,
    /// and relays whose parent is gone. A VM cannot outlive its process.
    /// Call once when the process starts: a run's folder is not locked until
    /// it exists, so a sweep in a second process could remove it.
    public func sweep() {
        for url in unheldFolders() { try? FileManager.default.removeItem(at: url) }
        for p in relayProcesses() where p.parent == 1 { kill(p.pid, SIGKILL) }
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

/// `catflap-<uuid>` holding the VM's disk, locked while its run is alive so a
/// sweep can tell it from one a crash left.
private struct RunFolder {
    static let prefix = "catflap-"
    let url: URL
    private let fd: Int32

    init(in directory: URL) throws {
        url = directory.appending(path: Self.prefix + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        fd = open(url.path, O_RDONLY)
        guard fd >= 0, flock(fd, LOCK_EX) == 0 else { throw CatflapError.errno("locking \(url.lastPathComponent)") }
    }

    /// A sparse file of the given size; the guest formats it.
    func makeDisk(gib: Int) throws -> URL {
        let disk = url.appending(path: "disk.img")
        let dfd = open(disk.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard dfd >= 0 else { throw CatflapError.errno("creating disk") }
        defer { close(dfd) }
        guard ftruncate(dfd, off_t(gib) << 30) == 0 else { throw CatflapError.errno("sizing disk") }
        return disk
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
        close(fd)
    }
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
