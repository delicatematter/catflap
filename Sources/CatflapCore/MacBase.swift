import CatflapShared
import CryptoKit
import Foundation
import os

/// One restore image in Apple's catalog.
public struct RestoreImage: Sendable, Equatable {
    public var build: String
    public var version: String
    public var url: URL

    public init(build: String, version: String, url: URL) {
        self.build = build
        self.version = version
        self.url = url
    }
}

/// Where restore images come from. The app's is Apple's; tests give their own.
public protocol ImageSource: Sendable {
    /// The newest restore image this Mac can run.
    func newest() async throws -> RestoreImage
    func length(_ image: RestoreImage) async throws -> Int64
    /// Writes the image's bytes from offset `from` to its end, at `size`, to
    /// `to`. `got` hears the offset reached after each write, so a download
    /// that fails goes on from there.
    func download(
        _ image: RestoreImage, size: Int64, from: Int64, to: FileHandle, got: @escaping @Sendable (Int64) -> Void
    ) async throws
}

/// Runs the bake script in the base's first start, over the relay's stream
/// into the guest's SSH port. The app's uses `/usr/bin/ssh`; tests give their own.
public protocol Baker: Sendable {
    /// Logs in as `user` and runs `script` as root. Each line it prints goes
    /// to `line`. Returns the script's exit status.
    func bake(
        over stream: FileHandle, user: String, password: String, script: String,
        line: @escaping @Sendable (String) -> Void
    ) async throws -> Int32
}

/// The one macOS base every macOS job is cloned from, built from the newest
/// restore image Apple offers for this Mac. Off out of the box. On, it looks
/// for a newer image at once and then once a day; off, it deletes the base
/// and the image.
public actor MacBase {
    public enum Step: String, Sendable, CaseIterable {
        /// Waiting for a macOS slot.
        case queued = "Queued"
        case downloading = "Downloading", installing = "Installing", copyingXcode = "Copying Xcode"
        case settingUp = "Setting up", baking = "Baking"
        /// Waiting for the next try.
        case failed = "Failed"
    }

    /// What the menu shows while a base is built.
    public struct Progress: Sendable, Equatable {
        public var step: Step
        public var percent: Int?
        /// When a failed build is tried again.
        public var next: Date? = nil
    }

    public struct Parts: Sendable {
        public var supervisor: Supervisor
        public var source: any ImageSource
        public var baker: any Baker
        /// What `bakeScript` makes.
        public var script: String
        public var sleep: @Sendable (Duration) async throws -> Void
        public var xcode: any XcodeSource
        /// How often a build held for disk looks again.
        public var recheck: Duration
        /// The isolation check's probes from a clone of the new base of a
        /// build: a line per failure.
        var probe: @Sendable (String) async throws -> [String]

        public init(
            supervisor: Supervisor, source: any ImageSource, baker: any Baker, script: String,
            sleep: @escaping @Sendable (Duration) async throws -> Void, xcode: any XcodeSource = MacXcode(),
            recheck: Duration = Supervisor.diskRecheck, probe: (@Sendable (String) async throws -> [String])? = nil
        ) {
            self.probe = probe ?? { try await supervisor.newBaseFailures($0) }
            self.xcode = xcode
            self.recheck = recheck
            self.supervisor = supervisor
            self.source = source
            self.baker = baker
            self.script = script
            self.sleep = sleep
        }
    }

    static let every: Duration = .seconds(24 * 60 * 60)
    /// How many builds in a row may fail once they began to install, before the next waits `every`.
    static let buildTries = 3
    /// How many times in a row a download may go on and get no byte, about two hours, before it starts over.
    static let downloadTries = 20
    /// A base older than this is built again. GitHub sends no jobs to a runner
    /// 63 days after a newer release, and the base holds the runner.
    static let oldest: TimeInterval = 30 * 24 * 60 * 60
    static let installLimit: Duration = .seconds(60 * 60)
    /// The first start, the Command Line Tools and the runner.
    static let setupLimit: Duration = .seconds(90 * 60)
    static let checkLimit: Duration = .seconds(10 * 60)
    static let bootLimit: Duration = .seconds(60)
    /// A clone's config: the runner, as the guest user, from its own disk.
    static let checkScript = "exec ./actions-runner/bin/Runner.Listener --version\n"

    private let parts: Parts
    private let log: @Sendable (String) -> Void
    private nonisolated let shown = OSAllocatedUnfairLock<Progress?>(initialState: nil)
    private nonisolated let sealed = OSAllocatedUnfairLock(initialState: false)
    /// The sealed base's build, and the version the catalog gave each build seen since launch.
    private nonisolated let versions = OSAllocatedUnfairLock<(base: String?, known: [String: String])>(
        initialState: (nil, [:]))
    private nonisolated let wantsXcode = OSAllocatedUnfairLock(initialState: false)
    private nonisolated let onChange = OSAllocatedUnfairLock<@Sendable () -> Void>(initialState: {})
    private var loop: Task<Void, Never>?
    /// A base the VM host sealed without its digest. Without this, each refresh
    /// would build the base again.
    private var unrecorded: (build: String, bake: String)?
    /// The bytes a build held for disk waits for, besides the floor.
    private var heldFor: UInt64?
    /// The last refresh got as far as an install.
    private var installed = false

    public init(_ parts: Parts, log: @escaping @Sendable (String) -> Void) {
        self.parts = parts
        // Many lines hold the guest's own words, which may reach a terminal.
        self.log = { line in
            var filter = TerminalFilter()
            log(String(decoding: filter.filter(Data(line.utf8)), as: UTF8.self))
        }
    }

    /// Nil unless a base is being built.
    public nonisolated var progress: Progress? { shown.withLock { $0 } }

    /// Whether the next base holds a copy of the Mac's Xcode. A change takes
    /// effect at the next `refresh`.
    public nonisolated func want(xcode: Bool) { wantsXcode.withLock { $0 = xcode } }

    public nonisolated var hasXcode: Bool { parts.xcode.installed() != nil }

    /// A base that passed its checks exists, so macOS runners can take jobs.
    public nonisolated var ready: Bool { sealed.withLock { $0 } }

    /// The sealed base's macOS, like `26.2`, as Apple's catalog named its build.
    /// Nil until a refresh saw that build as the catalog's newest.
    public nonisolated var version: String? { versions.withLock { v in v.base.flatMap { v.known[$0] } } }

    /// Called after each change of `progress` or `ready`.
    public nonisolated func onProgress(_ f: @escaping @Sendable () -> Void) { onChange.withLock { $0 = f } }

    /// On: a refresh now, then once a day, or sooner after a failure. Off:
    /// stops a build and deletes every base and restore image.
    public func turn(_ on: Bool) async {
        if on {
            guard loop == nil else { return }
            loop = Task {
                var backoff = Backoff(first: .seconds(60), most: .seconds(60 * 60)), builds = 0
                while !Task.isCancelled {
                    let done = await refresh()
                    if let need = heldFor {
                        // Held for disk: build once there is room, as jobs start, not a day later.
                        repeat {
                            guard (try? await parts.sleep(parts.recheck)) != nil else { return }
                        } while Supervisor.shortOfDisk(
                            free: await parts.supervisor.readFreeDisk(), needing: need + parts.supervisor.reserve.total,
                            held: true) != nil
                        continue
                    }
                    if Task.isCancelled { return }
                    var wait = Self.every
                    if done {
                        backoff.reset()
                        builds = 0
                    } else {
                        if installed { builds += 1 }
                        // Each build is long, so only a few follow one another.
                        if !installed || builds < Self.buildTries { wait = backoff.next() }
                        log("macOS base: trying again in \(MenuModel.duration(Double(wait.components.seconds), whole: true))")
                        // A catalog that cannot be read is no news while a base serves.
                        if installed || !ready {
                            show(Progress(step: .failed, next: Date(timeIntervalSinceNow: Double(wait.components.seconds))))
                        }
                    }
                    let slept: Void? = try? await parts.sleep(wait)
                    if progress != nil { show(nil) }
                    guard slept != nil else { return }
                }
            }
        } else {
            await stop()
            setReady(false)
            setBase(nil)
            do {
                let supervisor = parts.supervisor
                try await supervisor.ask(.ignore) { try await supervisor.host.macKeep(base: nil, image: nil) }
            } catch { log("macOS base: removing failed: \(error)") }
        }
    }

    /// Stops a build and keeps what is sealed: the app quits.
    public func stop() async {
        loop?.cancel()
        await loop?.value
        loop = nil
    }

    /// Builds a base from the newest image unless the base is of it. A new
    /// base replaces the old one only once it passed its check; a failure
    /// leaves the old base, and the image if it was whole, for the next try.
    /// True if the base is of the newest image.
    @discardableResult public func refresh() async -> Bool {
        let supervisor = parts.supervisor, host = supervisor.host
        heldFor = nil
        installed = false
        let image: RestoreImage, state: MacState
        do {
            // First, so a base from before serves while Apple's catalog cannot be read.
            state = try await supervisor.ask(.ignore) { try await host.macState() }
            setReady(!state.bases.isEmpty)
            image = try await parts.source.newest()
        } catch {
            if !Task.isCancelled { log("macOS base: looking for a newer macOS failed: \(error)") }
            return false
        }
        let old = state.bases.keys.first
        if image.version.wholeMatch(of: /[0-9.]{1,16}/) != nil {
            versions.withLock { $0.known[image.build] = image.version }
        }
        setBase(old)
        let xcode = wantsXcode.withLock { $0 } ? parts.xcode.installed() : nil
        do {
            // A base of the newest macOS that is too old, or has another Xcode or bake script, or none it should, is built again.
            let bake = Self.digest(parts.script)
            let otherBake = state.bake[image.build] != bake && !(unrecorded?.build == image.build && unrecorded?.bake == bake)
            let stale = state.bases[image.build] == nil || state.xcode[image.build] != xcode || otherBake
                || state.built[image.build].map { Date().timeIntervalSince($0) > Self.oldest } ?? false
            if stale { try await build(image, downloaded: state.images[image.build] != nil, xcode: xcode, bake: bake) }
            // The image stays, so a rebuild for another bake script or Xcode downloads nothing.
            if stale || state.bases.count > 1 || state.images.keys.contains(where: { $0 != image.build }) {
                try await supervisor.ask(.ignore) { try await host.macKeep(base: image.build, image: image.build) }
            }
            setBase(image.build)
            setReady(true)
            return true
        } catch {
            show(nil)
            if !Task.isCancelled { log("macOS base: \(error)") }
            // Tried again once there is room, from the image kept below.
            if error is DiskAlmostFull { heldFor = UInt64(VMRequest.macDiskGiB) << 30 }
            // An image the install failed on may be bad, so the next try downloads it again.
            let keep = error is InstallFailed ? nil : image.build
            try? await supervisor.ask(.ignore) { try await host.macKeep(base: old, image: keep) }
            return false
        }
    }

    /// Apple's guest setup, which logs into a new guest, is new in macOS 27.
    public static var runsHere: Bool {
        if #available(macOS 27, *) { true } else { false }
    }

    private func build(_ image: RestoreImage, downloaded: Bool, xcode: String?, bake: String) async throws {
        // Before the download of about 26 GB.
        guard Self.runsHere else { throw CatflapError("macOS guests need macOS 27 on this Mac") }
        let build = image.build
        try validateBuild(build)
        log("macOS base: building macOS \(image.version) (\(build))")
        var at = ContinuousClock.now
        func took(_ what: String) {
            let now = ContinuousClock.now
            log("macOS base: \(what) in \(MenuModel.duration(Double((now - at).components.seconds)))")
            at = now
        }
        let imageSize = downloaded ? 0 : try await parts.source.length(image)
        // The new base may write its whole disk while the old one stays.
        let disk = UInt64(VMRequest.macDiskGiB) << 30
        let need = disk + UInt64((imageSize + (1 << 30) - 1) >> 30) << 30
        let reserve = parts.supervisor.reserve, id = UUID()
        if let why = reserve.claim(id, need, free: await parts.supervisor.readFreeDisk()) {
            heldFor = need
            throw CatflapError("low on disk: \(why)")
        }
        defer { reserve.release(id) }
        if !downloaded {
            try await download(image, size: imageSize)
            reserve.lower(id, to: disk)
            took("downloaded")
        }
        // One slot for the whole build, so a busy macOS set cannot hold it back between steps.
        let slots = parts.supervisor.macSlots
        try await slots.takeForBuild { [self] in show(Progress(step: .queued, percent: nil)) }
        defer { slots.endBuild() }
        installed = true
        show(Progress(step: .installing, percent: 0))
        do {
            try await vm(.macInstall, build, config: Data(), limit: Self.installLimit) { [self] data in
                // The VM host's own lines: a percent each.
                for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
                    if let percent = Int(line.dropLast()), line.hasSuffix("%") { show(Progress(step: .installing, percent: percent)) }
                }
            }
        } catch {
            // A quit or a full disk during the install says nothing about the image.
            if Task.isCancelled || error is DiskAlmostFull { throw error }
            throw InstallFailed(error: error)
        }
        took("installed")
        if let xcode {
            try await copyXcode(xcode, into: build)
            took("copied Xcode \(xcode)")
        }
        try await setUp(build, bake: bake)
        took("set up and baked")
        show(Progress(step: .baking, percent: nil))
        let note = log
        try await vm(.macCheck, build, config: Data(Self.checkScript.utf8), limit: Self.checkLimit) { data in
            for line in String(decoding: data, as: UTF8.self).split(separator: "\n") { note("macOS base: check: \(line)") }
        }
        let failures = try await parts.probe(build)
        guard failures.isEmpty else {
            throw CatflapError("the isolation check failed in the new base: \(failures.joined(separator: "; "))")
        }
        took("checked a clone")
        let supervisor = parts.supervisor, host = supervisor.host
        try await supervisor.ask(.ignore) { try await host.macAccept(build: build) }
        let sealed = try await supervisor.ask(.ignore) { try await host.macState() }
        func gb(_ bytes: UInt64?) -> String { String(format: "%.1f", Double(bytes ?? 0) / 1e9) }
        log("macOS base: macOS \(build) sealed, \(gb(sealed.bases[build])) GB on disk, and its restore image \(gb(sealed.images[build])) GB")
        if sealed.bake[build] != bake {
            log("macOS base: the VM host did not record the bake script, so the base is not built again for it until Catflap restarts")
            unrecorded = (build, bake)
        }
        show(nil)
    }

    /// Goes on from the last byte after a failure, as long as Apple still
    /// offers the same image. The VM host takes it all as one stream.
    private func download(_ image: RestoreImage, size: Int64) async throws {
        show(Progress(step: .downloading, percent: 0))
        let source = parts.source, supervisor = parts.supervisor, host = supervisor.host
        let pipe = Pipe()
        let reader = pipe.fileHandleForReading, writer = pipe.fileHandleForWriting
        // A host that stopped reading must fail the download, not stall it.
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        let received = Flag()
        let receiving = Task {
            defer {
                received.set()
                try? reader.close()
            }
            try await supervisor.ask(.forward) { try await host.macReceive(build: image.build, size: size, from: reader) }
        }
        let reached = OSAllocatedUnfairLock<Int64>(initialState: 0)
        @Sendable func percent(_ at: Int64) -> Int { size > 0 ? Int(at * 100 / size) : 0 }
        do {
            var backoff = Backoff(first: .seconds(1), most: .seconds(600)), from: Int64 = 0, tries = 0
            while true {
                do {
                    try await source.download(image, size: size, from: from, to: writer) { [self] at in
                        let old = reached.withLock { old in defer { old = at }; return old }
                        if percent(at) != percent(old) { show(Progress(step: .downloading, percent: percent(at))) }
                    }
                    break
                } catch {
                    let at = reached.withLock { $0 }
                    if at > from {
                        backoff.reset()
                        tries = 0
                    }
                    from = at
                    tries += 1
                    // A host that stopped taking it, like one with a full disk, takes no more.
                    if Task.isCancelled || received.isSet || tries == Self.downloadTries { throw error }
                    let wait = backoff.next()
                    log("macOS base: the download stopped at \(percent(at))%, going on in \(wait): \(error)")
                    try await parts.sleep(wait)
                    // With no answer, the next range fails too and is counted.
                    let newest = try? await source.newest(), length = try? await source.length(image)
                    guard newest ?? image == image, length ?? size == size else {
                        throw CatflapError("Apple changed the restore image during its download")
                    }
                }
            }
            try writer.close()
        } catch {
            // The VM host reads the end and removes its partial image before this returns.
            try? writer.close()
            _ = await receiving.result
            throw error
        }
        try await receiving.value
    }

    /// The three safeguards, each of which refuses the whole copy: the source
    /// is the one bundle path, its seal must be intact, and the archive must
    /// hold exactly the bundle's files.
    private func copyXcode(_ version: String, into build: String) async throws {
        show(Progress(step: .copyingXcode, percent: nil))
        let xcode = parts.xcode, supervisor = parts.supervisor, host = supervisor.host
        try xcode.verify()
        let files = try xcode.files()
        let pipe = Pipe()
        let reader = pipe.fileHandleForReading, writer = pipe.fileHandleForWriting
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        let receiving = Task {
            defer { try? reader.close() }
            try await supervisor.ask(.forward) { try await host.macReceiveXcode(build: build, version: version, from: reader) }
        }
        let listed: Set<String>
        do {
            listed = try await xcode.archive(to: writer)
            try writer.close()
        } catch {
            try? writer.close()
            _ = await receiving.result
            throw error
        }
        try await receiving.value
        guard listed == files else {
            let extra = listed.subtracting(files).count, missing = files.subtracting(listed).count
            throw CatflapError("the Xcode archive differs from the bundle: \(extra) extra, \(missing) missing")
        }
    }

    /// The first start: Apple's guest setup makes the guest user with a
    /// password that only this run knows, then the bake script runs over SSH
    /// and the guest shuts down. The VM host seals the base on its exit line,
    /// with `bake` recorded.
    private func setUp(_ build: String, bake: String) async throws {
        show(Progress(step: .settingUp, percent: nil))
        let password = Self.password()
        let baker = parts.baker, script = parts.script, log = log
        let failed = Latch()
        let status = OneShot<Int32>()
        let baking = OSAllocatedUnfairLock(initialState: false)
        try await vm(.macSetup, build, config: Data(password.utf8), setup: bake, limit: Self.setupLimit, failed: failed) { _ in } bake: {
            [self] stream in
            Task {
                do {
                    let code = try await baker.bake(over: stream, user: "runner", password: password, script: script) { line in
                        if baking.withLock({ was in defer { was = true }; return !was }) {
                            self.show(Progress(step: .baking, percent: nil))
                        }
                        log("macOS base: \(line)")
                    }
                    status.set(.success(code))
                    if code != 0 {
                        log("macOS base: the bake script ended with \(code)")
                        failed.open()
                    }
                } catch {
                    log("macOS base: baking failed: \(error)")
                    status.set(.failure(error))
                    failed.open()
                }
            }
        }
        // The VM's exit line came from the script's last step, so this is 0.
        guard try await status.value() == 0 else { throw CatflapError("the bake script failed") }
    }

    /// Runs one VM of the base's life. Anything but exit 0 throws; `failed`
    /// ends the VM early.
    private func vm(
        _ mode: GuestMode, _ build: String, config: Data, setup: String? = nil, limit: Duration, failed: Latch = Latch(),
        output: @escaping @Sendable (Data) -> Void, bake: (@Sendable (FileHandle) -> Void)? = nil
    ) async throws {
        let sleep = parts.sleep
        let request = VMRequest(
            mode: mode, image: build, setup: setup, config: config, cpus: 4, memoryGiB: 8, diskGiB: 1,
            lifetime: Self.bootLimit + limit + Supervisor.hostMargin)
        let ran = try await parts.supervisor.runVM(
            UUID(), request, bootLimit: { try await sleep(Self.bootLimit) },
            limit: {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { try await sleep(limit) }
                    group.addTask { try await untrusted { await failed.wait() } }
                    try await group.next()
                    group.cancelAll()
                }
            }, bake: bake, output: output)
        guard let (outcome, _) = ran, outcome == .exited(0) else {
            throw CatflapError("\(mode.step) macOS \(build) failed: \(ran.map { "\($0.0)" } ?? "no VM")")
        }
    }

    private nonisolated func setReady(_ on: Bool) {
        guard sealed.withLock({ was in defer { was = on }; return was != on }) else { return }
        onChange.withLock { $0 }()
    }

    private nonisolated func setBase(_ build: String?) { versions.withLock { $0.base = build } }

    private nonisolated func show(_ p: Progress?) {
        shown.withLock { $0 = p }
        onChange.withLock { $0 }()
    }

    /// SHA-256 in hex, as the base records its bake script.
    static func digest(_ script: String) -> String {
        SHA256.hash(data: Data(script.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// 24 letters and digits: about 143 bits.
    static func password() -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        var rng = SystemRandomNumberGenerator()
        return String((0..<24).map { _ in alphabet[Int(rng.next(upperBound: UInt(alphabet.count)))] })
    }
}

/// The install from a restore image failed; it reads as its cause.
private struct InstallFailed: Error, CustomStringConvertible {
    var error: any Error
    var description: String { "\(error)" }
}

extension GuestMode {
    fileprivate var step: String {
        switch self {
        case .macInstall: "installing"
        case .macSetup: "setting up"
        default: "checking a clone of"
        }
    }
}
