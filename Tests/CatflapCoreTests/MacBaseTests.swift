import Darwin
import Foundation
import Testing

@testable import CatflapCore
@testable import CatflapHost
@testable import CatflapShared

/// Plays Virtualization.framework for macOS guests. An install writes the VM's
/// files and copies the image's bytes into the disk, so a test can see which
/// image a base came from. A first start prints the exit line once `bakeDone`
/// opens, as the bake script's last step does; a clone prints `cloneLine`.
final class FakeMacEngine: MacEngine, @unchecked Sendable {
    struct Boot {
        var spec: MacBootSpec
        /// The config disk's bytes, read through the VM's own handle once it runs.
        var config: FileHandle?
        var hadIdentifier: Bool
        /// The disk, the auxiliary storage and the config disk lost their names while the VM ran.
        var unlinked = false
    }

    var failInstall = false
    var installHangs = false
    var cloneLine = "catflap-exit 0\n"
    /// A clone runs, printing nothing, until it is stopped: a job that takes long.
    var cloneHangs = false
    /// The first start loses the bake script's digest, as an older VM host would not write it.
    var dropsDigest = false
    /// The bake script's last step: the guest prints its exit line and stops.
    private var _bakeDone = Latch()
    /// The latest first start's; each first start gets its own.
    var bakeDone: Latch { lock.withLock { _bakeDone } }
    private let lock = NSLock()
    private var _boots: [Boot] = []
    private var _installs: [Data] = []
    var boots: [Boot] { lock.withLock { _boots } }
    /// Each install's restore image bytes.
    var installs: [Data] { lock.withLock { _installs } }

    func install(_ image: URL, into files: MacFiles, progress: @escaping @Sendable (Double) -> Void) async throws {
        let bytes = try Data(contentsOf: image)
        lock.withLock { _installs.append(bytes) }
        for url in [files.hardwareModel, files.machineIdentifier, files.auxiliary] { try Data("x".utf8).write(to: url) }
        try bytes.write(to: files.disk)
        progress(0.5)
        if installHangs { try await Task.sleep(for: .seconds(60)) }
        progress(1)
        if failInstall { throw CatflapError("install failed") }
    }

    func boot(_ spec: MacBootSpec) async throws -> any Machine {
        _ = try FileHandle(forUpdating: spec.files.disk)
        let config = try spec.config.map { try FileHandle(forReadingFrom: $0.url) }
        let machine = FakeMachine()
        let had = FileManager.default.fileExists(atPath: spec.files.machineIdentifier.path)
        let i = lock.withLock {
            _boots.append(Boot(spec: spec, config: config, hadIdentifier: had))
            return _boots.count - 1
        }
        let console = spec.console
        if spec.setup != nil {
            if dropsDigest { try FileManager.default.removeItem(at: spec.files.bakeDigest) }
            let done = Latch()
            lock.withLock { _bakeDone = done }
            Task {
                await done.wait()
                // A real VM writes nothing once stopped; this one can outlive its run and find the console closed.
                try? console.write(contentsOf: Data("catflap-exit 0\n".utf8))
                machine.stopped.open()
            }
        } else {
            let line = cloneLine, hangs = cloneHangs, files = spec.files, config = spec.config?.url
            Task {
                for _ in 0..<100 {
                    let gone = ![files.disk, files.auxiliary, config].compactMap { $0 }.contains {
                        FileManager.default.fileExists(atPath: $0.path)
                    }
                    if gone {
                        lock.withLock { _boots[i].unlinked = true }
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(20))
                }
                if hangs { return }
                try? console.write(contentsOf: Data(line.utf8))
                machine.stopped.open()
            }
        }
        return machine
    }

    /// What clone `i`'s config disk held.
    func config(_ i: Int) -> String {
        guard let h = boots[i].config else { return "" }
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = pread(h.fileDescriptor, &buf, buf.count, 0)
        return String(decoding: buf.prefix(max(n, 0)), as: UTF8.self)
    }
}

/// Serves one restore image per build. `failAfter` breaks each download at
/// that byte; `cuts` break one each, in turn.
final class FakeSource: ImageSource, @unchecked Sendable {
    private let lock = NSLock()
    private var _newest = "26C62"
    var failAfter: Int?
    private var _cuts: [Int] = []
    var cuts: [Int] {
        get { lock.withLock { _cuts } }
        set { lock.withLock { _cuts = newValue } }
    }
    /// Apple changes what it offers once a download broke.
    var onBreak: @Sendable (FakeSource) -> Void = { _ in }
    private var _extra: Int64 = 0
    /// Added to the image's true length.
    var extra: Int64 {
        get { lock.withLock { _extra } }
        set { lock.withLock { _extra = newValue } }
    }
    private var _froms: [Int64] = []
    /// Where each download started.
    var froms: [Int64] { lock.withLock { _froms } }
    var catalogFails = false
    var newestVersion = "27.3"
    private var _downloads = 0
    var newestBuild: String {
        get { lock.withLock { _newest } }
        set { lock.withLock { _newest = newValue } }
    }
    var downloads: Int { lock.withLock { _downloads } }

    static func bytes(_ build: String) -> Data { Data(String(repeating: "image \(build) ", count: 5000).utf8) }

    func newest() async throws -> RestoreImage {
        if catalogFails { throw CatflapError("no catalog") }
        return RestoreImage(build: newestBuild, version: newestVersion, url: URL(string: "https://example.invalid/\(newestBuild).ipsw")!)
    }

    func length(_ image: RestoreImage) async throws -> Int64 { Int64(Self.bytes(image.build).count) + extra }

    func download(
        _ image: RestoreImage, size: Int64, from: Int64, to: FileHandle, got: @escaping @Sendable (Int64) -> Void
    ) async throws {
        let cut = lock.withLock {
            _downloads += 1
            _froms.append(from)
            return _cuts.isEmpty ? failAfter : _cuts.removeFirst()
        }
        let bytes = Self.bytes(image.build)
        if let cut {
            if cut > from {
                try to.write(contentsOf: bytes[Int(from)..<cut])
                got(Int64(cut))
            }
            onBreak(self)
            throw CatflapError("download failed")
        }
        for start in stride(from: Int(from), to: bytes.count, by: 10000) {
            try to.write(contentsOf: bytes[start..<min(start + 10000, bytes.count)])
            got(Int64(min(start + 10000, bytes.count)))
        }
    }
}

/// Records what it was asked to run; the guest finishes its bake once it returns 0.
final class FakeBaker: Baker, @unchecked Sendable {
    let engine: FakeMacEngine
    var code: Int32 = 0
    /// Bakes until the relay closes the stream, as ssh does when the VM stops.
    var hangs = false
    /// The guest prints its exit line and stops before ssh reports a failure.
    var guestExits = false
    var says = "catflap: baking"
    private let lock = NSLock()
    private var _asked: [(user: String, password: String, script: String)] = []
    var asked: [(user: String, password: String, script: String)] { lock.withLock { _asked } }

    init(engine: FakeMacEngine) { self.engine = engine }

    func bake(
        over stream: FileHandle, user: String, password: String, script: String, line: @escaping @Sendable (String) -> Void
    ) async throws -> Int32 {
        lock.withLock { _asked.append((user, password, script)) }
        line(says)
        if hangs {
            await Task.detached { _ = try? stream.readToEnd() }.value
            return 255
        }
        if code == 0 || guestExits { engine.bakeDone.open() }
        // As ssh does: its status arrives once the guest is gone.
        if guestExits { await Task.detached { _ = try? stream.readToEnd() }.value }
        return code
    }
}

/// The Mac's Xcode: an archive of whole blocks, named by its version.
final class FakeXcode: XcodeSource, @unchecked Sendable {
    private let lock = NSLock()
    private var _version: String? = "27.3 (27C47)"
    var version: String? {
        get { lock.withLock { _version } }
        set { lock.withLock { _version = newValue } }
    }
    var verifyFails = false
    /// A name the archive holds and the bundle does not.
    var addsAFile = false
    private var _archives = 0
    var archives: Int { lock.withLock { _archives } }

    static let names: Set<String> = ["Xcode.app/", "Xcode.app/Contents/", "Xcode.app/Contents/Info.plist"]

    func bytes() -> Data {
        var d = Data("Xcode \(version ?? "")".utf8)
        d.append(Data(count: 1024 - d.count))
        return d
    }

    func installed() -> String? { version }
    func verify() throws { if verifyFails { throw CatflapError("Xcode is not Apple's with its seal intact") } }
    func files() throws -> Set<String> { Self.names }
    func archive(to: FileHandle) async throws -> Set<String> {
        lock.withLock { _archives += 1 }
        try to.write(contentsOf: bytes())
        return addsAFile ? Self.names.union(["Xcode.app/Contents/extra"]) : Self.names
    }
}

/// A macOS base over the fake engine, behind the VM host's XPC as the app has it.
struct Mac {
    let fixture: Fixture
    let engine = FakeMacEngine()
    let source = FakeSource()
    let baker: FakeBaker
    let base: MacBase
    let supervisor: Supervisor
    let steps = Steps()
    let xcode = FakeXcode()
    let store: URL
    let lines = Collected()
    let space = Space()
    /// What the isolation probe of a new base finds.
    let probed = Probed()

    final class Probed: @unchecked Sendable {
        private let lock = NSLock()
        private var _failures: [String] = []
        private var _builds: [String] = []
        var failures: [String] {
            get { lock.withLock { _failures } }
            set { lock.withLock { _failures = newValue } }
        }
        var builds: [String] { lock.withLock { _builds } }
        var onProbe: @Sendable () async -> Void = {}
        func probe(_ build: String) async -> [String] {
            await onProbe()
            return lock.withLock {
                _builds.append(build)
                return _failures
            }
        }
    }

    final class Steps: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [MacBase.Progress?] = []
        var all: [MacBase.Progress?] { lock.withLock { list } }
        /// The words in the order shown, each run of one word once; none ends a build.
        var words: [String] {
            all.map { $0?.step.rawValue ?? "none" }.reduce(into: []) { if $0.last != $1 { $0.append($1) } }
        }
        func add(_ p: MacBase.Progress?) { lock.withLock { list.append(p) } }
    }

    /// With `clock`, every wait of the base runs on it.
    init(diskWatch: Duration = .seconds(2), clock: ManualClock? = nil) throws {
        fixture = try Fixture()
        store = fixture.root.appending(path: "macos")
        baker = FakeBaker(engine: engine)
        var supervisor = fixture.supervisor(FakeEngine(), mac: engine)
        supervisor.freeDisk = { [space] in try await space.read() }
        supervisor.freeNow = { [space] in try await space.read().now }
        supervisor.diskWatch = diskWatch
        self.supervisor = supervisor
        base = MacBase(
            MacBase.Parts(
                supervisor: supervisor, source: source, baker: baker, script: "the bake script",
                sleep: { if let clock { try await clock.sleep(for: $0) } else { try await Task.sleep(for: $0) } }, xcode: xcode,
                recheck: .milliseconds(20),
                probe: { [probed] in await probed.probe($0) })
        ) { [lines] in lines.append(Data("\($0)\n".utf8)) }
        let steps = steps, base = base
        base.onProgress { steps.add(base.progress) }
    }

    /// Another base over the same store, as the next app with another bake script has it.
    func base(script: String) -> MacBase {
        MacBase(
            MacBase.Parts(
                supervisor: supervisor, source: source, baker: baker, script: script,
                sleep: { try await Task.sleep(for: $0) }, xcode: xcode, probe: { [probed] in await probed.probe($0) })
        ) { [lines] in lines.append(Data("\($0)\n".utf8)) }
    }

    func state() async throws -> MacState { try await supervisor.host.macState() }

    /// The names in both of the store's folders: a half-built base or image shows here.
    var files: [String] {
        [store, fixture.macImages].flatMap { (try? FileManager.default.contentsOfDirectory(atPath: $0.path)) ?? [] }.sorted()
    }

    func remove() { fixture.remove() }
}

func eventually(_ condition: @Sendable () async throws -> Bool) async throws {
    for _ in 0..<300 {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(50))
    }
    Issue.record("condition not met in 15s")
}

extension VMSuites {
    @Suite struct MacBaseTests {
        @Test func aRefreshDownloadsInstallsSetsUpBakesChecksAndSealsTheNewestImage() async throws {
            let m = try Mac()
            defer { m.remove() }

            #expect(await m.base.refresh())

            var state = try await m.state()
            #expect(state.built.removeValue(forKey: "26C62") != nil)
            #expect(
                state
                    == MacState(
                        bases: ["26C62": try #require(state.bases["26C62"])],
                        bake: ["26C62": MacBase.digest("the bake script")]))
            #expect(m.files == ["base-26C62"])
            #expect(m.engine.installs == [FakeSource.bytes("26C62")])
            let boots = m.engine.boots
            try #require(boots.count == 2)
            // The first start makes the guest user with this build's password; the clone gets none.
            let setup = try #require(boots[0].spec.setup)
            #expect(setup.user == "runner" && setup.password.count == 24)
            #expect(m.baker.asked.map(\.password) == [setup.password])
            #expect(m.baker.asked.map(\.script) == ["the bake script"])
            #expect(boots[1].spec.setup == nil)
            #expect(m.engine.config(1).contains("catflap-config"))
            #expect(m.engine.config(1).contains("Runner.Listener"))
            #expect(m.steps.words == ["Downloading", "Installing", "Setting up", "Baking", "none"])
            #expect(m.steps.all.contains(MacBase.Progress(step: .installing, percent: 50)))
            #expect(m.steps.all.contains(MacBase.Progress(step: .downloading, percent: 100)))
            #expect(m.base.progress == nil)
            #expect(try await m.supervisor.leftovers().isEmpty)
        }

        @Test func aBuildHoldsOneMacOSSlotThroughEveryStepAndGivesItBack() async throws {
            let m = try Mac()
            defer { m.remove() }
            let slots = m.supervisor.macSlots, held = Collected()
            m.base.onProgress { [base = m.base] in
                if let p = base.progress { held.append(Data("\(p.step.rawValue) \(slots.free) \(slots.building)\n".utf8)) }
            }

            #expect(await m.base.refresh())

            let lines = held.text.split(separator: "\n").filter { !$0.hasPrefix("Downloading") }
            // Each step shows before its VM starts, so a slot per step would read 2 free here.
            #expect(lines.contains("Setting up 1 true") && lines.contains("Baking 1 true"), "\(lines)")
            #expect(lines.allSatisfy { $0.hasSuffix(" 1 true") }, "\(lines)")
            #expect(slots.free == 2 && !slots.building)
        }

        @Test func aBuildWaitingForASlotReadsQueuedAndGoesAheadOfAJob() async throws {
            let m = try Mac()
            defer { m.remove() }
            let slots = m.supervisor.macSlots
            #expect(slots.take() && slots.take())
            let refresh = Task { await m.base.refresh() }
            // Shown only once the build is queued.
            try await eventually { m.base.progress?.step == .queued }
            #expect(slots.buildsWaiting == 1)

            slots.give()
            #expect(!slots.take(), "the build took the freed slot")
            #expect(await refresh.value)
            #expect(slots.free == 1)
            slots.give()
        }

        @Test func aSealedBaseIsReadOnlyAndACloneHasAFreshIdentifierAndNoNamedFiles() async throws {
            let m = try Mac()
            defer { m.remove() }

            #expect(await m.base.refresh())

            let base = MacFiles(folder: m.store.appending(path: "base-26C62"))
            for url in [base.disk, base.auxiliary, base.hardwareModel, base.machineIdentifier, base.folder] {
                #expect(!FileManager.default.isWritableFile(atPath: url.path))
            }
            let boots = m.engine.boots
            let clone = try #require(boots.last)
            #expect(clone.spec.files.folder != base.folder)
            #expect(clone.unlinked)
            // No identifier file: the engine makes a fresh one, so two clones can run at once.
            #expect(boots.first?.hadIdentifier == true && !clone.hadIdentifier)
            #expect(m.fixture.ourFiles().isEmpty)
        }

        @Test func aRefreshOfTheSameImageBuildsNothing() async throws {
            let m = try Mac()
            defer { m.remove() }
            #expect(await m.base.refresh())

            #expect(await m.base.refresh())

            #expect(m.source.downloads == 1)
            #expect(m.engine.boots.count == 2)
            #expect(m.files == ["base-26C62"])
        }

        @Test func aNewerImageIsBuiltIntoANewBaseAndTheOldOneGoesAfter() async throws {
            let m = try Mac()
            defer { m.remove() }
            #expect(await m.base.refresh())
            m.source.newestBuild = "26D10"
            m.engine.cloneLine = ""

            // Its check fails: the old base is still the one.
            #expect(await !m.base.refresh())
            #expect(Set(try await m.state().bases.keys) == ["26C62"])

            m.engine.cloneLine = "catflap-exit 0\n"
            #expect(await m.base.refresh())
            #expect(Set(try await m.state().bases.keys) == ["26D10"])
            #expect(m.files == ["base-26D10"])
            #expect(m.engine.installs.last == FakeSource.bytes("26D10"))
            // The whole image was kept after the failure, so it was not downloaded again.
            #expect(m.source.downloads == 2)
        }

        enum Failure: String, CaseIterable { case catalog, download, install, bake, sshAfterExit, check }

        @Test(arguments: Failure.allCases)
        func aFailureAtAnyStepLeavesTheOldBaseAndNothingHalfBuilt(_ failure: Failure) async throws {
            let m = try Mac()
            defer { m.remove() }
            #expect(await m.base.refresh())
            m.source.newestBuild = "26D10"
            switch failure {
            case .catalog: m.source.catalogFails = true
            case .download: (m.source.failAfter, m.source.onBreak) = (1000, { $0.extra = 1 })
            case .install: m.engine.failInstall = true
            case .bake: m.baker.code = 1
            case .sshAfterExit: (m.baker.code, m.baker.guestExits) = (255, true)
            case .check: m.engine.cloneLine = "catflap-exit 1\n"
            }

            #expect(await !m.base.refresh())

            let state = try await m.state()
            #expect(Set(state.bases.keys) == ["26C62"])
            // A whole image stays for the next try; a partial one, or one the install
            // failed on, does not.
            let image =
                switch failure {
                case .catalog, .download, .install: nil as String?
                default: "26D10"
                }
            #expect(Array(state.images.keys) == (image.map { [$0] } ?? []))
            #expect(m.files == (image.map { ["\($0).ipsw"] } ?? []) + ["base-26C62"])
            #expect(m.fixture.ourFiles().isEmpty)
            #expect(m.base.progress == nil)
        }

        /// Waits out the base's next waits, each of which must be as long as said.
        func passWaits(_ waits: [Duration], _ clock: ManualClock) async throws {
            for wait in waits {
                try await eventually { clock.sleeping(due: wait) == 1 }
                clock.advance(by: wait)
            }
        }

        @Test func aBrokenDownloadGoesOnFromItsLastByte() async throws {
            let clock = ManualClock(), m = try Mac(clock: clock)
            defer { m.remove() }
            m.source.cuts = [1000, 30_000, 30_000]
            let refresh = Task { await m.base.refresh() }

            // Each new byte starts the waits again.
            try await passWaits([.seconds(1), .seconds(1), .seconds(2)], clock)

            #expect(await refresh.value)
            #expect(m.source.froms == [0, 1000, 30_000, 30_000])
            #expect(m.engine.installs == [FakeSource.bytes("26C62")], "the whole image, each byte once")
            #expect(m.lines.text.contains("the download stopped at 50%, going on in 1.0 seconds: download failed"))
        }

        @Test(arguments: [true, false])
        func anImageAppleChangedDuringItsDownloadStartsOver(build: Bool) async throws {
            let clock = ManualClock(), m = try Mac(clock: clock)
            defer { m.remove() }
            m.source.cuts = [1000]
            m.source.onBreak = { if build { $0.newestBuild = "26D10" } else { $0.extra = 1 } }
            let refresh = Task { await m.base.refresh() }
            try await passWaits([.seconds(1)], clock)
            #expect(await !refresh.value)
            #expect(m.source.froms == [0] && m.files.isEmpty)

            m.source.extra = 0
            #expect(await m.base.refresh())
            #expect(m.source.froms == [0, 0])
            #expect(m.engine.installs == [FakeSource.bytes(build ? "26D10" : "26C62")])
        }

        @Test func aDownloadThatGetsNoByteInTwentyTriesFails() async throws {
            let clock = ManualClock(), m = try Mac(clock: clock)
            defer { m.remove() }
            m.source.failAfter = 1000
            let refresh = Task { await m.base.refresh() }
            try await passWaits((0..<MacBase.downloadTries - 1).map { .seconds(min(1 << $0, 600)) }, clock)
            #expect(await !refresh.value)
            #expect(m.source.downloads == MacBase.downloadTries && m.files.isEmpty)
        }

        @Test func aCatalogThatDoesNotLoadIsReadAgainInMinutesAndTheRowSaysSo() async throws {
            let clock = ManualClock(), m = try Mac(clock: clock)
            defer { m.remove() }
            m.source.catalogFails = true
            await m.base.turn(true)
            try await eventually { clock.sleeping(due: .seconds(60)) == 1 }
            let shown = try #require(m.base.progress)
            let next = try #require(shown.next)
            #expect(shown.step == .failed && abs(next.timeIntervalSinceNow - 60) < 20)

            clock.advance(by: .seconds(60))
            try await eventually { clock.sleeping(due: .seconds(120)) == 1 }
            m.source.catalogFails = false
            clock.advance(by: .seconds(120))
            try await eventually { clock.sleeping(due: MacBase.every) == 1 }
            #expect(m.base.ready && m.base.progress == nil)

            // With a base to serve jobs, the row stays away.
            m.source.catalogFails = true
            clock.advance(by: MacBase.every)
            try await eventually { clock.sleeping(due: .seconds(60)) == 1 }
            #expect(m.base.ready && m.base.progress == nil)
            await m.base.turn(false)
        }

        @Test func aBaseThatKeepsFailingItsIsolationCheckIsBuiltThreeTimesThenOnceADay() async throws {
            let clock = ManualClock(), m = try Mac(clock: clock)
            defer { m.remove() }
            m.probed.failures = ["FAIL local  macos/x open"]
            await m.base.turn(true)
            var built = 0
            for wait: Duration in [.seconds(60), .seconds(120), MacBase.every, MacBase.every] {
                built += 1
                // A boot's limit is a minute too, so first the build is over.
                try await eventually { m.base.progress?.step == .failed && clock.sleeping(due: wait) == 1 }
                #expect(m.engine.installs.count == built && !m.base.ready)
                clock.advance(by: wait)
            }
            #expect(m.source.downloads == 1)
            await m.base.turn(false)
            #expect(m.base.progress == nil)
        }

        @Test func anImageTheInstallFailedOnIsDownloadedAgain() async throws {
            let m = try Mac()
            defer { m.remove() }
            m.engine.failInstall = true
            #expect(await !m.base.refresh())

            m.engine.failInstall = false
            #expect(await m.base.refresh())
            #expect(m.source.downloads == 2)
            #expect(m.files == ["base-26C62"])
        }

        /// The menu names the base's macOS as Apple's catalog named its build.
        @Test func theBaseKeepsTheVersionOfItsOwnBuild() async throws {
            let m = try Mac()
            defer { m.remove() }
            #expect(m.base.version == nil)
            #expect(await m.base.refresh())
            #expect(m.base.version == "27.3")

            m.source.newestBuild = "26D10"
            m.source.newestVersion = "27.4"
            m.engine.cloneLine = ""
            #expect(await !m.base.refresh())
            #expect(m.base.version == "27.3", "the kept base shows its own version")

            m.engine.cloneLine = "catflap-exit 0\n"
            #expect(await m.base.refresh())
            #expect(m.base.version == "27.4")
            await m.base.turn(false)
            #expect(m.base.version == nil)
        }

        @Test func aBuildStartsOnlyWithRoomForTheWholeNewBaseAndTheImage() async throws {
            let m = try Mac()
            defer { m.remove() }
            // The fake image is under 1 GiB, so it counts as 1.
            m.space.set(gib: Supervisor.diskFloorGiB + VMRequest.macDiskGiB)

            #expect(await !m.base.refresh())
            #expect(m.source.downloads == 0 && m.engine.boots.isEmpty)
            #expect(m.lines.text.contains("macOS base: low on disk: 116.0 GiB free, 117.0 GiB needed"))

            m.space.set(gib: Supervisor.diskFloorGiB + VMRequest.macDiskGiB + 1)
            #expect(await m.base.refresh())
        }

        @Test func aBuildHeldForDiskStartsOnceThereIsRoom() async throws {
            let m = try Mac()
            defer { m.remove() }
            m.space.set(gib: 0)
            await m.base.turn(true)
            try await eventually { m.lines.text.contains("macOS base: low on disk") }
            #expect(m.source.downloads == 0)

            m.space.set(gib: 1000)
            try await eventually { m.base.ready }
            #expect(m.files == ["base-26C62"])
            await m.base.turn(false)
        }

        /// It holds no slot while it waits for room, and reads Queued only once it waits for a slot.
        @Test func aBuildHeldForDiskThenWaitsForASlot() async throws {
            let m = try Mac()
            defer { m.remove() }
            let slots = m.supervisor.macSlots
            #expect(slots.take() && slots.take())
            m.space.set(gib: 0)
            await m.base.turn(true)
            try await eventually { m.lines.text.contains("macOS base: low on disk") }
            #expect(slots.buildsWaiting == 0 && m.base.progress == nil)

            m.space.set(gib: 1000)
            try await eventually { m.base.progress?.step == .queued }
            #expect(slots.buildsWaiting == 1 && m.engine.boots.isEmpty)

            slots.give()
            try await eventually { m.base.ready }
            #expect(slots.free == 1 && !slots.building)
            await m.base.turn(false)
            slots.give()
        }

        /// The Mac's room is one: a build counts what running jobs may still write.
        @Test func aBuildCountsTheRunningJobsRoom() async throws {
            let m = try Mac()
            defer { m.remove() }
            m.space.set(gib: Supervisor.diskFloorGiB + VMRequest.macDiskGiB + 1)
            let job = UUID(), reserve = m.supervisor.reserve
            #expect(reserve.claim(job, 1 << 30, free: .success(Space.plenty)) == nil)
            #expect(await !m.base.refresh())
            #expect(m.lines.text.contains("low on disk: 117.0 GiB free, 118.0 GiB needed"))
            #expect(reserve.total == 1 << 30, "a build that did not start holds none")

            reserve.release(job)
            let held = Collected()
            m.base.onProgress { [base = m.base] in
                if let p = base.progress { held.append(Data("\(p.step.rawValue) \(reserve.total >> 30)\n".utf8)) }
            }
            #expect(await m.base.refresh())
            #expect(held.text.contains("Downloading 97\n") && held.text.contains("Baking 96\n"))
            #expect(reserve.total == 0)
        }

        @Test(arguments: [true, false])
        func aBuildStoppedForTheMacsDiskKeepsItsImageAndStartsAgainWithRoom(installing: Bool) async throws {
            let m = try Mac(diskWatch: .milliseconds(20))
            defer { m.remove() }
            (m.engine.installHangs, m.baker.hangs) = (installing, !installing)
            await m.base.turn(true)
            try await eventually { installing ? !m.engine.installs.isEmpty : !m.baker.asked.isEmpty }
            m.space.set(gib: Supervisor.diskStopGiB - 1)
            try await eventually { m.lines.text.contains("disk is almost full") && m.base.progress == nil }
            #expect(!m.base.ready && m.files == ["26C62.ipsw"])

            (m.engine.installHangs, m.baker.hangs) = (false, false)
            m.space.set(gib: 1000)
            try await eventually { m.base.ready }
            #expect(m.source.downloads == 1)
            await m.base.turn(false)
        }

        @Test func aNewBaseThatFailsTheIsolationProbeIsNotUsed() async throws {
            let m = try Mac()
            defer { m.remove() }
            m.probed.failures = ["FAIL local  macos/mac-if1:80 open"]
            #expect(await !m.base.refresh())
            #expect(m.probed.builds == ["26C62"])
            #expect(!m.base.ready && m.files == ["26C62.ipsw"])
            #expect(m.lines.text.contains("the isolation check failed in the new base: FAIL local  macos/mac-if1:80 open"))

            m.probed.failures = []
            #expect(await m.base.refresh())
            #expect(m.base.ready)
        }

        @Test func aRebuildOfTheSameBuildThatFailsItsCheckLeavesTheOldBase() async throws {
            let m = try Mac()
            defer { m.remove() }
            #expect(await m.base.refresh())
            let next = m.base(script: "a newer bake script")
            m.engine.cloneLine = "catflap-exit 1\n"

            #expect(await !next.refresh())
            #expect(try await m.state().bake == ["26C62": MacBase.digest("the bake script")])
            #expect(m.files == ["26C62.ipsw", "base-26C62"], "the next try needs the image")

            m.engine.cloneLine = "catflap-exit 0\n"
            #expect(await next.refresh())
            #expect(try await m.state().bake == ["26C62": MacBase.digest("a newer bake script")])
        }

        @Test func noJobIsClonedFromABaseWhoseChecksHaveNotPassed() async throws {
            let m = try Mac()
            defer { m.remove() }
            let seen = Collected()
            m.probed.onProbe = { [supervisor = m.supervisor] in
                let bases = (try? await supervisor.host.macState().bases.keys.sorted()) ?? []
                seen.append(Data("\(bases)".utf8))
            }
            #expect(await m.base.refresh())
            #expect(seen.text == "[]", "the new base is no job's while it is probed")
            #expect(m.files == ["base-26C62"])
        }

        @Test func aStartRemovesABaseWhoseChecksHadNotPassed() async throws {
            let m = try Mac()
            defer { m.remove() }
            try sealFakeBase(m.fixture)
            try FileManager.default.createDirectory(at: m.store.appending(path: "unchecked-26D10"), withIntermediateDirectories: true)
            m.fixture.host(FakeEngine()).sweep()
            #expect(m.files == ["base-26C62"])
        }

        /// 0.5 kept the image beside the base.
        @Test func aStartKeepsAWholeImageInCachesAndRemovesAPartialOneAndOneBesideTheBase() async throws {
            let m = try Mac()
            defer { m.remove() }
            try sealFakeBase(m.fixture)
            try FileManager.default.createDirectory(at: m.fixture.macImages, withIntermediateDirectories: true)
            for file in [m.store.appending(path: "26C62.ipsw"), m.fixture.macImages.appending(path: "26D10.ipsw"),
                m.fixture.macImages.appending(path: "26D11.part")]
            { try Data("x".utf8).write(to: file) }

            m.fixture.host(FakeEngine()).sweep()

            #expect(m.files == ["26D10.ipsw", "base-26C62"])
            #expect(FileManager.default.fileExists(atPath: m.fixture.macImages.appending(path: "26D10.ipsw").path))
        }

        @Test func aStartKeepsBothKindsOfBaseOutOfBackups() async throws {
            let m = try Mac()
            defer { m.remove() }
            m.fixture.host(FakeEngine()).sweep()
            for folder in [m.store, m.fixture.bases] {
                let fresh = URL(fileURLWithPath: folder.path)
                #expect(try fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
            }
        }

        /// The probe runs in a clone of the unchecked base, and its own lines decide.
        @Test func theProbeOfANewBaseReadsItsLinesAndFailsWithoutThem() async throws {
            let m = try Mac()
            defer { m.remove() }
            let made = MacStore(directory: m.store, images: m.fixture.macImages)
            let files = try made.startBuilding("26C62")
            for url in [files.disk, files.auxiliary, files.hardwareModel, files.machineIdentifier] { try Data("x".utf8).write(to: url) }
            try made.seal("26C62")
            let good = """
                probe local macos/private:22 refused
                probe public macos/github.com:443 open
                probe public macos/api.github.com:443 open

                """
            m.engine.cloneLine = good + "catflap-exit 0\n"
            #expect(try await m.supervisor.newBaseFailures("26C62", script: "probe").isEmpty)
            m.engine.cloneLine = good.replacingOccurrences(of: "refused", with: "open") + "catflap-exit 0\n"
            #expect(try await !m.supervisor.newBaseFailures("26C62", script: "probe").isEmpty)
            m.engine.cloneLine = "catflap-exit 0\n"
            #expect(try await !m.supervisor.newBaseFailures("26C62", script: "probe").isEmpty)
            await #expect(throws: CatflapError.self) {
                _ = try await m.supervisor.newBaseFailures("26C62", script: nil)
            }
        }

        /// Virtualization.framework refuses a third macOS guest.
        @Test func theChecksMacOSProbeTakesASlotAndStartsNoThirdVM() async throws {
            let m = try Mac()
            defer { m.remove() }
            try sealFakeBase(m.fixture)
            let slots = m.supervisor.macSlots
            #expect(slots.take() && slots.take())
            #expect(try await m.supervisor.macProbe(script: "probe") == nil)
            #expect(m.engine.boots.isEmpty)

            slots.give()
            m.engine.cloneHangs = true
            let probe = Task { try await m.supervisor.macProbe(script: "probe") }
            try await waitFor { m.engine.boots.count == 1 }
            #expect(slots.free == 0)
            probe.cancel()
            _ = await probe.result
            #expect(slots.free == 1)
            slots.give()
        }

        @Test func turningItOffDeletesTheBaseAndTheImage() async throws {
            let m = try Mac()
            defer { m.remove() }
            await m.base.turn(true)
            try await eventually { m.files == ["base-26C62"] }

            await m.base.turn(false)

            #expect(try await m.state() == MacState())
            #expect(m.files.isEmpty)
        }

        @Test func turningItOffDuringABuildStopsItAndLeavesNothing() async throws {
            let m = try Mac()
            defer { m.remove() }
            m.baker.hangs = true
            await m.base.turn(true)
            try await eventually { !m.baker.asked.isEmpty }
            #expect(m.base.progress?.step == .baking)

            await m.base.turn(false)

            #expect(try await m.state() == MacState())
            #expect(m.files.isEmpty)
            #expect(m.fixture.ourFiles().isEmpty)
        }

        @Test func withXcodeOffTheBaseHoldsNoXcode() async throws {
            let m = try Mac()
            defer { m.remove() }
            #expect(await m.base.refresh())
            #expect(try await m.state().xcode.isEmpty)
            #expect(m.engine.boots.first?.spec.config == nil, "the first start gets no Xcode disk")
            #expect(m.xcode.archives == 0)
        }

        @Test func withXcodeOnTheFirstStartGetsTheArchiveAsAReadOnlyDiskAndTheBaseRecordsItsVersion() async throws {
            let m = try Mac()
            defer { m.remove() }
            m.base.want(xcode: true)
            #expect(await m.base.refresh())

            let setup = try #require(m.engine.boots.first)
            #expect(setup.spec.config?.readOnly == true)
            let held = try #require(setup.config).readDataToEndOfFile()
            #expect(held == m.xcode.bytes(), "the disk holds the archive and nothing else")
            #expect(try await m.state().xcode == ["26C62": "27.3 (27C47)"])
            #expect(m.steps.words == ["Downloading", "Installing", "Copying Xcode", "Setting up", "Baking", "none"])
            let base = try FileManager.default.contentsOfDirectory(atPath: m.store.appending(path: "base-26C62").path)
            #expect(!base.contains("xcode.tar"), "the archive goes once the base is sealed")
        }

        @Test func withXcodeOnAndNoXcodeOnTheMacTheBaseHoldsNone() async throws {
            let m = try Mac()
            defer { m.remove() }
            m.xcode.version = nil
            m.base.want(xcode: true)
            #expect(await m.base.refresh())
            #expect(try await m.state().xcode.isEmpty)
            #expect(m.xcode.archives == 0)
        }

        @Test func aNewerXcodeOrTurningItOffBuildsTheBaseAgain() async throws {
            let m = try Mac()
            defer { m.remove() }
            m.base.want(xcode: true)
            #expect(await m.base.refresh())
            #expect(await m.base.refresh())
            #expect(m.xcode.archives == 1, "the same Xcode builds nothing")

            m.xcode.version = "27.4 (27D10)"
            #expect(await m.base.refresh())
            #expect(try await m.state().xcode == ["26C62": "27.4 (27D10)"])
            #expect(m.files == ["base-26C62"])

            m.base.want(xcode: false)
            #expect(await m.base.refresh())
            #expect(try await m.state().xcode.isEmpty)
            #expect(m.xcode.archives == 2)
        }

        @Test func aChangedBakeScriptBuildsTheBaseAgain() async throws {
            let m = try Mac()
            defer { m.remove() }
            #expect(await m.base.refresh())
            let next = m.base(script: "a newer bake script")

            #expect(await next.refresh())
            #expect(await next.refresh())

            #expect(m.baker.asked.map(\.script) == ["the bake script", "a newer bake script"])
            #expect(try await m.state().bake == ["26C62": MacBase.digest("a newer bake script")])
            #expect(m.files == ["base-26C62"])
            #expect(m.source.downloads == 2)
            #expect(m.engine.installs.count == 2)
        }

        /// GitHub stops sending jobs to the runner in a base that is too old.
        @Test func aBaseOlderThanAMonthIsBuiltAgain() async throws {
            let m = try Mac()
            defer { m.remove() }
            #expect(await m.base.refresh())
            func age(days: Double) throws {
                let disk = m.store.appending(path: "base-26C62/disk.img").path
                try #require(FileManager.default.fileExists(atPath: disk))
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -days * 86400)], ofItemAtPath: disk)
            }
            try age(days: 29)
            #expect(await m.base.refresh())
            #expect(m.engine.installs.count == 1)

            try age(days: 31)
            #expect(await m.base.refresh())
            #expect(m.engine.installs.count == 2 && m.source.downloads == 2)
            #expect(await m.base.refresh())
            #expect(m.engine.installs.count == 2, "the new base is new")
        }

        @Test func aGuestsWordsReachTheLogWithoutControlSequences() async throws {
            let m = try Mac()
            defer { m.remove() }
            m.engine.cloneLine = "2.330.0\u{1b}]52;c;eA==\u{7}\u{1b}[2J\ncatflap-exit 0\n"
            m.baker.says = "bak\u{1b}[2Jing"
            m.probed.failures = ["FAIL local \u{1b}[2Jmacos/x open"]
            #expect(await !m.base.refresh())
            for line in ["macOS base: check: 2.330.0", "macOS base: baking", "FAIL local macos/x open"] {
                #expect(m.lines.text.contains(line))
            }
            #expect(!m.lines.text.contains("\u{1b}"))
        }

        @Test func aBaseWithNoBakeScriptDigestIsBuiltAgain() async throws {
            let m = try Mac()
            defer { m.remove() }
            try sealFakeBase(m.fixture)
            #expect(try await m.state().bake.isEmpty)

            #expect(await m.base.refresh())

            #expect(m.engine.installs == [FakeSource.bytes("26C62")])
            #expect(try await m.state().bake == ["26C62": MacBase.digest("the bake script")])
            #expect(await m.base.refresh())
            #expect(m.engine.installs.count == 1, "the rebuilt base is left alone")
        }

        @Test func aBaseTheHostSealedWithoutItsDigestIsBuiltOnlyOnce() async throws {
            let m = try Mac()
            defer { m.remove() }
            m.engine.dropsDigest = true

            #expect(await m.base.refresh())
            #expect(await m.base.refresh())

            #expect(try await m.state().bake.isEmpty)
            #expect(m.engine.installs.count == 1)
            #expect(m.source.downloads == 1)
            #expect(m.lines.text.contains("the VM host did not record the bake script"))
        }

        @Test(arguments: [false, true])
        func anXcodeWithABrokenSealOrAnArchiveThatDiffersFromItIsNotCopied(_ differs: Bool) async throws {
            let m = try Mac()
            defer { m.remove() }
            if differs { m.xcode.addsAFile = true } else { m.xcode.verifyFails = true }
            m.base.want(xcode: true)

            #expect(await !m.base.refresh())

            #expect(!m.engine.boots.contains { $0.spec.setup != nil }, "no first start")
            #expect(try await m.state().bases.isEmpty)
            #expect(m.xcode.archives == (differs ? 1 : 0))
            #expect(!m.files.contains { $0.hasPrefix("new-") })
        }

        @Test func theCatalogsNewestImageThisMacCanRunIsChosen() throws {
            func entry(_ build: String, _ version: String) -> String {
                """
                <key>\(build)</key><dict><key>Restore</key><dict>
                <key>BuildVersion</key><string>\(build)</string>
                <key>ProductVersion</key><string>\(version)</string>
                <key>FirmwareURL</key><string>https://updates.example/\(build).ipsw</string>
                </dict></dict>
                """
            }
            func catalog(_ entries: String) -> Data {
                Data(
                    """
                    <?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>
                    <key>MobileDeviceSoftwareVersionsByVersion</key><dict><key>1</key><dict>
                    <key>MobileDeviceSoftwareVersions</key><dict>
                    <key>VirtualMac2,1</key><dict>\(entries)</dict>
                    <key>Mac16,1</key><dict>\(entry("26Z99", "27.9"))</dict>
                    </dict></dict></dict></dict></plist>
                    """.utf8)
            }
            let all = catalog(entry("26C62", "27.3") + entry("26A5", "27.0") + entry("27A1", "28.0") + entry("26C100", "27.10"))

            #expect(try newestRestoreImage(all, hostMajor: 27).build == "26C100")
            #expect(try newestRestoreImage(all, hostMajor: 28).build == "27A1")
            #expect(throws: CatflapError.self) { try newestRestoreImage(all, hostMajor: 26) }
            #expect(throws: CatflapError.self) { try newestRestoreImage(Data("no".utf8), hostMajor: 27) }
        }
    }
}

/// A sealed macOS base in `fixture`'s store, as `MacStore` leaves one.
func sealFakeBase(_ fixture: Fixture, build: String = "26C62") throws {
    let base = MacFiles(folder: fixture.root.appending(path: "macos/base-\(build)"))
    try FileManager.default.createDirectory(at: base.folder, withIntermediateDirectories: true)
    for url in [base.disk, base.auxiliary, base.hardwareModel, base.machineIdentifier] { try Data("x".utf8).write(to: url) }
}
