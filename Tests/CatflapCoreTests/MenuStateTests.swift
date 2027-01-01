import Foundation
import Testing

@testable import CatflapCore
@testable import CatflapHost
@testable import CatflapShared

extension VMSuites {
    /// What the menu says about the schedulers' connections and about jobs
    /// before their VM runs, and what a save leaves alone.
    @MainActor @Suite struct MenuStateTests {
        /// A bar with a token, past its check.
        func started(_ b: Bar) async throws {
            try b.token.set(Data(fakeToken.utf8))
            b.checks.add(.fake(passing: true))
            b.bar.start()
            // Not a count of one: with macOS on, a quick base adds its runner before the first look.
            try await until { !b.made.isEmpty }
        }

        @Test func anEntryAndATokenReadConnectingUntilTheSessionOpensThenWaitingForJobs() async throws {
            let b = try Bar(connects: false)
            try await started(b)
            try await until { b.scheduler.runs == 1 }
            #expect(b.model().word == .connecting)
            #expect(b.model().word.rawValue == "Connecting" && b.model().problem == nil && b.model().glyph == .flap)

            b.scheduler.report(.connected)
            try await until { b.model().word == .waiting }
            #expect(b.model().word.rawValue == "Waiting for jobs" && b.model().glyph == .flap)
            await b.shutDown()
        }

        @Test func aRefusedRegistrationReadsConnectingWithTheProblemUntilTheSessionOpens() async throws {
            let b = try Bar(connects: false)
            try await started(b)
            try await until { b.scheduler.runs == 1 }
            b.scheduler.report(.notConnected("example-org: HTTP 403"))
            try await until { b.model().problem != nil }
            #expect(b.model().word == .connecting && b.model().problem == "example-org: HTTP 403")

            b.scheduler.report(.connected)
            try await until { b.model().word == .waiting }
            #expect(b.model().problem == nil)
            await b.shutDown()
        }

        @Test func oneOfTwoSchedulersFailingReadsConnectingAndNamesIt() async throws {
            let b = try Bar(connects: false)
            try await started(b)
            var form = SettingsForm(b.bar.settings)
            form.github.append(.init(organization: "other-org", name: "dogs"))
            try await b.bar.save(form)
            try await until { b.made.count == 2 && b.made.allSatisfy { $0.runs == 1 } }
            b.made[0].report(.connected)
            b.made[1].report(.notConnected("other-org: HTTP 403"))
            try await until { b.model().problem != nil }
            #expect(b.model().word == .connecting && b.model().problem == "other-org: HTTP 403")

            b.made[0].report(.notConnected("example: no answer"))
            try await until { b.model().problem == "example: no answer" }
            #expect(b.model().word == .connecting, "the line names the first that is not connected")
            await b.shutDown()
        }

        @Test func aJobHandedOverAndNotYetBootedIsOneRowReadingStarting() async throws {
            let gate = Latch()
            let b = try Bar(engine: FakeEngine(hang: true, jobBootGate: gate))
            try await started(b)
            try await until { b.model().word == .waiting }
            b.scheduler.add("1", label: "repo · build")
            try await until { !b.model().vms.isEmpty }
            let m = b.model()
            #expect(m.vms.map(\.label) == ["repo · build"] && m.vms.first?.word == .starting)
            #expect(m.vms.first?.word?.rawValue == "Starting" && m.vms.first?.stoppable == true)
            #expect(m.word == .running && m.glyph == .cat(1), "it counts as one job")

            gate.open()
            try await until { b.model().vms.first?.word == nil }
            #expect(b.model().glyph == .cat(1))
            await b.shutDown()
        }

        @Test func aBaseDiskBuildIsARowReadingBuilding() async throws {
            let b = try Bar(engine: FakeEngine(hang: true, prepDelay: .seconds(1)))
            try await started(b)
            try await until { !b.model().vms.isEmpty }
            let m = b.model()
            #expect(m.vms.map(\.label) == ["Base disk"] && m.vms.first?.word?.rawValue == "Building")
            #expect(m.vms.first?.stoppable == false)
            #expect(m.word == .connecting && m.glyph == .flap, "no scheduler is asked while the base builds")

            try await until { b.model().word == .waiting }
            #expect(b.model().vms.isEmpty)
            await b.shutDown()
        }

        @Test func macOSGuestsAreOffOutOfTheBoxAndNoBaseIsBuilt() async throws {
            #expect(try Settings.parse(Data(#"{"image": "alpine:3", "command": ["true"]}"#.utf8)).macOS == false)
            let b = try Bar()
            try await started(b)
            try await until { b.model().word == .waiting }
            try await Task.sleep(for: .milliseconds(300))
            #expect(b.macEngine.installs.isEmpty && b.macFiles.isEmpty)
            #expect(!b.model().vms.contains { $0.label == "macOS base" })
            await b.shutDown()
        }

        @Test func turningMacOSGuestsOnShowsTheBaseRowUntilItIsSealedAndOffDeletesIt() async throws {
            let b = try Bar()
            b.baker.hangs = true
            try await started(b)
            var form = SettingsForm(b.bar.settings)
            form.macOS = true
            try await b.bar.save(form)
            #expect(try SettingsFile(url: b.file.url).load().macOS)

            try await until { b.model().vms.first { $0.label == "macOS base" }?.word?.rawValue == "Baking" }
            #expect(b.model().vms.first { $0.label == "macOS base" }?.stoppable == false)

            form = SettingsForm(b.bar.settings)
            form.macOS = false
            try await b.bar.save(form)
            await b.bar.macBaseTurned()
            #expect(b.macFiles.isEmpty)
            #expect(!b.model().vms.contains { $0.label == "macOS base" })
            await b.shutDown()
        }

        @Test func turningXcodeOnBuildsTheBaseAgainWithTheMacsXcodeAndOffBuildsItWithout() async throws {
            let b = try Bar(macOS: true)
            try await started(b)
            try await until { b.macFiles == ["26C62.ipsw", "base-26C62"] }
            #expect(b.bar.macHasXcode)
            #expect(b.xcode.archives == 0)

            var form = SettingsForm(b.bar.settings)
            form.macOSXcode = true
            try await b.bar.save(form)
            #expect(try SettingsFile(url: b.file.url).load().macOSXcode)
            try await until { b.xcode.archives == 1 && b.macFiles == ["26C62.ipsw", "base-26C62"] }
            try await until { b.macEngine.boots.filter { $0.spec.setup != nil }.count == 2 }

            form = SettingsForm(b.bar.settings)
            form.macOSXcode = false
            try await b.bar.save(form)
            try await until { b.macEngine.boots.filter { $0.spec.setup != nil }.count == 3 }
            #expect(b.xcode.archives == 1)
            await b.shutDown()
        }

        @Test func aMacWithNoXcodeHasNoneToCopy() async throws {
            let b = try Bar()
            b.xcode.version = nil
            #expect(!b.bar.macHasXcode)
            await b.shutDown()
        }

        @Test func macOSGuestsOnAtStartBuildTheBaseOnceTheCheckPassed() async throws {
            let b = try Bar(macOS: true)
            try b.token.set(Data(fakeToken.utf8))
            b.bar.start()
            try await Task.sleep(for: .milliseconds(300))
            #expect(b.macEngine.installs.isEmpty, "no base before the check")
            b.checks.add(.fake(passing: true))
            // The image is there before the build ends, so the row's end is the build's.
            try await until { b.macFiles == ["26C62.ipsw", "base-26C62"] && !b.model().vms.contains { $0.label == "macOS base" } }
            await b.shutDown()
        }

        @Test func theMacOSRunnersRunOnlyOnceTheBaseIsSealedAndTheGPUOneOnlyWhenItIsOn() async throws {
            let b = try Bar(macOS: true)
            try await started(b)
            try await until { b.madeNames.count == 2 }
            #expect(b.madeNames == ["cats linux", "cats-macos macos"], "the Linux runner first, before the base is sealed")
            let booted = b.macEngine.boots.count
            b.made[1].givesResults = false
            b.made[1].add("1")
            try await until { b.made[1].ending("1") != nil }
            #expect(b.macEngine.boots.count == booted + 1 && b.jobBoots.isEmpty, "a clone of the base ran it")

            var form = SettingsForm(b.bar.settings)
            #expect(form.runnerName(.macOSGPU) == "cats-macos-gpu")
            form.macOSGPU = true
            try await b.bar.save(form)
            #expect(try SettingsFile(url: b.file.url).load().macOSGPU)
            try await until { b.madeNames.count == 3 }
            #expect(b.madeNames.last == "cats-macos-gpu macos-gpu")

            form = SettingsForm(b.bar.settings)
            form.macOS = false
            try await b.bar.save(form)
            b.made[2].add("2")
            try await Task.sleep(for: .milliseconds(500))
            #expect(b.made[2].ending("2") == nil, "off stops the GPU runner too")
            await b.shutDown()
        }

        @Test func changedMacOSLabelsRemakeOnlyTheMacOSRunner() async throws {
            let b = try Bar(macOS: true)
            try await started(b)
            try await until { b.madeNames.count == 2 }
            #expect(b.madeAccepts == [["catflap-linux"], ["catflap-macos"]], "a file without labels gets the defaults")

            var form = SettingsForm(b.bar.settings)
            form[labels: .macOS] = " fast  catflap-macos "
            try await b.bar.save(form)
            try await until { b.madeNames.count == 3 }
            #expect(b.madeNames.last == "cats-macos macos")
            #expect(b.madeAccepts.last == ["fast", "catflap-macos"])
            #expect(try b.file.load().labels.macOS == ["fast", "catflap-macos"])
            #expect(b.madeNames.filter { $0 == "cats linux" }.count == 1, "the Linux runner goes on")
            await b.shutDown()
        }

        @Test func aJobThatWaitsForASlotIsARowReadingQueuedAndCounts() async throws {
            let b = try Bar(maxVMs: 2)
            try await started(b)
            b.scheduler.add("1")
            try await until { b.jobBoots.count == 1 && b.scheduler.asked == 2 }
            var form = SettingsForm(b.bar.settings)
            form.maxVMs = 1
            try await b.bar.save(form)
            // Asked while a slot was free; the slot went with the lower cap.
            b.scheduler.add("2", label: "repo · test")
            try await until { b.model().vms.count == 2 }
            var m = b.model()
            #expect(m.vms.last?.label == "repo · test" && m.vms.last?.word?.rawValue == "Queued")
            #expect(m.vms.last?.stoppable == false)
            #expect(m.glyph == .cat(2) && m.word == .running)
            #expect(m.totals?.cpu.text == "0.0 of 3 cores", "a queued job is given nothing")

            b.bar.stop(m.vms[0].id)
            try await until { b.jobBoots.count == 2 }
            try await until { b.model().vms.count == 1 }
            m = b.model()
            #expect(m.vms.first?.label == "repo · test" && m.vms.first?.word != .queued)
            await b.shutDown()
        }

        // MARK: What a save leaves alone

        @Test func capsThatChangeWhileAVMRunsLeaveItsCapsAndItsJobEndsNormally() async throws {
            let b = try Bar()
            try await started(b)
            b.scheduler.add("1")
            try await until { b.jobBoots.count == 1 && b.model().vms.first?.word == nil }
            b.scheduler.markStarted("1")
            var form = SettingsForm(b.bar.settings)
            form.cpus = 2
            form.memoryGiB = 4
            try await b.bar.save(form)
            #expect(b.model().vms.first?.cpu?.text == "3 cpu" && b.model().vms.first?.memory?.text == "5 GB memory")
            #expect(b.engine.machines[b.engine.boots.count - 1].stopCalls == 0)

            b.scheduler.markDone("1", .succeeded)
            b.engine.exit(b.engine.boots.count - 1)
            try await until { b.scheduler.ending("1") != nil }
            #expect(b.scheduler.ending("1") == .outcome(.exited(0)))
            await b.shutDown()
        }

        @Test func capsThatChangeWhileAVMStartsDoNotStopIt() async throws {
            let gate = Latch()
            let b = try Bar(engine: FakeEngine(hang: true, jobBootGate: gate))
            try await started(b)
            b.scheduler.add("1")
            try await until { b.model().vms.first?.word == .starting }
            var form = SettingsForm(b.bar.settings)
            form.cpus = 2
            try await b.bar.save(form)
            gate.open()
            try await until { b.model().vms.first?.word == nil }
            #expect(b.jobBoots.first?.spec.cpus == 3, "it boots with the caps it started with")
            #expect(b.scheduler.ending("1") == nil)
            await b.shutDown()
        }

        @Test func aLowerVMsAtOnceStopsNothingAndHoldsTheNextStart() async throws {
            let b = try Bar(maxVMs: 2)
            try await started(b)
            b.scheduler.add("1")
            b.scheduler.add("2")
            try await until { b.jobBoots.count == 2 }
            var form = SettingsForm(b.bar.settings)
            form.maxVMs = 1
            try await b.bar.save(form)
            b.scheduler.add("3")
            try await Task.sleep(for: .milliseconds(300))
            #expect(b.model().vms.count == 2 && b.scheduler.ended.isEmpty, "both go on")
            #expect(b.jobBoots.count == 2)

            b.bar.stop(b.model().vms[0].id)
            try await until { b.scheduler.ending("1") != nil }
            try await Task.sleep(for: .milliseconds(300))
            #expect(b.jobBoots.count == 2, "one runs, and the cap is one")

            b.bar.stop(b.model().vms[0].id)
            try await until { b.jobBoots.count == 3 }
            await b.shutDown()
        }

        @Test func aCapsOnlySaveDoesNotReconnectAScheduler() async throws {
            let b = try Bar()
            try await started(b)
            try await until { b.model().word == .waiting }
            var form = SettingsForm(b.bar.settings)
            form.cpus = 2
            form.maxVMs = 3
            try await b.bar.save(form)
            try await Task.sleep(for: .milliseconds(300))
            #expect(b.made.count == 1 && b.scheduler.runs == 1)
            #expect(b.model().word == .waiting)
            await b.shutDown()
        }

        @Test func aChangedEntryReconnectsOnlyItsSchedulerAndATokenReconnectsAll() async throws {
            let b = try Bar()
            try await started(b)
            var form = SettingsForm(b.bar.settings)
            form.github.append(.init(organization: "other-org", name: "dogs"))
            try await b.bar.save(form)
            try await until { b.made.count == 2 }
            let first = b.made[0]

            form = SettingsForm(b.bar.settings)
            form.github[1].name = "birds"
            try await b.bar.save(form)
            try await until { b.made.count == 3 && b.made[2].runs == 1 }
            #expect(first.runs == 1, "the unchanged entry keeps its connection")
            first.add("1")
            try await until { b.jobBoots.count == 1 }

            form = SettingsForm(b.bar.settings)
            form.token.text = fakeToken
            try await b.bar.save(form)
            try await until { b.made.count == 5 && b.made[3].runs == 1 && b.made[4].runs == 1 }
            #expect(first.ending("1") == nil, "its VM goes on")
            await b.shutDown()
        }

        @Test func aVMWhoseSchedulerWasReplacedGoesOnPastTheStartLimit() async throws {
            let b = try Bar()
            try await started(b)
            let first = b.scheduler
            first.add("1")
            try await until { b.jobBoots.count == 1 && b.model().vms.first?.word == nil }
            var form = SettingsForm(b.bar.settings)
            form.github[0].name = "dogs"
            try await b.bar.save(form)
            try await until { b.made.count == 2 && b.scheduler.runs == 1 }

            // Its job had not been seen to start: the start limit would stop it.
            b.clock.advance(by: .seconds(5 * 60 + 1))
            try await Task.sleep(for: .milliseconds(300))
            #expect(first.ending("1") == nil && b.model().vms.count == 1)
            b.clock.advance(by: .seconds(30 * 60))
            try await until { first.ending("1") != nil }
            #expect(first.ending("1") == .outcome(.timedOut), "the job limit still holds")
            await b.shutDown()
        }
    }
}
