import Darwin
import Foundation
import Testing
import os

@testable import CatflapCore
@testable import CatflapHost
@testable import CatflapShared

/// Plays a VM. Like Virtualization.framework it opens the disk files at boot.
/// A prep VM writes `baseBytes` into its disk and prints `prep` after `prepDelay`;
/// other VMs print `console`, then stop, or never stop if `hang` is set.
/// Records what each VM was booted with.
final class FakeEngine: Engine, @unchecked Sendable {
    struct Boot {
        var spec: BootSpec
        var mode: String
        var handles: [FileHandle]
        /// The config disk's bytes when the VM started, while it still had a name.
        var configAtStart: Data

        var diskSizes: [Int] { handles.map { Int((try? $0.seekToEnd()) ?? 0) } }
        /// What the disk at `index` holds now, read through the VM's own handle.
        func contents(_ index: Int) -> Data {
            var buf = [UInt8](repeating: 0, count: 64 * 1024)
            let n = pread(handles[index].fileDescriptor, &buf, buf.count, 0)
            return Data(buf.prefix(max(n, 0)))
        }
        /// The config disk's bytes, read here only to test what the Mac wrote.
        var config: String { String(decoding: contents(handles.count - 1), as: UTF8.self) }
        /// Allocates `share` of a job VM's scratch disk, as a job's writes do, without writing it.
        func fillScratch(_ share: Double) {
            let size = Double((try? handles[1].seekToEnd()) ?? 0)
            var store = fstore_t(
                fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE, fst_offset: 0,
                fst_length: off_t(size * share), fst_bytesalloc: 0)
            _ = fcntl(handles[1].fileDescriptor, F_PREALLOCATE, &store)
        }
    }

    let console: String
    let hang: Bool
    let fail: Bool
    /// Boots by number, from 0, that fail.
    let failBoots: Set<Int>
    let prep: String
    let prepDelay: Duration
    /// How many prep VMs fail before one succeeds.
    let prepFailures: Int
    /// A stop that never ends the VM: it returns only after 30 s.
    let stopHangs: Bool
    /// Only job VMs' stops hang, so a base can still be built.
    let jobStopHangs: Bool
    /// Job VMs boot only once this opens.
    let jobBootGate: Latch?
    /// Prep VMs end only once this opens.
    let prepGate: Latch?
    /// A job VM's guest ends its job when the config disk's last block marks a stop, as the init does.
    let answersStop: Bool
    /// What this engine's prep VMs write, so two engines' bases differ.
    let baseBytes: Data
    private let lock = NSLock()
    private var _boots: [Boot] = []
    private var _machines: [FakeMachine] = []
    var boots: [Boot] { lock.withLock { _boots } }
    var modes: [String] { boots.map(\.mode) }
    var machines: [FakeMachine] { lock.withLock { _machines } }

    init(
        console: String = "", hang: Bool = false, fail: Bool = false, failBoots: Set<Int> = [],
        prep: String = "catflap-exit 0\n", prepDelay: Duration = .zero, prepFailures: Int = 0, stopHangs: Bool = false,
        jobStopHangs: Bool = false, jobBootGate: Latch? = nil, prepGate: Latch? = nil, answersStop: Bool = false,
        baseBytes: Data = Data("base \(UUID().uuidString)".utf8)
    ) {
        self.baseBytes = baseBytes
        self.answersStop = answersStop
        self.jobBootGate = jobBootGate
        self.prepGate = prepGate
        self.jobStopHangs = jobStopHangs
        self.stopHangs = stopHangs
        self.prepFailures = prepFailures
        self.console = console
        self.hang = hang
        self.fail = fail
        self.failBoots = failBoots
        self.prep = prep
        self.prepDelay = prepDelay
    }

    func boot(_ spec: BootSpec) async throws -> any Machine {
        let mode = spec.commandLine.split(separator: " ").first { $0.hasPrefix("catflap.mode=") }
            .map { String($0.dropFirst("catflap.mode=".count)) } ?? ""
        let handles = try spec.disks.map {
            $0.readOnly ? try FileHandle(forReadingFrom: $0.url) : try FileHandle(forUpdating: $0.url)
        }
        let machine = FakeMachine(stopHangs: stopHangs || (jobStopHangs && mode != "prep"))
        var boot = Boot(spec: spec, mode: mode, handles: handles, configAtStart: Data())
        boot.configAtStart = boot.contents(handles.count - 1)
        let number = lock.withLock {
            _boots.append(boot)
            _machines.append(machine)
            return _boots.count - 1
        }
        if fail || failBoots.contains(number) { throw CatflapError("boot failed") }
        if mode == "prep" {
            try handles[0].write(contentsOf: baseBytes)
            let preps = lock.withLock { _boots.filter { $0.mode == "prep" }.count }
            let console = spec.console, delay = prepDelay, gate = prepGate
            let prep = preps <= prepFailures ? "catflap-exit 1\n" : prep
            Task {
                try? await Task.sleep(for: delay)
                await gate?.wait()
                try? console.write(contentsOf: Data(prep.utf8))
                machine.stopped.open()
            }
            return machine
        }
        if mode == "run", let jobBootGate { await jobBootGate.wait() }
        if mode == "run" && answersStop {
            let config = handles[handles.count - 1].fileDescriptor, console = spec.console
            Task {
                var mark = [UInt8](repeating: 0, count: 12)
                for _ in 0..<1500 {
                    try? await Task.sleep(for: .milliseconds(20))
                    let end = lseek(config, 0, SEEK_END)
                    guard pread(config, &mark, mark.count, end - 4096) == mark.count, mark == Array("catflap-stop".utf8)
                    else { continue }
                    try? console.write(contentsOf: Data("catflap-exit 143\n".utf8))
                    machine.stopped.open()
                    return
                }
            }
        }
        try? spec.console.write(contentsOf: Data(console.utf8))
        if !hang { machine.stopped.open() }
        return machine
    }

    /// Boot `number`'s guest exits with `code`, as a job that ended.
    func exit(_ number: Int, code: Int32 = 0) {
        let (boot, machine) = lock.withLock { (_boots[number], _machines[number]) }
        try? boot.spec.console.write(contentsOf: Data("catflap-exit \(code)\n".utf8))
        machine.stopped.open()
    }
}

final class FakeMachine: Machine, @unchecked Sendable {
    let stopped = Latch()
    private let lock = NSLock()
    private var _stopCalls = 0
    var stopCalls: Int { lock.withLock { _stopCalls } }
    let stopHangs: Bool
    private var _usage: (cpuTime: Duration, memoryBytes: UInt64)?
    private var _usageReads = 0
    /// What `usage` answers; nil, as when its process was not found.
    var counted: (cpuTime: Duration, memoryBytes: UInt64)? {
        get { lock.withLock { _usage } }
        set { lock.withLock { _usage = newValue } }
    }
    var usageReads: Int { lock.withLock { _usageReads } }
    init(stopHangs: Bool = false) { self.stopHangs = stopHangs }
    func wait() async { await stopped.wait() }
    func usage() -> (cpuTime: Duration, memoryBytes: UInt64)? {
        lock.withLock {
            _usageReads += 1
            return _usage
        }
    }
    func stop() async {
        lock.withLock { _stopCalls += 1 }
        if stopHangs { try? await Task.sleep(for: .seconds(30)) }
        stopped.open()
    }
}

final class Collected: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ d: Data) { lock.withLock { data.append(d) } }
    var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
}

/// A scratch state folder and a stand-in relay under the relay's name. Like
/// the relay it runs until stdin closes; with a number it sleeps that long.
/// It is compiled here because macOS kills renamed copies of system tools.
struct Fixture {
    let root: URL
    let state: URL
    let bases: URL
    let relay: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "catflap-test-\(UUID().uuidString)")
        state = root.appending(path: "state")
        bases = root.appending(path: "bases")
        let bin = root.appending(path: "bin")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        relay = bin.appending(path: "catflap-relay")
        let source = root.appending(path: "relay.c")
        try """
            #include <unistd.h>
            #include <stdlib.h>
            int main(int argc, char **argv) {
                char b[256];
                if (argc > 1 && argv[1][0] != '-') { sleep(atoi(argv[1])); return 0; }
                while (read(0, b, sizeof b) > 0) {}
                return 0;
            }
            """.write(to: source, atomically: true, encoding: .utf8)
        let cc = Process()
        cc.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        cc.arguments = ["-o", relay.path, source.path]
        try cc.run()
        cc.waitUntilExit()
        guard cc.terminationStatus == 0 else { throw CatflapError("cc failed") }
    }

    /// A supervisor whose VM host runs `engine` behind an XPC listener in this
    /// process, so every test crosses the messages and descriptors the app does.
    /// `now` is the VM host's clock.
    func supervisor(
        _ engine: any Engine, mac: FakeMacEngine = FakeMacEngine(),
        grace: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        now: @escaping @Sendable () -> Duration = Deadlines.uptime
    ) -> Supervisor {
        supervisor(XPCHost(host(engine, mac: mac, now: now)), grace: grace)
    }

    func supervisor(
        _ host: XPCHost, grace: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) -> Supervisor {
        var s = Supervisor(host: host.connection(), relay: relay, hostBundle: root, grace: grace)
        s.freeDisk = { Space.plenty }
        return s
    }

    /// The macOS store's restore images.
    var macImages: URL { root.appending(path: "images") }

    /// Its macOS store is `macos`, beside `bases`.
    func host(
        _ engine: any Engine, mac: FakeMacEngine = FakeMacEngine(), now: @escaping @Sendable () -> Duration = Deadlines.uptime
    ) -> VMHostCore {
        VMHostCore(
            engine: engine, kernel: URL(fileURLWithPath: "/kernel"), initrd: URL(fileURLWithPath: "/initrd"),
            stateDirectory: state, bases: BaseStore(directory: bases), macEngine: mac,
            ownProbes: { [CheckReport.Probe(kind: .host, target: "network", result: "denied")] }, now: now)
    }

    func baseFiles() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: bases.path)) ?? []).sorted() }

    func ourFiles() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: state.path)) ?? []).filter { $0.hasPrefix("catflap-") }
    }

    /// A sealed macOS base's folder is read-only and would stay.
    func remove() {
        let all = FileManager.default.enumerator(atPath: root.path)
        while let path = all?.nextObject() as? String {
            guard all?.fileAttributes?[.type] as? FileAttributeType == .typeDirectory else { continue }
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appending(path: path).path)
        }
        try? FileManager.default.removeItem(at: root)
    }
}

func job(timeout: Duration = .seconds(30), environment: [String: String] = [:]) -> Job {
    Job(
        image: "alpine:3", command: ["sh", "-c", "echo 'hi there'"], environment: environment, cpus: 2, memoryGiB: 1,
        diskGiB: 3, timeout: timeout)
}

/// Every suite that boots VMs, one test at a time: leftovers count this
/// process's relays, so a test running beside another would see its relays.
@Suite(.serialized) struct VMSuites {}

extension VMSuites {
    @Suite struct SupervisorTests {
        @Test func runReturnsTheGuestsExitCodeAndStreamsItsOutput() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let engine = FakeEngine(console: "building\r\nhello\r\n\r\ncatflap-exit 7\r\n")
            let out = Collected()

            let outcome = try await f.supervisor(engine).run(job()) { out.append($0) }

            #expect(outcome == .exited(7))
            #expect(out.text == "building\nhello\n")
            let spec = try #require(engine.boots.last?.spec)
            #expect(spec.cpus == 2)
            #expect(spec.memoryBytes == 1 << 30)
            #expect(spec.commandLine.hasSuffix("catflap.mode=run"))
        }

        @Test func aJobsSystemLineGoesToItsCallerAndNotToItsOutput() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let engine = FakeEngine(console: "catflap-system Debian GNU/Linux 12\nhello\n\ncatflap-exit 0\n")
            let out = Collected(), said = Collected()
            let outcome = try await f.supervisor(engine).run(
                job(), bootLimit: { try await Task.sleep(for: .seconds(60)) },
                limit: { try await Task.sleep(for: .seconds(60)) }, lifetime: .seconds(120),
                system: { said.append(Data($0.utf8)) }, output: { out.append($0) })
            #expect(outcome == .exited(0))
            #expect(said.text == "Debian GNU/Linux 12")
            #expect(out.text == "hello\n")
        }

        @Test func theFirstRunOfAnImagePreparesItsBaseAndTheSecondDoesNot() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let engine = FakeEngine(console: "\ncatflap-exit 0\n")
            let s = f.supervisor(engine)
            _ = try await s.run(job()) { _ in }
            _ = try await s.run(job()) { _ in }
            #expect(engine.modes == ["prep", "run", "run"])
            #expect(f.baseFiles().count == 1)

            let prep = engine.boots[0]
            #expect(prep.spec.disks.map(\.readOnly) == [false, true])
            #expect(prep.diskSizes[0] == VMRequest.prepDiskGiB << 30)
            #expect(prep.config.contains("image='alpine:3'"))
        }

        @Test func aJobVMGetsTheBaseReadOnlyAFreshScratchAndTheConfig() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let engine = FakeEngine(hang: true)
            let run = Task { try await f.supervisor(engine).run(job()) { _ in } }
            try await waitFor { engine.modes == ["prep", "run"] }
            let boot = engine.boots[1]
            let disks = boot.spec.disks
            #expect(disks.map(\.readOnly) == [true, false, true])
            #expect(disks[0].url.deletingLastPathComponent().lastPathComponent == "bases")
            #expect(boot.diskSizes[1] == 3 << 30)
            // The scratch and config disks are gone from the Mac once the VM has them; the base stays.
            try await waitFor { !FileManager.default.fileExists(atPath: disks[1].url.path) }
            #expect(!FileManager.default.fileExists(atPath: disks[2].url.path))
            #expect(FileManager.default.fileExists(atPath: disks[0].url.path))
            run.cancel()
            _ = try? await run.value
        }

        @Test func theConfigDiskCarriesALongCommandAndEnvironmentAndNothingElseDoes() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let secret = "s3cret-" + String(repeating: "x", count: 20_000)
            let engine = FakeEngine(console: "catflap-exit 0\n")
            var j = job(environment: ["TOKEN": secret])
            j.command = ["printf", "%s", String(repeating: "a", count: 5_000)]
            _ = try await f.supervisor(engine).run(j) { _ in }

            let boot = try #require(engine.boots.last)
            let lines = boot.config.split(separator: "\n", maxSplits: 2, omittingEmptySubsequences: false)
            #expect(lines[0] == "catflap-config")
            let payload = String(lines[2].prefix(Int(lines[1]) ?? 0))
            #expect(payload == "export 'TOKEN=\(secret)'\nexec 'printf' '%s' '\(String(repeating: "a", count: 5_000))'\n")
            #expect(!boot.spec.commandLine.contains("s3cret"))
            // While the file still had a name it held only zeros.
            #expect(!boot.configAtStart.isEmpty && boot.configAtStart.allSatisfy { $0 == 0 })
        }

        @Test func onlyAPlainImageReferenceStartsAVM() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let engine = FakeEngine(console: "catflap-exit 0\n")
            let s = f.supervisor(engine)
            for bad in ["", "-oops", "a b", "alpine;sh", "red\u{1b}[31m", "é", String(repeating: "a", count: 513)] {
                var j = job()
                j.image = bad
                do {
                    _ = try await s.run(j) { _ in }
                    Issue.record("accepted \(bad.debugDescription)")
                } catch {
                    #expect(!"\(error)".contains("\u{1b}"), "the reference reached the message")
                }
            }
            #expect(engine.boots.isEmpty)
            for good in ["ghcr.io/o/r:1.2@sha256:ab12", "localhost:5000/a_b+c-d", String(repeating: "a", count: 512)] {
                var j = job()
                j.image = good
                #expect(try await s.run(j) { _ in } == .exited(0))
            }
        }

        @Test func aSignalWhileWaitingForTheStoreEndsTheRunAndStartsNoVM() async throws {
            let f = try Fixture()
            defer { f.remove() }
            try FileManager.default.createDirectory(at: f.bases, withIntermediateDirectories: true)
            let held = open(f.bases.path, O_RDONLY)
            #expect(flock(held, LOCK_EX) == 0)
            let engine = FakeEngine(console: "catflap-exit 0\n")
            let s = f.supervisor(engine)
            let run = Task { try await s.run(job()) { _ in } }
            // Freed later, so a wait that ignores the signal shows up as slow, not as a hang.
            let release = Task {
                try? await Task.sleep(for: .seconds(2))
                close(held)
            }
            try await Task.sleep(for: .milliseconds(300))
            let clock = ContinuousClock()
            let cancelled = clock.now
            run.cancel()
            await #expect(throws: CancellationError.self) { try await run.value }
            #expect(clock.now - cancelled < .seconds(1))
            await release.value
            try await Task.sleep(for: .milliseconds(200))
            #expect(engine.boots.isEmpty)
            #expect(f.ourFiles().isEmpty)
        }

        @Test func aRunningVMKeepsReadingABaseThatIsReplaced() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let first = FakeEngine(hang: true)
            let run = Task { try await f.supervisor(first).run(job()) { _ in } }
            try await waitFor { first.modes == ["prep", "run"] }
            let base = f.bases.appending(path: try #require(f.baseFiles().first))
            let old = Date().addingTimeInterval(-BaseStore.maxAge - 60)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: base.path)

            let second = FakeEngine(console: "catflap-exit 0\n", prep: "catflap-exit 0\n")
            _ = try await f.supervisor(second).run(job()) { _ in }
            #expect(second.modes == ["prep", "run"])
            #expect(first.boots[1].contents(0).starts(with: first.baseBytes))
            run.cancel()
            _ = try? await run.value
        }

        @Test func storingABaseKeepsAtMostEight() async throws {
            let f = try Fixture()
            defer { f.remove() }
            try FileManager.default.createDirectory(at: f.bases, withIntermediateDirectories: true)
            for i in 0..<BaseStore.maxCount {
                let url = f.bases.appending(path: "old\(i).img")
                FileManager.default.createFile(atPath: url.path, contents: Data([1]))
                let age = Date().addingTimeInterval(-Double(60 * (i + 1)))
                try FileManager.default.setAttributes([.modificationDate: age], ofItemAtPath: url.path)
            }
            _ = try await f.supervisor(FakeEngine(console: "catflap-exit 0\n")).run(job()) { _ in }
            let names = f.baseFiles()
            #expect(names.count == BaseStore.maxCount)
            #expect(!names.contains("old\(BaseStore.maxCount - 1).img"), "the oldest goes")
            #expect(names.contains("old0.img"))
        }

        @Test func aBadVariableNameIsRefused() async throws {
            let f = try Fixture()
            defer { f.remove() }
            await #expect(throws: CatflapError.self) {
                try await f.supervisor(FakeEngine()).run(job(environment: ["A B": "x"])) { _ in }
            }
        }

        @Test func aFailedPrepLeavesNoBaseAndTheNextRunPreparesAgain() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let failing = FakeEngine(prep: "pull failed\ncatflap-exit 125\n")
            let s = f.supervisor(failing)
            let error = await #expect(throws: CatflapError.self) { try await s.run(job()) { _ in } }
            #expect("\(error.map { "\($0)" } ?? "")".contains("preparing alpine:3 failed: exit code 125"))
            #expect(failing.modes == ["prep"])
            #expect(f.baseFiles().isEmpty)
            #expect(f.ourFiles().isEmpty)

            let working = FakeEngine(console: "catflap-exit 0\n")
            _ = try await f.supervisor(working).run(job()) { _ in }
            #expect(working.modes == ["prep", "run"])
        }

        @Test func aCheckWhoseRelayEndedIsAnErrorNotADeadNetwork() async throws {
            let f = try Fixture()
            defer { f.remove() }
            var s = f.supervisor(FakeEngine(console: "probe public github.com:443 timeout\ncatflap-exit 0\n"))
            #expect(try await s.check().outcome == .exited(0))
            s.relay = URL(fileURLWithPath: "/usr/bin/true")
            await #expect(throws: CatflapError.self) { _ = try await s.check() }
        }

        @Test func aBaseOlderThanADayIsRebuiltAndPruned() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let engine = FakeEngine(console: "catflap-exit 0\n")
            let s = f.supervisor(engine)
            _ = try await s.run(job()) { _ in }
            let base = f.bases.appending(path: try #require(f.baseFiles().first))
            let old = Date().addingTimeInterval(-BaseStore.maxAge - 60)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: base.path)

            _ = try await s.run(job()) { _ in }
            #expect(engine.modes == ["prep", "run", "prep", "run"])

            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: base.path)
            f.host(engine).sweep()
            #expect(f.baseFiles().isEmpty)
        }

        @Test func twoRunsOfOneImageBuildItsBaseOnce() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let gate = Latch()
            let engine = FakeEngine(console: "catflap-exit 0\n", prepGate: gate)
            let s = f.supervisor(engine)
            async let a = s.run(job()) { _ in }
            try await waitFor { engine.modes.contains("prep") }
            async let b = s.run(job()) { _ in }
            // b asks while the base is built; a slow Mac only delays its ask, and the count still holds.
            try await Task.sleep(for: .milliseconds(300))
            gate.open()
            _ = try await (a, b)
            #expect(engine.modes.filter { $0 == "prep" }.count == 1)
            #expect(engine.modes.count == 3)
        }

        @Test func nothingIsLeftAfterARun() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let s = f.supervisor(FakeEngine(console: "catflap-exit 0\n"))
            _ = try await s.run(job()) { _ in }
            #expect(f.ourFiles().isEmpty)
            #expect(try await s.leftovers().isEmpty)
        }

        @Test func leftoversNameARelayOfThisBundleAndNotAnotherCopysOfTheSameName() async throws {
            let ours = try Fixture(), theirs = try Fixture()
            defer {
                ours.remove()
                theirs.remove()
            }
            let relay = try Relay(executable: theirs.relay)
            defer { relay.stop() }
            #expect(try await ours.supervisor(FakeEngine()).leftovers().isEmpty, "another copy's relay")
            #expect(try await theirs.supervisor(FakeEngine()).leftovers() == ["catflap-relay pid \(relay.pid)"])
        }

        @Test func aRunningJobsRelayIsNotALeftover() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let engine = FakeEngine(hang: true)
            let s = f.supervisor(engine)
            let run = Task { try await s.run(job()) { _ in } }
            // The job VM, not the prep VM before it: between the two no relay runs.
            try await waitFor { engine.machines.count == 2 }
            #expect(relayProcesses(running: f.relay)?.count == 1, "the relay is listed")
            #expect(try await s.leftovers().isEmpty)
            run.cancel()
            _ = await run.result
        }

        @Test func relaysThatCannotBeListedFailTheCheck() async throws {
            let f = try Fixture()
            defer { f.remove() }
            var s = f.supervisor(FakeEngine())
            s.listRelays = { nil }
            let leftovers = try await s.leftovers()
            #expect(leftovers == ["relays unlisted"], "never none")
            var report = CheckReport.fake(passing: true)
            report.leftovers = leftovers
            #expect(!report.passed)
            #expect(report.failingLines.contains("leftover relays unlisted"))
        }

        @Test func theTimeLimitDestroysTheVM() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let engine = FakeEngine(console: "still going\n", hang: true)
            let s = f.supervisor(engine)

            let outcome = try await s.run(job(timeout: .milliseconds(200))) { _ in }

            #expect(outcome == .timedOut)
            #expect(engine.machines.last?.stopCalls ?? 0 >= 1)
            #expect(f.ourFiles().isEmpty)
            #expect(try await s.leftovers().isEmpty)
        }

        @Test func cancellingARunStopsTheVMAndLeavesNothing() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let engine = FakeEngine(console: "working\n", hang: true)
            let s = f.supervisor(engine)
            let run = Task { try await s.run(job()) { _ in } }
            try await waitFor { engine.machines.count == 2 }
            run.cancel()

            await #expect(throws: CancellationError.self) { try await run.value }
            #expect(engine.machines.last?.stopCalls ?? 0 >= 1)
            #expect(f.ourFiles().isEmpty)
            #expect(try await s.leftovers().isEmpty)
        }

        /// A runner given TERM ends its job on GitHub; one powered off leaves it in progress.
        @Test func aStoppedRunAsksTheGuestToEndItsJobAndTheVMEndsByItself() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let engine = FakeEngine(hang: true, answersStop: true)
            var s = f.supervisor(engine)
            s.stopGrace = .seconds(30)
            let run = Task { try await s.run(job()) { _ in } }
            try await waitFor { engine.machines.count == 2 }
            let clock = ContinuousClock(), asked = clock.now
            run.cancel()
            await #expect(throws: CancellationError.self) { try await run.value }
            #expect(clock.now - asked < .seconds(10), "it ended before the wait was over")
            #expect(f.ourFiles().isEmpty)
        }

        @Test func aGuestThatIgnoresTheAskIsStoppedOnceTheWaitIsOver() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let engine = FakeEngine(hang: true)
            var s = f.supervisor(engine)
            s.stopGrace = .seconds(1)
            let run = Task { try await s.run(job()) { _ in } }
            try await waitFor { engine.machines.count == 2 }
            let clock = ContinuousClock(), asked = clock.now
            run.cancel()
            await #expect(throws: CancellationError.self) { try await run.value }
            #expect(clock.now - asked >= .seconds(1))
            #expect(engine.machines.last?.stopCalls ?? 0 >= 1)
            #expect(f.ourFiles().isEmpty)
        }

        @Test func aVMThatStopsWithoutAnExitLineHasNoExitCode() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let outcome = try await f.supervisor(FakeEngine(console: "kernel panic")).run(job()) { _ in }
            #expect(outcome == .noExitCode)
        }

        @Test func aFailedBootLeavesNothing() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let s = f.supervisor(FakeEngine(fail: true))
            await #expect(throws: CatflapError.self) { try await s.run(job()) { _ in } }
            #expect(f.ourFiles().isEmpty)
            #expect(try await s.leftovers().isEmpty)
        }

        @Test func aStartRemovesWhatACrashLeftButNotALiveRunAndTheCheckNamesAnOrphanedRelay() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let stale = f.state.appending(path: "catflap-crashed")
            let live = f.state.appending(path: "catflap-live")
            try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: false)
            try FileManager.default.createDirectory(at: live, withIntermediateDirectories: false)
            FileManager.default.createFile(atPath: stale.appending(path: "disk.img").path, contents: Data([1]))
            let held = open(live.path, O_RDONLY)
            #expect(flock(held, LOCK_EX) == 0)
            defer { close(held) }

            // An orphaned relay: started from a shell that exits at once.
            let sh = Process()
            sh.executableURL = URL(fileURLWithPath: "/bin/sh")
            sh.arguments = ["-c", "'\(f.relay.path)' 60 </dev/null >/dev/null 2>&1 &"]
            try sh.run()
            sh.waitUntilExit()
            try await waitFor { relayProcesses(running: f.relay)?.contains { $0.parent == 1 } == true }
            let orphan = try #require(relayProcesses(running: f.relay)?.first { $0.parent == 1 })
            defer { kill(orphan.pid, SIGKILL) }

            f.host(FakeEngine()).sweep()

            #expect(f.ourFiles() == ["catflap-live"])
            #expect(try await f.supervisor(FakeEngine()).leftovers() == ["catflap-relay pid \(orphan.pid)"])
        }
    }
}

extension VMSuites {
    @Suite struct GuardTests {
        @Test func aCheckedRunStartsNoJobUnlessTheCheckPassed() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let engine = FakeEngine(console: "\ncatflap-exit 0\n")
            let s = f.supervisor(engine)
            await #expect(throws: CheckFailed.self) {
                _ = try await s.runChecked(job(), check: { .fake(passing: false) }) { _ in }
            }
            #expect(engine.boots.isEmpty)
            #expect(try await s.runChecked(job(), check: { .fake(passing: true) }) { _ in } == .exited(0))
        }

        @Test func everyRunningVMStopsWhenTheMacsDiskIsAlmostFull() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let engine = FakeEngine(hang: true), space = Space()
            var s = f.supervisor(engine)
            s.freeNow = { try await space.read().now }
            s.diskWatch = .milliseconds(20)
            let supervisor = s
            let runs = (0..<2).map { _ in Task { try await supervisor.run(job()) { _ in } } }
            try await waitFor { engine.modes.filter { $0 == "run" }.count == 2 }
            // Under the floor for a new job, and read as unknown: both run on.
            space.set(gib: Supervisor.diskStopGiB)
            try await Task.sleep(for: .milliseconds(200))
            space.set(bytes: nil)
            try await Task.sleep(for: .milliseconds(200))
            #expect(engine.boots.indices.filter { engine.modes[$0] == "run" }.allSatisfy { engine.machines[$0].stopCalls == 0 })

            space.set(FreeDisk(now: UInt64(Supervisor.diskStopGiB) << 30 - 1, purging: .max))
            for run in runs { await #expect(throws: DiskAlmostFull.self) { _ = try await run.value } }
            #expect(f.ourFiles().isEmpty)
        }

        /// A full disk makes every read slow, just when the VMs must not be lost for it.
        @Test func aFreeDiskReadThatHangsLosesNoHostAndHoldsNoVM() async throws {
            let f = try Fixture()
            defer { f.remove() }
            // Its waits answer at once, so within a second only an ask for the free disk could lose it.
            let host = StuckHost(stuck: [.freeDisk]), space = Space()
            var s = Supervisor(
                host: host, relay: f.relay, hostBundle: f.root, grace: { _ in try await Task.sleep(for: .seconds(1)) })
            space.close()
            defer { space.open() }
            s.freeNow = { try await space.read().now }
            s.diskWatch = .milliseconds(20)
            let supervisor = s
            let run = Task { try await supervisor.run(job()) { _ in } }
            try await waitFor { host.boots == 1 }
            try await Task.sleep(for: .seconds(2))
            #expect(host.finishes == 0 && !supervisor.loss.isLost)
            run.cancel()
            await #expect(throws: CancellationError.self) { _ = try await run.value }
            #expect(!supervisor.loss.isLost)
        }

        @Test func theAppReadsItsOwnVolumesFreeSpace() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let read = try await f.supervisor(FakeEngine()).freeNow()
            let values = try URL(filePath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityKey])
            let free = Double(try #require(values.volumeAvailableCapacity))
            #expect(abs(Double(read) - free) < 5e9)
            #expect(throws: CatflapError.self) { try freeBytes(at: "/no/such/folder") }
        }

        @Test func aBaseDiskThatReadsAsAnotherFormatIsNotKept() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let engine = FakeEngine(console: "\ncatflap-exit 0\n", baseBytes: Data("shdw and more".utf8))
            await #expect(throws: CatflapError.self) { _ = try await f.supervisor(engine).run(job()) { _ in } }
            #expect(engine.modes == ["prep"])
            #expect(f.baseFiles().isEmpty)
        }
    }
}

func waitFor(_ condition: () -> Bool) async throws {
    for _ in 0..<150 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(100))
    }
    Issue.record("condition not met in 15s")
}

/// The Mac's free disk as a test sets it: plenty until it says.
final class Space: Sendable {
    static let plenty = FreeDisk(now: .max, purging: .max)
    /// Nil: the volume cannot be read.
    private let free = OSAllocatedUnfairLock<FreeDisk?>(initialState: Space.plenty)
    /// A read waits for it when set.
    private let gate = OSAllocatedUnfairLock<Latch?>(initialState: nil)

    func read() async throws -> FreeDisk {
        if let gate = gate.withLock({ $0 }) { await gate.wait() }
        guard let f = free.withLock({ $0 }) else { throw CatflapError("no such volume") }
        return f
    }
    func set(gib: Int) { set(bytes: UInt64(gib) << 30) }
    /// Free now and counting what macOS can purge, alike.
    func set(bytes: UInt64?) { free.withLock { $0 = bytes.map { FreeDisk(now: $0, purging: $0) } } }
    func set(_ f: FreeDisk) { free.withLock { $0 = f } }
    /// Reads wait until `open`.
    func close() { gate.withLock { $0 = Latch() } }
    func open() { gate.withLock { g in g?.open(); g = nil } }
}
