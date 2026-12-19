import Darwin
import Foundation
import os

/// One VM the app asks the VM host for.
struct VMRequest: Sendable, Equatable {
    var mode: GuestMode
    var image: String
    /// The setup script's content: with the image, it names the base.
    var setup: String?
    /// The config disk's payload.
    var config: Data
    var cpus: Int
    var memoryGiB: Int
    /// The scratch disk. A prep VM's disk is always `BaseStore.diskGiB`.
    var diskGiB: Int
    /// The most this VM may live from the boot ask. Past it the VM host
    /// leaves, whatever the app says ([isolation.md](isolation.md)).
    var lifetime: Duration
}

enum Booted: Sendable, Equatable {
    case running
    /// A prep found its base fresh, so no VM started.
    case fresh
}

/// A job or check VM was asked for while its base is missing or stale.
struct NoBase: Error {}

/// Where VMs run: a process with the App Sandbox and the virtualization
/// entitlement only (invariant 7). The app reaches it over XPC; it holds the
/// disks, and the app holds the relay, the console and the clock.
protocol VMHost: Sendable {
    /// Boots VM `id` on the given network and console. A prep VM holds the
    /// base store's lock until `finish`; a job or check VM, until it runs.
    /// Cancelling ends the boot and leaves nothing.
    func boot(_ id: UUID, _ request: VMRequest, network: FileHandle, console: FileHandle) async throws -> Booted
    /// True once the VM has stopped; false if it still runs after
    /// `VMHostCore.waitSlice`. Throws if the host is gone.
    func wait(_ id: UUID) async throws -> Bool
    /// Stops the VM and removes its files. With `keepBase`, a prep VM's disk
    /// becomes its image's base.
    func finish(_ id: UUID, keepBase: Bool) async throws
    /// Run folders that no live run holds.
    func leftovers() async throws -> [String]
    /// The host's own tries at the network and at the owner's credential.
    func probe() async throws -> [CheckReport.Probe]
    /// Answers at once, apart from the host's work: the host still runs.
    func ping() async throws
    /// Gives up on a host that stopped answering. It stops its VMs and exits.
    func abandon()
}

/// The VM host's work: base disks, run folders and VMs. It runs inside the
/// VM host's XPC service, and in tests behind an XPC listener in the test process.
actor VMHostCore: VMHost {
    static let serviceName = "com.delicatematter.catflap.vmhost"
    /// The longest a wait goes unanswered, so the app hears from a live host
    /// at least this often while a VM runs.
    static let waitSlice: Duration = .seconds(5)
    /// How long a VM may live once the app asked to stop it.
    static let stopWindow: Duration = .seconds(10)

    let engine: any Engine
    let kernel: URL
    let initrd: URL
    /// Holds a `catflap-` folder per running VM, and nothing else of ours.
    let stateDirectory: URL
    let bases: BaseStore
    /// The host's tries at the network and the keychain. Tests give their own,
    /// since a test may touch neither.
    let ownProbes: @Sendable () -> [CheckReport.Probe]
    /// Kept outside the actor, so the dead-man reads them while the actor
    /// or Virtualization.framework's queue is stuck.
    nonisolated let deadlines: Deadlines
    /// What the dead-man does with a VM past its deadline: the service exits
    /// at once, which ends every VM it holds.
    let leave: @Sendable () -> Void

    private struct Session {
        var task: Task<Booted, Error>?
        var machine: (any Machine)?
        var folder: RunFolder?
        var lock: StoreLock?
        /// A prep VM's disk, and where it goes if the prep succeeds.
        var store: (disk: URL, base: URL)?
    }

    private var sessions: [UUID: Session] = [:]
    /// Ids finished before their boot arrived: the order of two messages is
    /// lost once each runs in its own task.
    private var finished: Set<UUID> = []

    init(
        engine: any Engine, kernel: URL, initrd: URL, stateDirectory: URL, bases: BaseStore,
        ownProbes: @escaping @Sendable () -> [CheckReport.Probe] = {
            [
                CheckReport.Probe(kind: .host, target: "network", result: tryConnect("1.1.1.1", 443)),
                CheckReport.Probe(kind: .host, target: "keychain", result: Keychain().probe(account: "github")),
            ]
        },
        now: @escaping @Sendable () -> Duration = Deadlines.uptime,
        leave: @escaping @Sendable () -> Void = { _exit(70) }
    ) {
        deadlines = Deadlines(now: now)
        self.leave = leave
        self.engine = engine
        self.kernel = kernel
        self.initrd = initrd
        self.stateDirectory = stateDirectory
        self.bases = bases
        self.ownProbes = ownProbes
    }

    /// The VM host in the signed app: kernel and initrd from its own bundle,
    /// run folders and base disks in its own sandbox container.
    static func bundled() -> VMHostCore {
        let resources = Bundle.main.bundleURL.appending(path: "Contents/Resources")
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
        return VMHostCore(
            engine: VZEngine(), kernel: resources.appending(path: "kernel"), initrd: resources.appending(path: "initrd"),
            stateDirectory: FileManager.default.temporaryDirectory,
            bases: BaseStore(directory: (support.first ?? FileManager.default.temporaryDirectory).appending(path: "bases")))
    }

    nonisolated func ping() {}

    func boot(_ id: UUID, _ request: VMRequest, network: FileHandle, console: FileHandle) async throws -> Booted {
        deadlines.start(id, lifetime: request.lifetime)
        if finished.remove(id) != nil {
            deadlines.remove(id)
            throw CancellationError()
        }
        guard sessions[id] == nil else { throw CatflapError("a VM with this id exists") }
        let task = Task { try await self.start(id, request, network: network, console: console) }
        sessions[id] = Session(task: task)
        do {
            let booted = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            sessions[id]?.task = nil
            if booted == .fresh { try await end(id, keepBase: false) }
            return booted
        } catch {
            try? await end(id, keepBase: false)
            throw error
        }
    }

    private func start(_ id: UUID, _ request: VMRequest, network: FileHandle, console: FileHandle) async throws -> Booted {
        try validateImage(request.image)
        let lock = try await bases.lock()
        sessions[id]?.lock = lock
        let base = bases.url(for: request.image, setup: request.setup)
        let prep = request.mode == .prep
        if prep && bases.isFresh(base) { return .fresh }
        if !prep && !bases.isFresh(base) { throw NoBase() }

        let folder = try RunFolder(in: stateDirectory)
        sessions[id]?.folder = folder
        let config = try folder.makeConfig(request.config)
        let disks: [Disk]
        let unlinked: [URL]
        if prep {
            // Written in the run folder and moved into the store only on success, so a
            // half-written base is never used, and a crash leaves it to the sweep.
            let disk = try folder.makeDisk(name: "base.img", gib: BaseStore.diskGiB)
            sessions[id]?.store = (disk, base)
            disks = [Disk(url: disk, readOnly: false), Disk(url: config.url, readOnly: true)]
            unlinked = [config.url]
        } else {
            let scratch = try folder.makeDisk(name: "scratch.img", gib: request.diskGiB)
            disks = [
                Disk(url: base, readOnly: true), Disk(url: scratch, readOnly: false), Disk(url: config.url, readOnly: true),
            ]
            unlinked = [scratch, config.url]
        }
        try Task.checkCancellation()
        let machine = try await engine.boot(
            BootSpec(
                kernel: kernel, initrd: initrd,
                commandLine: "console=hvc0 rdinit=/init quiet loglevel=0 catflap.mode=\(request.mode.rawValue)",
                cpus: request.cpus, memoryBytes: UInt64(request.memoryGiB) << 30, disks: disks, network: network,
                console: console))
        sessions[id]?.machine = machine
        // Virtualization.framework opens disk files during start, so this is the
        // first moment they can go. A kill -9 before it leaves files of zeros.
        for url in unlinked { unlink(url.path) }
        try config.fill()
        try Task.checkCancellation()
        // Held until now, so no build replaces the base before the VM has it open.
        if !prep { lock.release() }
        return .running
    }

    func wait(_ id: UUID) async throws -> Bool {
        guard let machine = sessions[id]?.machine else { return true }
        return try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                try await untrusted { await machine.wait() }
                return true
            }
            group.addTask {
                try await Task.sleep(for: Self.waitSlice)
                return false
            }
            let stopped = try await group.next() ?? true
            group.cancelAll()
            return stopped
        }
    }

    func finish(_ id: UUID, keepBase: Bool) async throws {
        deadlines.stopping(id)
        guard let task = sessions[id].map({ $0.task }) else {
            finished.insert(id)
            return
        }
        if let task {
            task.cancel()
            _ = await task.result
        }
        try await end(id, keepBase: keepBase)
    }

    private func end(_ id: UUID, keepBase: Bool) async throws {
        guard let s = sessions.removeValue(forKey: id) else { return }
        await s.machine?.stop()
        // The VM is gone; a slow prune below is no reason to leave.
        deadlines.remove(id)
        defer {
            s.lock?.release()
            s.folder?.remove()
        }
        if keepBase, let store = s.store {
            // A rename leaves a running VM on the inode it opened.
            guard rename(store.disk.path, store.base.path) == 0 else { throw CatflapError.errno("storing the base disk") }
            bases.pruneLocked()
        }
    }

    /// Stops every VM and removes its files: the app that timed them is gone.
    func endAll() async {
        for id in Array(sessions.keys) { try? await finish(id, keepBase: false) }
    }

    /// The dead-man: leaves if any VM is past its deadline. The service runs
    /// it each second on a thread of its own.
    nonisolated func checkDeadlines() {
        if deadlines.overdue { leave() }
    }

    nonisolated func abandon() {
        Task { await endAll() }
    }

    func leftovers() -> [String] { unheldFolders().map(\.lastPathComponent) }

    func probe() -> [CheckReport.Probe] { ownProbes() }

    /// Removes what a crashed run left: run folders no live process holds,
    /// and stale base disks. Call once when the host starts: a run's folder is
    /// not locked until it exists, so a sweep in a second host could remove it.
    nonisolated func sweep() {
        for url in unheldFolders() { try? FileManager.default.removeItem(at: url) }
        bases.prune()
    }

    private nonisolated func unheldFolders() -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: stateDirectory.path)) ?? []
        return names.filter { $0.hasPrefix(RunFolder.prefix) }.map { stateDirectory.appending(path: $0) }.filter { url in
            let fd = open(url.path, O_RDONLY)
            guard fd >= 0 else { return true }
            defer { close(fd) }
            return flock(fd, LOCK_EX | LOCK_NB) == 0
        }
    }
}

/// One TCP connection try: `denied` is what the App Sandbox gives a process
/// without the network entitlement. Anything else proves nothing and fails.
func tryConnect(_ ip: String, _ port: UInt16) -> String {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return errno == EPERM || errno == EACCES ? "denied" : "failed" }
    defer { close(fd) }
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    var sa = sockaddr_in()
    sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    sa.sin_family = sa_family_t(AF_INET)
    sa.sin_port = port.bigEndian
    inet_pton(AF_INET, ip, &sa.sin_addr)
    let rc = withUnsafePointer(to: &sa) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    if rc == 0 { return "open" }
    if errno == EPERM || errno == EACCES { return "denied" }
    guard errno == EINPROGRESS else { return "failed" }
    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
    guard poll(&pfd, 1, 3000) > 0 else { return "failed" }
    var err: Int32 = 0
    var len = socklen_t(MemoryLayout<Int32>.size)
    getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
    return err == 0 ? "open" : err == EPERM || err == EACCES ? "denied" : "failed"
}

/// Each VM's hard deadline in the VM host, on its own clock.
final class Deadlines: Sendable {
    private let now: @Sendable () -> Duration
    private let state = OSAllocatedUnfairLock(initialState: [UUID: Duration]())

    init(now: @escaping @Sendable () -> Duration) { self.now = now }

    /// Time since the host started, counting sleep, like the app's clock.
    static let uptime: @Sendable () -> Duration = {
        let origin = ContinuousClock.now
        return { ContinuousClock.now - origin }
    }()

    func start(_ id: UUID, lifetime: Duration) {
        let at = now() + lifetime
        state.withLock { if $0[id] == nil { $0[id] = at } }
    }

    /// The app asked to stop the VM: it gets `VMHostCore.stopWindow` more at most.
    func stopping(_ id: UUID) {
        let at = now() + VMHostCore.stopWindow
        state.withLock { d in if let old = d[id] { d[id] = min(old, at) } }
    }

    func remove(_ id: UUID) { _ = state.withLock { $0.removeValue(forKey: id) } }

    var overdue: Bool {
        let t = now()
        return state.withLock { $0.values.contains { $0 < t } }
    }
}
