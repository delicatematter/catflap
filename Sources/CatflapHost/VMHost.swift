import CatflapShared
import Darwin
import Foundation
import os

/// The VM host's work: base disks, run folders and VMs. It runs inside the
/// VM host's XPC service, and in tests behind an XPC listener in the test process.
actor VMHostCore: VMHost {
    /// How long a VM may live once the app asked to stop it.
    static let stopWindow: Duration = .seconds(10)

    let engine: any Engine
    let kernel: URL
    let initrd: URL
    /// Holds a `catflap-` folder per running VM, and nothing else of ours.
    let stateDirectory: URL
    let bases: BaseStore
    let mac: MacStore
    let macEngine: any MacEngine
    /// The host's try at the network. Tests give their own, since a test may
    /// not touch it.
    let ownProbes: @Sendable () -> [Probe]
    /// Kept outside the actor, so the dead-man reads them while the actor
    /// or Virtualization.framework's queue is stuck.
    nonisolated let deadlines: Deadlines
    /// Outside the actor too, so a usage ask is never held, and a VM's end is
    /// seen even while the actor is stuck.
    nonisolated let machines = OSAllocatedUnfairLock(initialState: [UUID: any Machine]())
    /// What the dead-man does with a VM past its deadline: the service exits
    /// at once, which ends every VM it holds.
    let leave: @Sendable () -> Void

    struct Session {
        var task: Task<Booted, Error>?
        var machine: (any Machine)?
        var folder: RunFolder?
        var lock: StoreLock?
        /// A prep VM's disk, and where it goes if the prep succeeds.
        var store: (disk: URL, base: URL)?
        var scratch: ScratchDisk?
        /// A job VM's, whose init watches it for a stop.
        var config: ConfigDisk?
        /// Keeps or removes a macOS base being built, once its VM has stopped.
        var ending: (@Sendable (_ keep: Bool) throws -> Void)?
    }

    var sessions: [UUID: Session] = [:]
    /// Ids finished before their boot arrived: the order of two messages is
    /// lost once each runs in its own task.
    private var finished: Set<UUID> = []

    init(
        engine: any Engine, kernel: URL, initrd: URL, stateDirectory: URL, bases: BaseStore,
        mac: MacStore? = nil, macEngine: any MacEngine = VZMacEngine(),
        ownProbes: @escaping @Sendable () -> [Probe] = {
            [Probe(kind: .host, target: "network", result: tryConnect("1.1.1.1", 443))]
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
        let beside = bases.directory.deletingLastPathComponent()
        self.mac = mac ?? MacStore(directory: beside.appending(path: "macos"), images: beside.appending(path: "images"))
        self.macEngine = macEngine
        self.ownProbes = ownProbes
    }

    /// The VM host in the signed app: kernel and initrd from its own bundle,
    /// run folders and base disks in its own sandbox container.
    static func bundled() -> VMHostCore {
        let resources = Bundle.main.bundleURL.appending(path: "Contents/Resources")
        let support = URL.applicationSupportDirectory
        return VMHostCore(
            engine: VZEngine(), kernel: resources.appending(path: "kernel"), initrd: resources.appending(path: "initrd"),
            stateDirectory: FileManager.default.temporaryDirectory,
            bases: BaseStore(directory: support.appending(path: "bases")),
            mac: MacStore(directory: support.appending(path: "macos"), images: .cachesDirectory.appending(path: "macos")))
    }

    nonisolated func ping() {}

    nonisolated func freeDisk() throws -> FreeDisk {
        let values = try stateDirectory.resourceValues(forKeys: [
            .volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
        ])
        guard let now = values.volumeAvailableCapacity, let purging = values.volumeAvailableCapacityForImportantUsage,
            now >= 0, purging >= 0
        else { throw CatflapError("the volume gave no free space") }
        return FreeDisk(now: UInt64(now), purging: UInt64(max(purging, Int64(now))))
    }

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
            if booted == .fresh { _ = try await end(id, keepBase: false) }
            return booted
        } catch {
            _ = try? await end(id, keepBase: false)
            throw error
        }
    }

    private func start(_ id: UUID, _ request: VMRequest, network: FileHandle, console: FileHandle) async throws -> Booted {
        if [.macInstall, .macSetup, .mac, .macGPU, .macCheck].contains(request.mode) {
            return try await startMac(id, request, network: network, console: console)
        }
        let prep = request.mode == .prep
        var stored: URL?
        // The check reads nothing from its base, so it gets a blank one below
        // and waits for no download.
        if request.mode != .check {
            try validateImage(request.image)
            let lock = try await bases.lock()
            sessions[id]?.lock = lock
            let base = bases.url(for: request.image, setup: request.setup)
            if prep && bases.isFresh(base) { return .fresh }
            if !prep && !bases.isFresh(base) { throw NoBase() }
            stored = base
        }

        let folder = try RunFolder(in: stateDirectory)
        sessions[id]?.folder = folder
        let config = try folder.makeConfig(request.config)
        let disks: [Disk]
        var unlinked = [config.url]
        if prep, let stored {
            // Written in the run folder and moved into the store only on success, so a
            // half-written base is never used, and a crash leaves it to the sweep.
            let disk = try folder.makeDisk(name: "base.img", gib: VMRequest.prepDiskGiB)
            sessions[id]?.store = (disk, stored)
            disks = [Disk(url: disk, readOnly: false), Disk(url: config.url, readOnly: true)]
        } else {
            let scratch = try folder.makeDisk(name: "scratch.img", gib: request.diskGiB)
            sessions[id]?.scratch = try ScratchDisk(url: scratch)
            if request.mode == .run { sessions[id]?.config = config }
            unlinked.append(scratch)
            let base = try stored ?? folder.makeDisk(name: "base.img", gib: 1)
            if stored == nil { unlinked.append(base) }
            disks = [
                Disk(url: base, readOnly: true), Disk(url: scratch, readOnly: false), Disk(url: config.url, readOnly: true),
            ]
        }
        try Task.checkCancellation()
        let machine = try await engine.boot(
            BootSpec(
                kernel: kernel, initrd: initrd,
                commandLine: "console=hvc0 rdinit=/init quiet loglevel=0 catflap.mode=\(request.mode.rawValue)",
                cpus: request.cpus, memoryBytes: UInt64(request.memoryGiB) << 30, disks: disks, network: network,
                console: console))
        sessions[id]?.machine = machine
        machines.withLock { $0[id] = machine }
        // Virtualization.framework opens disk files during start, so this is the
        // first moment they can go. A kill -9 before it leaves files of zeros.
        for url in unlinked { unlink(url.path) }
        try config.fill()
        try Task.checkCancellation()
        // Held until now, so no build replaces the base before the VM has it open.
        if !prep { sessions[id]?.lock?.release() }
        return .running
    }

    nonisolated func wait(_ id: UUID) async {
        await machines.withLock { $0[id] }?.wait()
    }

    func requestStop(_ id: UUID) throws -> Bool {
        guard let config = sessions[id]?.config, sessions[id]?.machine != nil else { return false }
        try config.markStop()
        return true
    }

    func finish(_ id: UUID, keepBase: Bool) async throws -> Bool {
        deadlines.stopping(id)
        guard let task = sessions[id].map({ $0.task }) else {
            finished.insert(id)
            return false
        }
        if let task {
            task.cancel()
            _ = await task.result
        }
        return try await end(id, keepBase: keepBase)
    }

    /// True when the job filled its scratch disk.
    private func end(_ id: UUID, keepBase: Bool) async throws -> Bool {
        guard let s = sessions.removeValue(forKey: id) else { return false }
        machines.withLock { _ = $0.removeValue(forKey: id) }
        await s.machine?.stop()
        // The VM is gone; slow file work below is no reason to leave.
        deadlines.remove(id)
        return try await onOwnThread { [bases] in
            // Read once the VM has stopped, so no write is still on its way.
            let full = s.scratch?.isFull ?? false
            defer {
                s.lock?.release()
                s.folder?.remove()
            }
            try s.ending?(keepBase)
            if keepBase, let store = s.store {
                guard try !store.disk.hasDiskImageFormat() else { throw CatflapError("the base disk is not a raw disk") }
                // A rename leaves a running VM on the inode it opened.
                guard rename(store.disk.path, store.base.path) == 0 else { throw CatflapError.errno("storing the base disk") }
                bases.pruneLocked()
            }
            return full
        }
    }

    /// Stops every VM and removes its files: the app that timed them is gone.
    func endAll() async {
        for id in Array(sessions.keys) { _ = try? await finish(id, keepBase: false) }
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

    nonisolated func usage() -> [UUID: VMUsage] {
        machines.withLock { $0 }.compactMapValues { m in
            m.usage().map { VMUsage(cpuTime: $0.cpuTime, memoryBytes: $0.memoryBytes, at: deadlines.now()) }
        }
    }

    func probe() -> [Probe] { ownProbes() }

    /// Removes what a crashed run left: run folders no live process holds,
    /// and stale base disks. Call once when the host starts: a run's folder is
    /// not locked until it exists, so a sweep in a second host could remove it.
    nonisolated func sweep() {
        for url in unheldFolders() { try? FileManager.default.removeItem(at: url) }
        bases.prune()
        mac.sweep()
        for folder in [bases.directory, mac.directory] { keepOutOfBackups(folder) }
    }

    /// Catflap can make every base again, so Time Machine need not store tens of GB.
    private nonisolated func keepOutOfBackups(_ folder: URL) {
        var folder = folder, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? folder.setResourceValues(values)
    }

    private nonisolated func unheldFolders() -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: stateDirectory.path)) ?? []
        return names.filter { $0.hasPrefix(RunFolder.prefix) }.map { stateDirectory.appending(path: $0) }.filter { url in
            let fd = open(url.path, O_RDONLY)
            // A run that ended since the listing has no folder.
            guard fd >= 0 else { return errno != ENOENT }
            defer { close(fd) }
            return flock(fd, LOCK_EX | LOCK_NB) == 0
        }
    }
}

/// Runs file work that may take long, like deleting tens of GB, on a thread of
/// its own: on the actor or the task pool every other VM's asks would wait for it.
func onOwnThread<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { c in
        Thread.detachNewThread { c.resume(with: Result { try work() }) }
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
    let now: @Sendable () -> Duration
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
