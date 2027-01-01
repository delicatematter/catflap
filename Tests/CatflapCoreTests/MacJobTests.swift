import Foundation
import Testing
import Virtualization

@testable import CatflapCore
@testable import CatflapHost
@testable import CatflapShared

/// A dispatcher with one Linux runner and both macOS runners over a sealed
/// macOS base in the fake engine.
struct MacServed {
    let served: Served
    let mac: FakeMacEngine
    let linux = FakeScheduler()
    let macOS = FakeScheduler()
    let gpu = FakeScheduler()
    let slots = FreeSlots()

    /// `macStateFails`: the VM host cannot say what the base takes.
    /// `baseBytes`: what the base's disk holds.
    init(mac: FakeMacEngine = FakeMacEngine(), space: Space = Space(), macStateFails: Bool = false, baseBytes: Int = 0)
        throws
    {
        let fixture = try Fixture()
        try sealFakeBase(fixture)
        if baseBytes > 0 { try Data(count: baseBytes).write(to: fixture.root.appending(path: "macos/base-26C62/disk.img")) }
        self.mac = mac
        let engine = FakeEngine(hang: true)
        var supervisor = fixture.supervisor(engine, mac: mac)
        if macStateFails { supervisor.host = NoMacStateHost(supervisor.host) }
        served = try Served(
            engine: engine,
            schedulers: [linux, GuestScheduler(macOS, guest: .macOS), GuestScheduler(gpu, guest: .macOSGPU)],
            fixture: fixture, supervisor: supervisor, slots: slots, space: space)
    }

    var clones: [FakeMacEngine.Boot] { mac.boots }
    var clock: ManualClock { served.clock }

    /// Run folders left in the VM host's state folder, once the Linux base is
    /// built: a macOS job does not wait for that build, and its prep VM holds a
    /// run folder while it runs.
    func leftovers() async throws -> [String] {
        try await waitFor { served.logged.lines.contains("the base disk is ready") }
        return served.fixture.ourFiles()
    }

    func shutDown() async { await served.shutDown() }
}

extension VMSuites {
    @Suite struct MacJobTests {
        @Test func aMacOSJobBootsAClonePassesItsOfferAndLeavesNothingWhenItEnds() async throws {
            let m = try MacServed()
            m.macOS.givesResults = false
            m.macOS.add("1", config: Data("jit".utf8))
            try await waitFor { m.macOS.ending("1") != nil }

            #expect(m.macOS.ending("1") == .outcome(.exited(0)))
            let boot = try #require(m.clones.first)
            #expect(!boot.spec.graphics && boot.spec.setup == nil)
            #expect(boot.spec.cpus == 3 && boot.spec.memoryBytes == 5 << 30)
            let script = m.mac.config(0)
            #expect(script.contains("export 'CATFLAP_OFFER=\(Data("jit".utf8).base64EncodedString())'"))
            #expect(script.contains("exec '/usr/local/libexec/catflap-runner'"))
            #expect(!script.contains(Supervisor.gpuLine))
            #expect(m.served.jobBoots.isEmpty, "no Linux VM ran")
            #expect(try await m.leftovers().isEmpty)
            await m.shutDown()
        }

        /// A clone may write all of its disk that the base does not take.
        @Test func aMacOSJobNeedsRoomForTheBasesDiskLessTheBase() async throws {
            let space = Space()
            space.set(gib: Supervisor.diskFloorGiB + VMRequest.macDiskGiB - 1)
            let m = try MacServed(space: space)
            m.macOS.givesResults = false
            m.macOS.add("1")
            try await waitFor {
                m.served.logged.lines.contains("low on disk: 115.0 GiB free, 116.0 GiB needed: no new macOS job starts")
            }
            #expect(m.clones.isEmpty && m.macOS.asked == 0)
            #expect(m.slots.free(.macOS) == 0 && m.slots.free(.linux) == 2)

            space.set(gib: Supervisor.diskFloorGiB + VMRequest.macDiskGiB + 1)
            try await m.served.recheckDisk()
            try await waitFor { m.macOS.ending("1") != nil }
            #expect(m.macOS.ending("1") == .outcome(.exited(0)))
            await m.shutDown()
        }

        /// The blocks a clone shares with the base are on the Mac already.
        @Test func aMacOSJobCountsOnlyWhatItsCloneCanWritePastTheBase() async throws {
            let space = Space()
            // Short of a whole 96 GiB, enough once the base's 64 MiB are taken off.
            space.set(bytes: UInt64(Supervisor.diskFloorGiB + VMRequest.macDiskGiB) << 30 - (32 << 20))
            let m = try MacServed(space: space, baseBytes: 64 << 20)
            m.macOS.givesResults = false
            m.macOS.add("1")
            try await waitFor { m.macOS.ending("1") != nil }
            #expect(m.macOS.ending("1") == .outcome(.exited(0)))
            await m.shutDown()
        }

        @Test func withNoWordOnTheBaseAMacOSJobCountsItsWholeDisk() async throws {
            let space = Space()
            // As in the test above, which runs its job.
            space.set(bytes: UInt64(Supervisor.diskFloorGiB + VMRequest.macDiskGiB) << 30 - (32 << 20))
            let m = try MacServed(space: space, macStateFails: true, baseBytes: 64 << 20)
            m.macOS.add("1")
            try await waitFor { m.served.logged.lines.contains { $0.hasSuffix("no new macOS job starts") } }
            #expect(m.clones.isEmpty && m.macOS.asked == 0)
            #expect(await m.served.state().lowOnDisk)
            await m.shutDown()
        }

        @Test func aMacOSJobHeldForDiskLeavesALinuxJobRunning() async throws {
            let space = Space()
            space.set(gib: 100)
            let m = try MacServed(space: space)
            m.macOS.add("1")
            m.linux.add("2")
            try await waitFor { m.served.jobBoots.count == 1 }
            try await waitFor {
                m.served.logged.lines.contains("low on disk: 100.0 GiB free, 116.0 GiB needed: no new macOS job starts")
            }

            #expect(m.clones.isEmpty && m.macOS.asked == 0 && m.gpu.asked == 0)
            #expect(m.slots.lowOnDisk(.macOS) && m.slots.lowOnDisk(.macOSGPU) && !m.slots.lowOnDisk(.linux))
            #expect(m.slots.free(.macOS) == 0 && m.slots.free(.linux) == 1)
            #expect(await m.served.state().vms.count == 1)
            await m.shutDown()
        }

        /// Only the Linux init prints a system line, so a macOS job's own stays in its log.
        @Test func aMacOSJobsOwnSystemLineIsItsOutput() async throws {
            let f = try Fixture()
            defer { f.remove() }
            try sealFakeBase(f)
            let mac = FakeMacEngine()
            mac.cloneLine = "catflap-system fake\nhello\n\ncatflap-exit 0\n"
            let out = Collected(), said = Collected()
            let job = Job(
                guest: .macOS, image: "", command: ["x"], cpus: 2, memoryGiB: 1, diskGiB: 1, timeout: .seconds(30))
            let outcome = try await f.supervisor(FakeEngine(), mac: mac).run(
                job, bootLimit: { try await Task.sleep(for: .seconds(60)) },
                limit: { try await Task.sleep(for: .seconds(60)) }, lifetime: .seconds(120),
                system: { said.append(Data($0.utf8)) }, output: { out.append($0) })
            #expect(outcome == .exited(0))
            #expect(said.text.isEmpty)
            #expect(out.text == "catflap-system fake\nhello\n")
        }

        @Test func aGPUJobGetsTheGraphicsDeviceAndTheLineThatLogsTheGuestIn() async throws {
            let m = try MacServed()
            m.gpu.givesResults = false
            m.gpu.add("1")
            try await waitFor { m.gpu.ending("1") != nil }

            let boot = try #require(m.clones.first)
            #expect(boot.spec.graphics)
            #expect(m.mac.config(0).contains("\n\(Supervisor.gpuLine)\n"))
            await m.shutDown()
        }

        @Test func twoMacOSGuestsRunAtOnceOverBothRunnersAndAThirdWaitsWhileLinuxGoesOn() async throws {
            let mac = FakeMacEngine()
            mac.cloneHangs = true
            let m = try MacServed(mac: mac)
            m.macOS.add("1")
            m.gpu.add("2")
            try await waitFor { m.clones.count == 2 }
            m.macOS.add("3")
            try await Task.sleep(for: .milliseconds(300))
            #expect(m.clones.count == 2)

            m.linux.add("linux")
            try await waitFor { m.served.jobBoots.count == 1 }

            await m.served.dispatcher.stop(try #require(await m.served.state().vms.first { $0.job.text == "job 1" }?.id))
            try await waitFor { m.clones.count == 3 }
            await m.shutDown()
        }

        /// A base build takes its slot from the supervisor, as the build does.
        @Test func aDispatcherStartedAgainBesideABuildStartsOneMacOSJob() async throws {
            let fixture = try Fixture()
            try sealFakeBase(fixture)
            let mac = FakeMacEngine()
            mac.cloneHangs = true
            let engine = FakeEngine(hang: true)
            let supervisor = fixture.supervisor(engine, mac: mac)
            try await supervisor.macSlots.takeForBuild()
            let first = try Served(engine: engine, fixture: fixture, supervisor: supervisor)
            first.task.cancel()
            _ = await first.task.result

            let macOS = FakeScheduler(), gpu = FakeScheduler(), slots = FreeSlots()
            let second = try Served(
                engine: engine, schedulers: [GuestScheduler(macOS, guest: .macOS), GuestScheduler(gpu, guest: .macOSGPU)],
                fixture: fixture, supervisor: supervisor, slots: slots)
            try await waitFor { macOS.asked == 1 && gpu.asked == 1 }
            #expect(slots.free(.macOS) == 1 && slots.building(.macOS) && !slots.building(.linux))
            macOS.add("1")
            try await waitFor { mac.boots.count == 1 }
            gpu.add("2")
            try await waitForAsync { await second.state().queued.map(\.job.text) == ["job 2"] }
            #expect(mac.boots.count == 1)

            supervisor.macSlots.endBuild()
            try await waitFor { mac.boots.count == 2 }
            #expect(!slots.building(.macOS))
            await second.shutDown()
        }

        @Test func aPauseDoesNotHoldABuild() async throws {
            let m = try MacServed()
            await m.served.dispatcher.setPaused(true)
            let slots = m.served.supervisor.macSlots
            try await slots.takeForBuild()
            #expect(slots.building && slots.free == Dispatcher<ManualClock>.macVMs - 1)
            slots.endBuild()
            #expect(slots.free == Dispatcher<ManualClock>.macVMs)
            await m.shutDown()
        }

        @Test func aBuildGoesAheadOfAWaitingJobAndGivesItsSlotBack() async throws {
            let mac = FakeMacEngine()
            mac.cloneHangs = true
            let m = try MacServed(mac: mac)
            let slots = m.served.supervisor.macSlots
            try await waitFor { m.macOS.asked == 1 && m.gpu.asked == 1 }
            m.macOS.add("1")
            // Asked again while a slot was free, so job 3 is taken and waits for a slot.
            try await waitFor { m.clones.count == 1 && m.macOS.asked == 2 }
            m.gpu.add("2")
            try await waitFor { m.clones.count == 2 }
            let build = Task { try await slots.takeForBuild() }
            try await waitFor { slots.buildsWaiting == 1 }
            m.macOS.add("3")
            try await waitForAsync { await m.served.state().queued.map(\.job.text) == ["job 3"] }

            await m.served.dispatcher.stop(try #require(await m.served.state().vms.first { $0.job.text == "job 1" }?.id))
            try await build.value
            #expect(slots.building && m.clones.count == 2)
            #expect(await m.served.state().queued.map(\.job.text) == ["job 3"])

            slots.endBuild()
            try await waitFor { m.clones.count == 3 }
            await m.shutDown()
        }

        @Test func aBuildCancelledWhileItWaitsTakesNoSlot() async throws {
            let mac = FakeMacEngine()
            mac.cloneHangs = true
            let m = try MacServed(mac: mac)
            let slots = m.served.supervisor.macSlots
            m.macOS.add("1")
            m.gpu.add("2")
            try await waitFor { m.clones.count == 2 }
            let build = Task { try await slots.takeForBuild() }
            try await waitFor { slots.buildsWaiting == 1 }
            build.cancel()
            await #expect(throws: CancellationError.self) { try await build.value }
            #expect(slots.buildsWaiting == 0)

            await m.served.dispatcher.stop(try #require(await m.served.state().vms.first { $0.job.text == "job 1" }?.id))
            try await waitFor { slots.free == 1 }
            #expect(!slots.building)
            m.macOS.add("3")
            try await waitFor { m.clones.count == 3 }
            await m.shutDown()
        }

        /// A cancel and a freed slot racing for one waiting build resume it once, and no slot is lost.
        @Test func aCancelRacingAFreedSlotResumesAWaitingBuildOnce() async throws {
            let slots = MacSlots()
            #expect(slots.take() && slots.take())
            for _ in 0..<500 {
                let build = Task { try await slots.takeForBuild() }
                try await waitFor { slots.buildsWaiting == 1 }
                async let freed: Void = slots.give()
                build.cancel()
                await freed
                if (try? await build.value) != nil { slots.endBuild() }
                #expect(slots.free == 1 && !slots.building && slots.buildsWaiting == 0)
                #expect(slots.take())
            }
        }

        /// Stopping every VM, as Quit does, frees the slot a waiting build needs.
        @Test func aBuildWaitingWhenTheDispatcherStopsGetsItsSlot() async throws {
            let mac = FakeMacEngine()
            mac.cloneHangs = true
            let m = try MacServed(mac: mac)
            let slots = m.served.supervisor.macSlots
            m.macOS.add("1")
            m.gpu.add("2")
            try await waitFor { m.clones.count == 2 }
            let build = Task { try await slots.takeForBuild() }
            m.served.task.cancel()
            _ = await m.served.task.result
            try await build.value
            #expect(slots.building && slots.free == 1)
            slots.endBuild()
            m.served.fixture.remove()
        }

        /// What each scale set's capacity header counts as free.
        @Test func bothMacOSRunnersReadTheOneMacOSFreeCountAndAPauseReadsNone() async throws {
            let mac = FakeMacEngine()
            mac.cloneHangs = true
            let m = try MacServed(mac: mac)
            let all = Dispatcher<ManualClock>.macVMs, linux = m.slots.free(.linux)
            #expect(m.slots.free(.macOS) == all && m.slots.free(.macOSGPU) == all)
            m.macOS.add("1")
            try await waitFor { m.clones.count == 1 }
            #expect(m.slots.free(.macOS) == all - 1 && m.slots.free(.macOSGPU) == all - 1)
            #expect(m.slots.free(.linux) == linux)

            await m.served.dispatcher.setPaused(true)
            #expect(Guest.allCases.allSatisfy { m.slots.free($0) == 0 })
            await m.shutDown()
        }

        @Test func aMacOSJobOverItsTimeLimitIsStoppedAndItsCloneDeleted() async throws {
            let mac = FakeMacEngine()
            mac.cloneHangs = true
            let m = try MacServed(mac: mac)
            m.macOS.add("1")
            try await waitFor { m.clones.count == 1 && m.clock.sleeping >= 2 }
            m.macOS.markStarted("1")
            try await waitFor { m.clock.sleeping(due: Settings.defaultJobLimit) == 2 }
            m.clock.advance(by: .seconds(30 * 60))
            try await waitFor { m.macOS.ending("1") != nil }

            #expect(m.macOS.ending("1") == .outcome(.timedOut))
            #expect(try await m.leftovers().isEmpty)
            await m.shutDown()
        }

        @Test func aMacOSGuestThatNeverStartsItsRunnerIsStoppedAtTheStartLimit() async throws {
            let mac = FakeMacEngine()
            mac.cloneHangs = true
            let m = try MacServed(mac: mac)
            m.macOS.add("1")
            try await waitFor { m.clones.count == 1 && m.clock.sleeping >= 2 }
            m.clock.advance(by: .seconds(5 * 60))
            try await waitFor { m.macOS.ending("1") != nil }

            #expect(m.macOS.ending("1") == .outcome(.timedOut))
            #expect(try await m.leftovers().isEmpty)
            await m.shutDown()
        }

        @Test func withNoSealedBaseAMacOSJobFails() async throws {
            let fixture = try Fixture()
            let macOS = FakeScheduler()
            let engine = FakeEngine(hang: true)
            let s = try Served(
                engine: engine, schedulers: [GuestScheduler(macOS, guest: .macOS)], fixture: fixture,
                supervisor: fixture.supervisor(engine))
            macOS.add("1")
            try await waitFor { macOS.ending("1") != nil }
            #expect(macOS.ending("1") == .failed("no macOS base"))
            await s.shutDown()
        }

        @Test func aMacOSGuestHasItsDiskTheConfigDiskTheConsoleANetworkCardAndEntropyOnly() throws {
            let dir = FileManager.default.temporaryDirectory.appending(path: "catflap-test-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let files = MacFiles(folder: dir)
            let configURL = dir.appending(path: "config.img")
            for url in [files.disk, configURL] { try Data(count: 4096).write(to: url) }
            var pair: [Int32] = [0, 0]
            #expect(socketpair(AF_UNIX, SOCK_DGRAM, 0, &pair) == 0)
            defer { pair.forEach { close($0) } }
            let console = Pipe()

            for gpu in [false, true] {
                let spec = MacBootSpec(
                    files: files, config: Disk(url: configURL, readOnly: true), graphics: gpu, cpus: 4, memoryBytes: 8 << 30,
                    network: FileHandle(fileDescriptor: pair[0]), console: console.fileHandleForWriting)
                let config = VZVirtualMachineConfiguration()
                try VZMacEngine.devices(spec, into: config)

                let disks = config.storageDevices.compactMap {
                    ($0.attachment as? VZDiskImageStorageDeviceAttachment).map { ($0.url.lastPathComponent, $0.isReadOnly) }
                }
                #expect(disks.map(\.0) == ["disk.img", "config.img"] && disks.map(\.1) == [false, true])
                #expect(config.storageDevices.count == 2)
                #expect(config.serialPorts.count == 1 && config.consoleDevices.isEmpty)
                #expect(config.networkDevices.count == 1)
                #expect(config.networkDevices.first?.attachment is VZFileHandleNetworkDeviceAttachment)
                #expect(config.entropyDevices.count == 1)
                #expect(config.graphicsDevices.count == (gpu ? 1 : 0))
                #expect(config.directorySharingDevices.isEmpty)
                #expect(config.usbControllers.isEmpty)
                #expect(config.audioDevices.isEmpty)
                #expect(config.socketDevices.isEmpty)
                #expect(config.keyboards.isEmpty && config.pointingDevices.isEmpty)
                #expect(config.memoryBalloonDevices.isEmpty)
            }
        }
    }
}

/// `inner`, except that it cannot say which macOS bases it holds.
final class NoMacStateHost: VMHost, @unchecked Sendable {
    let inner: any VMHost
    init(_ inner: any VMHost) { self.inner = inner }

    func boot(_ id: UUID, _ request: VMRequest, network: FileHandle, console: FileHandle) async throws -> Booted {
        try await inner.boot(id, request, network: network, console: console)
    }
    func wait(_ id: UUID) async throws { try await inner.wait(id) }
    func requestStop(_ id: UUID) async throws -> Bool { try await inner.requestStop(id) }
    func finish(_ id: UUID, keepBase: Bool) async throws -> Bool { try await inner.finish(id, keepBase: keepBase) }
    func leftovers() async throws -> [String] { try await inner.leftovers() }
    func probe() async throws -> [CheckReport.Probe] { try await inner.probe() }
    func usage() async throws -> [UUID: VMUsage] { try await inner.usage() }
    func ping() async throws { try await inner.ping() }
    func abandon() { inner.abandon() }
    func macState() async throws -> MacState { throw CatflapError("no macOS state") }
    func freeDisk() async throws -> FreeDisk { try await inner.freeDisk() }
    func macReceive(build: String, size: Int64, from: FileHandle) async throws {
        try await inner.macReceive(build: build, size: size, from: from)
    }
    func macReceiveXcode(build: String, version: String, from: FileHandle) async throws {
        try await inner.macReceiveXcode(build: build, version: version, from: from)
    }
    func macAccept(build: String) async throws { try await inner.macAccept(build: build) }
    func macKeep(base: String?, image: String?) async throws { try await inner.macKeep(base: base, image: image) }
}
