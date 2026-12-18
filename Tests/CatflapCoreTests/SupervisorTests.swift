import Darwin
import Foundation
import Testing

@testable import CatflapCore

/// Plays a VM: writes `console` to the console, then stops, or never stops if
/// `hang` is set. Records what it was booted with.
final class FakeEngine: Engine, @unchecked Sendable {
    let console: String
    let hang: Bool
    let fail: Bool
    private let lock = NSLock()
    private var _specs: [BootSpec] = []
    private var _diskSizes: [Int] = []
    private var _machines: [FakeMachine] = []
    var specs: [BootSpec] { lock.withLock { _specs } }
    var diskSizes: [Int] { lock.withLock { _diskSizes } }
    var machines: [FakeMachine] { lock.withLock { _machines } }

    init(console: String = "", hang: Bool = false, fail: Bool = false) {
        self.console = console
        self.hang = hang
        self.fail = fail
    }

    func boot(_ spec: BootSpec) async throws -> any Machine {
        let size = spec.disk.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize } ?? -1
        let machine = FakeMachine()
        lock.withLock {
            _specs.append(spec)
            _diskSizes.append(size)
            _machines.append(machine)
        }
        if fail { throw CatflapError("boot failed") }
        spec.console.write(Data(console.utf8))
        if !hang { machine.stopped.open() }
        return machine
    }
}

final class FakeMachine: Machine, @unchecked Sendable {
    let stopped = Latch()
    private let lock = NSLock()
    private var _stopCalls = 0
    var stopCalls: Int { lock.withLock { _stopCalls } }
    func wait() async { await stopped.wait() }
    func stop() async {
        lock.withLock { _stopCalls += 1 }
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
/// the relay it runs until stdin closes; with an argument it sleeps that long.
/// It is compiled here because macOS kills renamed copies of system tools.
struct Fixture {
    let root: URL
    let state: URL
    let relay: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "catflap-test-\(UUID().uuidString)")
        state = root.appending(path: "state")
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
                if (argc > 1) { sleep(atoi(argv[1])); return 0; }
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

    func supervisor(_ engine: any Engine) -> Supervisor {
        Supervisor(
            engine: engine, kernel: URL(fileURLWithPath: "/kernel"), initrd: URL(fileURLWithPath: "/initrd"),
            relay: relay, stateDirectory: state)
    }

    func ourFiles() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: state.path)) ?? []).filter { $0.hasPrefix("catflap-") }
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

func job(timeout: Duration = .seconds(30)) -> Job {
    Job(image: "alpine:3", command: ["sh", "-c", "echo 'hi there'"], cpus: 2, memoryGiB: 1, diskGiB: 3, timeout: timeout)
}

@Suite(.serialized) struct SupervisorTests {
    @Test func runReturnsTheGuestsExitCodeAndStreamsItsOutput() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let engine = FakeEngine(console: "building\r\nhello\r\ncatflap-exit 7\r\n")
        let out = Collected()

        let outcome = try await f.supervisor(engine).run(job()) { out.append($0) }

        #expect(outcome == .exited(7))
        #expect(out.text == "building\nhello\n")
        let spec = try #require(engine.specs.first)
        #expect(spec.cpus == 2)
        #expect(spec.memoryBytes == 1 << 30)
        #expect(engine.diskSizes == [3 << 30])
        #expect(spec.commandLine.contains("catflap.mode=run"))
        #expect(spec.commandLine.contains("catflap.image=alpine:3"))
        let encoded = try #require(spec.commandLine.split(separator: " ").first { $0.hasPrefix("catflap.cmd=") })
        let command = try #require(Data(base64Encoded: String(encoded.dropFirst("catflap.cmd=".count))))
        #expect(String(decoding: command, as: UTF8.self) == "'sh' '-c' 'echo '\\''hi there'\\'''")
    }

    @Test func nothingIsLeftAfterARun() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let s = f.supervisor(FakeEngine(console: "catflap-exit 0\n"))
        _ = try await s.run(job()) { _ in }
        #expect(f.ourFiles().isEmpty)
        #expect(s.leftovers().isEmpty)
    }

    @Test func theTimeLimitDestroysTheVM() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let engine = FakeEngine(console: "still going\n", hang: true)
        let s = f.supervisor(engine)

        let outcome = try await s.run(job(timeout: .milliseconds(200))) { _ in }

        #expect(outcome == .timedOut)
        #expect(engine.machines.first?.stopCalls ?? 0 >= 1)
        #expect(f.ourFiles().isEmpty)
        #expect(s.leftovers().isEmpty)
    }

    @Test func cancellingARunStopsTheVMAndLeavesNothing() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let engine = FakeEngine(console: "working\n", hang: true)
        let s = f.supervisor(engine)
        let run = Task { try await s.run(job()) { _ in } }
        try await waitFor { engine.machines.count == 1 }
        run.cancel()

        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(engine.machines.first?.stopCalls ?? 0 >= 1)
        #expect(f.ourFiles().isEmpty)
        #expect(s.leftovers().isEmpty)
    }

    @Test func theDiskIsUnlinkedOnceTheVMIsRunning() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let engine = FakeEngine(hang: true)
        let s = f.supervisor(engine)
        let run = Task { try await s.run(job()) { _ in } }
        try await waitFor { engine.machines.count == 1 }
        let disk = try #require(engine.specs.first?.disk)
        try await waitFor { !FileManager.default.fileExists(atPath: disk.path) }
        run.cancel()
        _ = try? await run.value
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
        #expect(s.leftovers().isEmpty)
    }

    @Test func aStartRemovesWhatACrashLeftButNotALiveRun() async throws {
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
        try await waitFor { relayProcesses().contains { $0.parent == 1 } }

        f.supervisor(FakeEngine()).sweep()

        #expect(f.ourFiles() == ["catflap-live"])
        try await waitFor { !relayProcesses().contains { $0.parent == 1 } }
    }
}

func waitFor(_ condition: () -> Bool) async throws {
    for _ in 0..<50 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(100))
    }
    Issue.record("condition not met in 5s")
}
