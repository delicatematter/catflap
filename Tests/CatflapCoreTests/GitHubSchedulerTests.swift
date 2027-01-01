import Foundation
import Testing

@testable import CatflapCore
@testable import CatflapHost
@testable import CatflapShared

/// A dispatcher with the GitHub scheduler, against the stand-in, on a fake engine.
struct GitHubServed {
    let github: StandInGitHub
    let scheduler: GitHubScheduler<ManualClock>
    let target: GitHubTarget
    let memory: ScaleSetMemory
    let served: Served
    let logged = Logged()

    /// `pollGap` is zero unless a test is about pacing, so polls run without moving the clock.
    init(
        maxVMs: Int = 2, name: String = "catflap-test", accepts: [String]? = nil,
        group: String = GitHubTarget.defaultGroup, engine: FakeEngine = FakeEngine(hang: true),
        pollGap: Duration = .zero, hold: TimeInterval = 0.2, command: [String] = Settings.standard.command,
        createdHere: Bool = false, memory: ScaleSetMemory = ScaleSetMemory(file: nil), building: Bool = false,
        lowOnDisk: Bool = false,
        before: (StandInGitHub) -> Void = { _ in }
    ) throws {
        github = try StandInGitHub()
        github.hold = hold
        before(github)
        let clock = ManualClock()
        let logged = logged
        let slots = FreeSlots()
        target = try github.target(name: name, accepts: accepts, group: group)
        self.memory = memory
        if createdHere { try memory.remember(github.scaleSetID, for: target) }
        scheduler = GitHubScheduler(
            target: target, token: github.pat, freeSlots: { slots.free(.linux) }, paused: { slots.paused },
            lowOnDisk: { lowOnDisk }, building: { building }, clock: clock, pollGap: pollGap, memory: memory, log: { logged.add($0) })
        served = try Served(
            maxVMs: maxVMs, engine: engine, schedulers: [scheduler], clock: clock, command: command, slots: slots)
    }

    var clock: ManualClock { served.clock }
    var jobBoots: [FakeEngine.Boot] { served.jobBoots }
    var lines: [String] { logged.lines + served.logged.lines }
    func state() async -> Dispatcher<ManualClock>.State { await served.state() }

    /// The scheduler is listening: it has polled since a test acted.
    func waitForPolls(_ n: Int = 2) async throws {
        let start = github.polls
        try await waitFor { github.polls >= start + n }
    }

    /// The first job VM's runner exits 0, and no result comes within the wait.
    func endFirstJobVM() async throws {
        served.engine.exit(try #require(served.engine.boots.firstIndex { $0.mode == "run" }))
        try await waitFor { clock.sleeping(due: Dispatcher<ManualClock>.resultWait) == 1 }
        clock.advance(by: Dispatcher<ManualClock>.resultWait)
    }

    func shutDown() async {
        await served.shutDown()
        github.stop()
    }
}

extension VMSuites {
    @Suite struct GitHubSchedulerTests {
        @Test func nothingWaitingMeansNoVM() async throws {
            let g = try GitHubServed()
            try await g.waitForPolls(3)
            #expect(g.jobBoots.isEmpty)
            #expect(g.github.count("POST", "/acquirejobs") == 0)
            #expect(g.github.requests.filter { $0.path == "/queue" }.allSatisfy { $0.headers["x-scalesetmaxcapacity"] == "2" })
            await g.shutDown()
        }

        @Test func oneWaitingJobMeansOneVMThatGetsAOneJobConfig() async throws {
            let g = try GitHubServed()
            try await g.waitForPolls()
            g.github.push([g.github.job("JobAvailable", 41)])
            try await waitFor { g.jobBoots.count == 1 }
            try await waitFor { g.jobBoots.first?.config.hasPrefix("catflap-config") == true }
            let name = try #require(g.github.runnerNames.first)
            #expect(name.wholeMatch(of: /catflap-[0-9a-f]{16}/) != nil)
            let jit = Data("jit-for-\(name)".utf8).base64EncodedString()
            #expect(try #require(g.jobBoots.first).config.contains("CATFLAP_OFFER=\(Data(jit.utf8).base64EncodedString())"))
            #expect(await g.state().vms.first?.label == "app: build")
            try await g.waitForPolls()
            #expect(g.jobBoots.count == 1)
            await g.shutDown()
        }

        @Test func twoJobsWithTheCapAtOneMeansTheSecondWaits() async throws {
            let g = try GitHubServed(maxVMs: 1)
            try await g.waitForPolls()
            g.github.push([g.github.job("JobAvailable", 1), g.github.job("JobAvailable", 2)])
            try await waitFor { g.jobBoots.count == 1 }
            try await g.waitForPolls(3)
            #expect(g.jobBoots.count == 1)
            #expect(g.github.acquired == [1], "the second job is not acquired while no slot is free")

            let runner = try #require(g.github.runnerNames.first)
            var completed = g.github.job("JobCompleted", 1, runner: runner)
            completed["result"] = "failed"
            g.github.push([g.github.job("JobStarted", 1, runner: runner), completed])
            // The VM still runs after its job: the grace, then it is stopped.
            try await waitFor { g.clock.sleeping == 3 }
            g.clock.advance(by: Dispatcher<ManualClock>.doneGrace)
            try await waitFor { g.jobBoots.count == 2 }
            #expect(g.github.acquired == [1, 2])
            #expect(await g.state().recent.first?.ending == .runnerLost)
            await g.shutDown()
        }

        /// What a slow-to-end VM reads as, by the result GitHub sent with `JobCompleted`.
        @Test(arguments: [
            ("succeeded", Ending.outcome(.exited(0))), ("canceled", .stopped), ("cancelled", .stopped),
            ("failed", .runnerLost), ("abandoned", .runnerLost), ("nonsense\nfailed: injected", .runnerLost),
        ])
        func aVMStillUpAfterItsJobIsOverReadsByGitHubsResult(result: String, ending: Ending) async throws {
            let g = try GitHubServed()
            try await g.waitForPolls()
            g.github.push([g.github.job("JobAvailable", 7)])
            try await waitFor { g.jobBoots.count == 1 && g.clock.sleeping == 2 }
            let runner = try #require(g.github.runnerNames.first)
            var completed = g.github.job("JobCompleted", 7, runner: runner)
            completed["result"] = result
            g.github.push([g.github.job("JobStarted", 7, runner: runner), completed])
            try await waitFor { g.clock.sleeping == 3 }
            g.clock.advance(by: Dispatcher<ManualClock>.doneGrace)
            try await waitForAsync { await g.state().recent.count == 1 }
            #expect(await g.state().recent.first?.ending == ending)
            #expect(!g.logged.lines.contains { $0.contains("injected") })
            await g.shutDown()
        }

        @Test func aJobThatNeverStartsIsStoppedAtFiveMinutes() async throws {
            let g = try GitHubServed()
            try await g.waitForPolls()
            g.github.push([g.github.job("JobAvailable", 5)])
            try await waitFor { g.jobBoots.count == 1 && g.clock.sleeping == 2 }
            g.clock.advance(by: .seconds(5 * 60))
            try await waitForAsync { await g.state().recent.count == 1 }
            #expect(await g.state().recent.first?.ending == .outcome(.timedOut))
            await g.shutDown()
        }

        @Test func anExpiredQueueTokenIsRefreshedOnce() async throws {
            let g = try GitHubServed()
            try await g.waitForPolls()
            g.github.expireQueueTokenOnce = true
            try await g.waitForPolls(3)
            #expect(g.github.count("PATCH", "") == 1)
            #expect(g.github.count("POST", "/sessions") == 1, "the same session goes on")
            await g.shutDown()
        }

        @Test func aConflictOnSessionOpenBacksOff() async throws {
            let g = try GitHubServed()
            g.github.sessionConflicts = 2
            try await waitFor { g.github.count("POST", "/sessions") == 1 && g.clock.sleeping == 1 }
            try await Task.sleep(for: .milliseconds(200))
            #expect(g.github.count("POST", "/sessions") == 1)
            g.clock.advance(by: .seconds(5))
            try await waitFor { g.github.count("POST", "/sessions") == 2 && g.clock.sleeping == 1 }
            g.clock.advance(by: .seconds(9))
            try await Task.sleep(for: .milliseconds(200))
            #expect(g.github.count("POST", "/sessions") == 2, "the second wait is longer")
            g.clock.advance(by: .seconds(1))
            try await g.waitForPolls()
            #expect(g.lines.contains { $0.contains("already open") })
            await g.shutDown()
        }

        @Test func aRefusedRegistrationReportsItsProblemAndAnOpenSessionClearsIt() async throws {
            let g = try GitHubServed()
            g.github.failedRegistrations = 1
            try await waitForAsync { await g.state().connections == [.notConnected("acme: HTTP 500")] }
            // Past the once-a-minute floor on the owner's token.
            g.clock.advance(by: .seconds(60))
            try await waitForAsync { await g.state().connections == [.connected] }
            await g.shutDown()
        }

        @Test func aDroppedConnectionReconnects() async throws {
            let g = try GitHubServed()
            try await g.waitForPolls()
            g.github.cutPolls = 1
            try await waitFor { g.clock.sleeping == 1 }
            g.clock.advance(by: .seconds(1))
            try await g.waitForPolls()
            #expect(g.github.count("POST", "/sessions") == 1, "the same session")
            g.github.push([g.github.job("JobAvailable", 9)])
            try await waitFor { g.jobBoots.count == 1 }
            await g.shutDown()
        }

        @Test func anOversizedAnswerIsRefusedBeforeItIsRead() async throws {
            let g = try GitHubServed()
            try await g.waitForPolls()
            g.github.oversizedPolls = 1
            try await waitFor { g.clock.sleeping == 1 }
            #expect(g.lines.contains { $0.contains("answer over \(GitHubHTTP.maxBody) bytes") })
            g.clock.advance(by: .seconds(1))
            g.github.push([g.github.job("JobAvailable", 3)])
            try await waitFor { g.jobBoots.count == 1 }
            await g.shutDown()
        }

        @Test func theTokenAppearsInNoLogLineNoArgvAndNoFile() async throws {
            let g = try GitHubServed()
            try await g.waitForPolls()
            g.github.expireQueueTokenOnce = true
            g.github.push([g.github.job("JobAvailable", 1)])
            try await waitFor { g.jobBoots.first?.config.hasPrefix("catflap-config") == true }
            let runner = try #require(g.github.runnerNames.first)
            g.github.push([g.github.job("JobStarted", 1, runner: runner)])
            try await g.waitForPolls()
            let tokens = g.github.tokens
            #expect(tokens.count >= 4)
            let files = try allFiles(under: g.served.fixture.root)
            for token in tokens {
                #expect(!g.lines.contains { $0.contains(token) })
                #expect(!g.served.engine.boots.contains { $0.spec.commandLine.contains(token) || $0.config.contains(token) })
                #expect(!files.contains { $0.firstRange(of: Data(token.utf8)) != nil })
            }
            #expect(!ProcessInfo.processInfo.arguments.contains { $0.contains(g.github.pat) })
            // The owner's token goes to one call only.
            let carriers = g.github.requests.filter { ($0.headers["authorization"] ?? "").contains(g.github.pat) }
            #expect(Set(carriers.map(\.path)) == ["/orgs/acme/actions/runners/registration-token"])
            await g.shutDown()
        }

        @Test func anUnknownMessageTypeIsAcknowledgedAndIgnored() async throws {
            let g = try GitHubServed()
            try await g.waitForPolls()
            g.github.pushEnvelope(["messageType": "SomethingNew", "body": "[]"])
            g.github.push([["messageType": "JobSomethingElse", "runnerRequestId": 1]])
            try await waitFor { g.github.count("DELETE", "/queue/2") == 1 }
            #expect(g.github.count("DELETE", "/queue/1") == 1)
            #expect(g.jobBoots.isEmpty)
            await g.shutDown()
        }

        @Test func aMalformedMessageIsLoggedWithoutItsBodyAndTheSessionGoesOn() async throws {
            let g = try GitHubServed()
            try await g.waitForPolls()
            g.github.pushEnvelope(["messageType": "RunnerScaleSetJobMessages", "body": "not json SECRET-MARK"])
            g.github.push([
                ["messageType": "JobAvailable", "runnerRequestId": "SECRET-MARK"], g.github.job("JobAvailable", 8),
            ])
            try await waitFor { g.jobBoots.count == 1 }
            g.github.pushRaw(Data("{SECRET-MARK".utf8))
            try await waitFor { g.lines.filter { $0.contains("could not be read") }.count >= 3 }
            #expect(!g.lines.contains { $0.contains("SECRET-MARK") })
            #expect(g.github.count("POST", "/sessions") == 1)
            await g.shutDown()
        }

        @Test func aBatchsUnreadableMessagesAreOneLine() async throws {
            let g = try GitHubServed()
            try await g.waitForPolls()
            let junk = Array(repeating: "0", count: 5_000).joined(separator: ",")
            g.github.pushEnvelope(["messageType": "RunnerScaleSetJobMessages", "body": "[\(junk)]"])
            try await waitFor { g.github.count("DELETE", "/queue/1") == 1 }
            #expect(g.lines.filter { $0.contains("could not be read") }.count == 1)
            #expect(g.lines.contains { $0.hasSuffix("5000 of 5000 job messages could not be read; skipped") })
            await g.shutDown()
        }

        /// A matrix can offer more jobs at once than anyone runs. None may be lost.
        @Test func aBatchOf60AvailableJobsStartsJobsAndItsLogLineIsShort() async throws {
            let g = try GitHubServed(maxVMs: 2)
            try await g.waitForPolls()
            g.github.push((1...60).map { g.github.job("JobAvailable", $0) })
            try await waitFor { g.jobBoots.count == 2 }
            let line = try #require(g.lines.first { $0.contains("60 messages: ") })
            #expect(line.hasSuffix(", 40 more") && line.count < 1000)
            await g.shutDown()
        }

        @Test func nothingGitHubSendsStartsASecondVMForOneJob() async throws {
            let g = try GitHubServed(maxVMs: 4)
            try await g.waitForPolls()
            g.github.push([g.github.job("JobAvailable", 1)])
            try await waitFor { g.jobBoots.count == 1 }
            g.github.push([g.github.job("JobAssigned", 1), g.github.job("JobAssigned", 1), g.github.job("JobAvailable", 1)])
            try await g.waitForPolls(3)
            #expect(g.jobBoots.count == 1, "a repeated assignment starts nothing")
            #expect(g.github.runnerNames.count == 1)
            await g.shutDown()
        }

        @Test func anAcquiredJobGetsItsVMWithNoJobAssignedMessage() async throws {
            let g = try GitHubServed()
            g.github.assignedMessages = false
            try await g.waitForPolls()
            g.github.push([g.github.job("JobAvailable", 41)])
            try await waitFor { g.jobBoots.count == 1 }
            #expect(await g.state().vms.first?.label == "app: build")
            await g.shutDown()
        }

        @Test func aJobGitHubAssignedByItselfGetsItsVM() async throws {
            let g = try GitHubServed()
            try await g.waitForPolls()
            g.github.push([g.github.job("JobAssigned", 77, repo: "acme/web", name: "test")])
            try await waitFor { g.jobBoots.count == 1 }
            #expect(await g.state().vms.first?.label == "web: test")
            #expect(g.github.count("POST", "/acquirejobs") == 0)
            await g.shutDown()
        }

        @Test func aJobGitHubTookBackAndAssignedAgainKeepsItsVM() async throws {
            let g = try GitHubServed()
            try await g.waitForPolls()
            g.github.push([g.github.job("JobAvailable", 5)])
            try await waitFor { g.jobBoots.count == 1 }
            // No runner took it in time: GitHub cancels the assignment and assigns it again.
            var cancelled = g.github.job("JobCompleted", 5)
            cancelled["result"] = "canceled"
            g.github.push([cancelled, g.github.job("JobAssigned", 5)])
            try await g.waitForPolls(3)
            #expect(g.jobBoots.count == 1)
            #expect(g.github.runnerNames.count == 1)
            #expect(g.clock.sleeping(due: Dispatcher<ManualClock>.doneGrace) == 0, "the VM is not stopped")
            await g.shutDown()
        }

        /// Measured: a take-back is `JobCompleted` with `runnerName` "" and result `canceled`.
        static func takeBack(_ github: StandInGitHub, _ jobId: String, name: String = "build") -> [String: Any] {
            var m = github.job("JobCompleted", 0, name: name, jobId: jobId)
            m["runnerName"] = ""
            m["result"] = "canceled"
            return m
        }

        /// Measured: a session opened within 300 s of the jobs' assignment
        /// gets just the assignments, and the count holds them.
        @Test func jobsAssignedJustBeforeTheSessionGetOneNamedVMEach() async throws {
            let g = try GitHubServed(maxVMs: 4) {
                $0.push([
                    $0.job("JobAssigned", 0, name: "one", jobId: "aaaaaaaa-1111"),
                    $0.job("JobAssigned", 0, name: "two", jobId: "bbbbbbbb-1111"),
                ])
            }
            try await waitFor { g.jobBoots.count == 2 }
            try await g.waitForPolls(3)
            #expect(g.jobBoots.count == 2)
            #expect(Set(await g.state().vms.map(\.label)) == ["app: one", "app: two"])
            #expect(g.logged.lines.contains("github: statistics at start: 0 available, 2 assigned, 0 running, ? runners, ? idle"))
            #expect(!g.logged.lines.contains { $0.contains("no runner here") }, "\(g.logged.lines)")
            await g.shutDown()
        }

        /// Measured: after 300 s the first batch replays the assignments and
        /// their take-backs, with the same dead ids. GitHub then assigns the
        /// jobs again with new ids.
        @Test func jobsTakenBackBeforeTheSessionGetVMsOnlyWhenAssignedAgain() async throws {
            let h = try GitHubServed(maxVMs: 4) {
                $0.push([
                    $0.job("JobAssigned", 0, name: "one", jobId: "aaaaaaaa-1111"),
                    $0.job("JobAssigned", 0, name: "two", jobId: "bbbbbbbb-1111"),
                    Self.takeBack($0, "aaaaaaaa-1111", name: "one"), Self.takeBack($0, "bbbbbbbb-1111", name: "two"),
                ])
            }
            try await h.waitForPolls(3)
            #expect(h.jobBoots.isEmpty, "the ids are dead")
            #expect(h.github.headers.allSatisfy { $0 == "4" }, "\(h.github.headers)")
            #expect(
                h.logged.lines.contains(
                    "github: 4 messages: JobAssigned aaaaaaaa, JobAssigned bbbbbbbb, "
                        + "JobCompleted aaaaaaaa canceled, no runner, JobCompleted bbbbbbbb canceled, no runner"),
                "\(h.logged.lines)")

            h.github.push([
                h.github.job("JobAssigned", 0, name: "one", jobId: "cccccccc-2222"),
                h.github.job("JobAssigned", 0, name: "two", jobId: "dddddddd-2222"),
            ])
            try await waitFor { h.jobBoots.count == 2 }
            try await h.waitForPolls(3)
            #expect(h.jobBoots.count == 2)
            #expect(Set(await h.state().vms.map(\.label)) == ["app: one", "app: two"])
            await h.shutDown()
        }

        /// Measured: 300 s after an assignment no runner took, the take-back
        /// and the next assignment come in one message, the take-back with `runnerName` "".
        @Test func aTakeBackWithAnEmptyRunnerNameGivesTheJobsVMToTheNewAssignment() async throws {
            let g = try GitHubServed()
            try await g.waitForPolls()
            g.github.push([g.github.job("JobAssigned", 0, name: "image", jobId: "aaaaaaaa-1111")])
            try await waitFor { g.jobBoots.count == 1 && g.clock.sleeping == 2 }
            g.github.push([
                g.github.job("JobAssigned", 0, name: "image", jobId: "aaaaaaaa-2222"),
                Self.takeBack(g.github, "aaaaaaaa-1111", name: "image"),
            ])
            try await g.waitForPolls(3)
            #expect(g.jobBoots.count == 1)
            #expect(g.github.runnerNames.count == 1)
            #expect(g.clock.sleeping(due: Dispatcher<ManualClock>.doneGrace) == 0, "the VM is not stopped")
            #expect(await g.state().vms.map(\.label) == ["app: image"])
            await g.shutDown()
        }

        /// Measured: an idle runner of the set takes an assigned job within 1 s,
        /// so the runner of a job taken back may start another.
        @Test func aRunnerWhoseJobWasTakenBackAndThatStartsAnotherJobRunsIt() async throws {
            let g = try GitHubServed()
            try await g.waitForPolls()
            g.github.push([g.github.job("JobAssigned", 0, name: "image", jobId: "aaaaaaaa-1111")])
            try await waitFor { g.jobBoots.count == 1 && g.clock.sleeping == 2 }
            let runner = try #require(g.github.runnerNames.first)
            g.github.push([Self.takeBack(g.github, "aaaaaaaa-1111", name: "image")])
            try await g.waitForPolls()
            g.github.push([g.github.job("JobStarted", 0, runner: runner, name: "lint", jobId: "bbbbbbbb-2222")])
            try await waitForAsync { await g.state().vms.map(\.label) == ["app: lint"] }
            g.clock.advance(by: Dispatcher<ManualClock>.doneGrace)
            try await g.waitForPolls(3)
            #expect(await g.state().recent.isEmpty, "its new job runs")
            #expect(g.github.removedRunners.isEmpty)
            await g.shutDown()
        }

        /// GitHub may give a freed runner no job at all.
        @Test func aRunnerFreedByATakeBackThatGetsNoJobEndsAtTheStartLimitAndLosesItsRegistration() async throws {
            let g = try GitHubServed()
            try await g.waitForPolls()
            g.github.push([g.github.job("JobAssigned", 0, name: "image", jobId: "aaaaaaaa-1111")])
            try await waitFor { g.jobBoots.count == 1 && g.clock.sleeping == 2 }
            g.github.push([Self.takeBack(g.github, "aaaaaaaa-1111", name: "image")])
            try await waitFor { g.github.count("DELETE", "/queue/2") == 1 }
            g.clock.advance(by: .seconds(5 * 60))
            try await waitForAsync { await g.state().recent.count == 1 }
            #expect(await g.state().recent.first?.ending == .outcome(.timedOut))
            try await waitFor { g.github.removedRunners == [1] }
            await g.shutDown()
        }

        /// The config is asked for when a slot frees, so messages are still read meanwhile.
        @Test func aRunnerWhoseJobIsTakenBackWhileItsConfigComesIsOfferedAsCounted() async throws {
            let g = try GitHubServed(maxVMs: 1)
            try await g.waitForPolls()
            g.github.push([g.github.job("JobAssigned", 1)])
            try await waitFor { g.jobBoots.count == 1 && g.clock.sleeping == 2 }
            let first = try #require(g.github.runnerNames.first)
            g.github.push([g.github.job("JobAssigned", 0, name: "image", jobId: "aaaaaaaa-1111")])
            try await g.waitForPolls()
            g.github.jitDelay = 2
            var completed = g.github.job("JobCompleted", 1, runner: first)
            completed["result"] = "succeeded"
            g.github.push([g.github.job("JobStarted", 1, runner: first), completed])
            try await waitFor { g.clock.sleeping(due: Dispatcher<ManualClock>.doneGrace) == 1 }
            g.clock.advance(by: Dispatcher<ManualClock>.doneGrace)
            try await waitFor { g.github.runnerNames.count == 2 }
            g.github.push([Self.takeBack(g.github, "aaaaaaaa-1111", name: "image")])
            try await waitFor { g.jobBoots.count == 2 }
            try await waitForAsync { await g.state().vms.count == 1 }
            let labels = await g.state().vms.map(\.label)
            #expect(labels == ["Waiting for a job"], "\(labels)")
            #expect(g.github.removedRunners.isEmpty)
            await g.shutDown()
        }

        /// The dispatcher ends an offer a pause dropped as stopped; it had no VM.
        @Test func aCountedOfferEndedAsStoppedIsReplacedWithNoWait() async throws {
            let github = try StandInGitHub()
            defer { github.stop() }
            github.assignWithoutMessage([101])
            let scheduler = GitHubScheduler(
                target: try github.target(), token: github.pat, freeSlots: { 1 }, clock: ManualClock(), pollGap: .zero,
                memory: ScaleSetMemory(file: nil), log: { _ in })
            let run = Task { await scheduler.run { _ in } }
            let first = try await scheduler.nextOffer()
            await scheduler.ended(first.id, .stopped)
            let next = Task { try await scheduler.nextOffer() }
            try await waitFor { github.removedRunners == [1] && github.runnerNames.count == 2 }
            next.cancel()
            if let second = try? await next.value { await scheduler.ended(second.id, .stopped) }
            run.cancel()
            await run.value
        }

        /// Not seen from GitHub: a `JobCompleted` naming a runner whose config is on its way.
        @Test func aRunnerOverBeforeItsConfigCameGetsNoVMAndLosesItsRegistration() async throws {
            let g = try GitHubServed(maxVMs: 1)
            try await g.waitForPolls()
            g.github.push([g.github.job("JobAssigned", 1)])
            try await waitFor { g.jobBoots.count == 1 && g.clock.sleeping == 2 }
            let first = try #require(g.github.runnerNames.first)
            g.github.push([g.github.job("JobAssigned", 2)])
            try await g.waitForPolls()
            g.github.jitDelay = 1
            var completed = g.github.job("JobCompleted", 1, runner: first)
            completed["result"] = "succeeded"
            g.github.push([g.github.job("JobStarted", 1, runner: first), completed])
            try await waitFor { g.clock.sleeping(due: Dispatcher<ManualClock>.doneGrace) == 1 }
            g.clock.advance(by: Dispatcher<ManualClock>.doneGrace)
            // The slot is free again, and job 2's config is on its way.
            try await waitFor { g.github.runnerNames.count == 2 }
            var over = g.github.job("JobCompleted", 2, runner: g.github.runnerNames[1])
            over["result"] = "canceled"
            g.github.push([over])
            try await waitFor { g.github.removedRunners == [2] }
            try await g.waitForPolls(2)
            #expect(g.jobBoots.count == 1)
            await g.shutDown()
        }

        /// GitHub is not trusted: assignments with no runner here cannot grow without bound.
        @Test func assignedJobsWaitingForARunnerAreAtMost100() async throws {
            let g = try GitHubServed(maxVMs: 1)
            try await g.waitForPolls()
            g.github.push([g.github.job("JobAssigned", 1)])
            try await waitFor { g.jobBoots.count == 1 }
            g.github.push(
                (0..<150).map { g.github.job("JobAssigned", 0, jobId: "flood-\($0)") }, statistics: ["totalAssignedJobs": 1])
            try await g.waitForPolls(2)
            #expect(g.github.headers.last == "101")
            await g.shutDown()
        }

        @Test func aScaleSetDeletedWhileCatflapRunsIsCreatedAgain() async throws {
            let g = try GitHubServed()
            try await g.waitForPolls()
            g.github.deleteScaleSetElsewhere()
            try await waitForAsync { await g.state().connections == [.notConnected("acme: HTTP 404")] }
            try await waitFor { g.clock.sleeping(due: .seconds(5)) >= 1 }
            g.clock.advance(by: .seconds(5))
            try await waitForAsync { await g.state().connections == [.connected] }
            #expect(g.github.createdLabels.count == 2)
            #expect(g.github.count("POST", "/runnerscalesets/8/sessions") == 1)
            await g.shutDown()
        }

        @Test func aJobWaitingBesideABaseBuildSaysSo() async throws {
            let g = try GitHubServed(maxVMs: 1, building: true)
            try await g.waitForPolls()
            g.github.push([g.github.job("JobAssigned", 1), g.github.job("JobAssigned", 2)])
            try await waitFor { g.jobBoots.count == 1 }
            try await g.waitForPolls(2)
            #expect(g.logged.lines.contains("github: job 2 waits: macOS base is being built"), "\(g.logged.lines)")
            await g.shutDown()
        }

        /// The owner can free disk; he cannot speed up a build.
        @Test func aJobWaitingBesideABuildWhileLowOnDiskSaysLowOnDisk() async throws {
            let g = try GitHubServed(maxVMs: 1, building: true, lowOnDisk: true)
            try await g.waitForPolls()
            g.github.push([g.github.job("JobAssigned", 1), g.github.job("JobAssigned", 2)])
            try await waitFor { g.jobBoots.count == 1 }
            try await g.waitForPolls(2)
            #expect(g.logged.lines.contains("github: job 2 waits: low on disk"), "\(g.logged.lines)")
            await g.shutDown()
        }

        @Test func theLogSaysWhatEachBatchHeldAndWhyAJobWaits() async throws {
            let g = try GitHubServed(maxVMs: 1)
            g.github.sessionStatistics = ["totalAvailableJobs": 1, "totalAssignedJobs": 0]
            try await g.waitForPolls()
            g.github.push([g.github.job("JobAvailable", 1), g.github.job("JobAvailable", 2)])
            try await waitFor { g.jobBoots.count == 1 }
            try await g.waitForPolls(2)
            let lines = g.logged.lines
            #expect(lines.contains("github: statistics at start: 1 available, 0 assigned, ? running, ? runners, ? idle"))
            #expect(lines.contains("github: 2 messages: JobAvailable 1, JobAvailable 2"))
            #expect(lines.contains("github: 1 message: JobAssigned 1"))
            #expect(lines.contains("github: job 1 acquired"))
            #expect(lines.filter { $0 == "github: job 2 waits: no VM slot" }.count == 1, "\(lines)")
            await g.shutDown()
        }

        @Test func aJobThatComesWhilePausedWaitsForThePauseNotASlot() async throws {
            let g = try GitHubServed()
            try await g.waitForPolls()
            await g.served.dispatcher.setPaused(true)
            g.github.push([g.github.job("JobAvailable", 1)])
            try await g.waitForPolls(2)
            let lines = g.logged.lines
            #expect(lines.contains("github: job 1 waits: paused"), "\(lines)")
            #expect(!lines.contains { $0.contains("no VM slot") }, "\(lines)")
            #expect(g.jobBoots.isEmpty)
            await g.shutDown()
        }

        @Test func aStringFromGitHubIsShownCleanAndActsOnNothing() async throws {
            let g = try GitHubServed()
            try await g.waitForPolls()
            g.github.push([g.github.job("JobAvailable", 1, repo: "$(touch /tmp/x)\u{1b}[2J../../etc", name: "%@%n%s")])
            try await waitFor { g.jobBoots.count == 1 }
            let label = try #require(await g.state().vms.first?.label)
            #expect(label == "etc: %@%n%s", "the row leaves out the owner")
            #expect(await g.state().vms.first?.job.repository == "$(touch /tmp/x)[2J../../etc")
            let boot = try #require(g.jobBoots.first)
            #expect(boot.spec.cpus == 3, "settings, not GitHub, size the VM")
            #expect(!boot.config.contains("touch"))
            await g.shutDown()
        }

        @Test func aConfigThatIsNotBase64StartsNoVM() async throws {
            let g = try GitHubServed()
            g.github.jitConfig = { _ in "abc'; reboot; '" }
            try await g.waitForPolls()
            g.github.push([g.github.job("JobAvailable", 1)])
            try await waitFor { g.lines.contains { $0.contains("one-job runner config: unusable answer") } }
            #expect(g.jobBoots.isEmpty)
            await g.shutDown()
        }

        @Test func anAdminTokenNearItsExpiryIsRenewedBeforeUse() async throws {
            let g = try GitHubServed()
            g.github.adminLifetime = 30
            try await g.waitForPolls()
            g.clock.advance(by: GitHubScheduler<ManualClock>.renewGap)
            let before = g.github.count("POST", "/registration-token")
            g.github.push([g.github.job("JobAvailable", 1)])
            try await waitFor { g.jobBoots.count == 1 }
            #expect(g.github.count("POST", "/registration-token") > before)
            await g.shutDown()
        }

        @Test func aPastDatedAdminTokenUsesTheOwnersTokenAtMostOnceAMinute() async throws {
            let g = try GitHubServed()
            g.github.adminLifetime = -100
            try await g.waitForPolls()
            g.github.push([g.github.job("JobAvailable", 1)])
            try await waitFor { g.jobBoots.count == 1 }
            #expect(g.github.count("POST", "/registration-token") == 1)
            await g.shutDown()
        }

        @Test func anAnswerNamingAnotherHostGetsNoRequest() async throws {
            let service = try GitHubServed()
            service.github.serviceAddress = "http://localhost:\(service.github.port)/as/"
            try await waitFor { service.lines.contains { $0.contains("get the Actions service address: refused the host localhost") } }
            #expect(!service.github.requests.contains { $0.path.hasPrefix("/as") })
            await service.shutDown()

            let queue = try GitHubServed()
            queue.github.queueAddress = "https://evil.example/queue"
            try await waitFor { queue.lines.contains { $0.contains("open a message session: refused the host evil.example") } }
            #expect(queue.github.polls == 0)
            await queue.shutDown()
        }

        @Test func aRedirectIsNotFollowed() async throws {
            let g = try GitHubServed()
            try await g.waitForPolls()
            g.github.redirectPolls = 1
            try await waitFor { g.lines.contains { $0.contains("read messages: HTTP 302") } }
            #expect(g.github.count("GET", "/stolen") == 0)
            await g.shutDown()
        }

        @Test func pollsAreASecondApartWhateverGitHubAnswers() async throws {
            let g = try GitHubServed(pollGap: .seconds(1))
            g.github.hold = 0
            try await waitFor { g.github.polls == 1 && g.clock.sleeping == 1 }
            try await Task.sleep(for: .milliseconds(300))
            #expect(g.github.polls == 1)
            g.clock.advance(by: .seconds(1))
            try await waitFor { g.github.polls == 2 && g.clock.sleeping == 1 }
            await g.shutDown()
        }

        /// Polls in minutes 6 to 10 of a storm, on the clock.
        func stormPolls(_ g: GitHubServed) async throws -> Int {
            var mid = 0
            for second in 1...600 {
                g.clock.advance(by: .seconds(1))
                try await Task.sleep(for: .milliseconds(5))
                if second == 360 { mid = g.github.polls }
            }
            return g.github.polls - mid
        }

        @Test(arguments: [500, 401]) func aFailingPollFallsToAboutOnceAMinute(status: Int) async throws {
            let g = try GitHubServed()
            try await g.waitForPolls()
            g.github.pollStatus = status
            let polls = try await stormPolls(g)
            #expect(polls <= 4, "\(polls) polls in 4 minutes")
            await g.shutDown()
        }

        @Test func anUnreadableMessageFallsToAboutOnceAMinute() async throws {
            let g = try GitHubServed()
            try await g.waitForPolls()
            g.github.pushRaw(Data("{".utf8))
            let polls = try await stormPolls(g)
            #expect(polls <= 5, "\(polls) polls in 4 minutes")
            #expect(g.github.count("POST", "/sessions") == 1)
            await g.shutDown()
        }

        @Test func aJobAssignedWhileItsAcquireIsAnsweredStillGetsItsVM() async throws {
            let g = try GitHubServed(maxVMs: 1)
            try await g.waitForPolls()
            g.github.push([g.github.job("JobAvailable", 1)])
            try await waitFor { g.jobBoots.count == 1 }
            g.github.push([g.github.job("JobAvailable", 2)])
            try await g.waitForPolls(2)
            // The next acquire comes from the freed slot, while a long poll is open.
            g.github.hold = 3
            g.github.acquireDelay = 1
            let runner = try #require(g.github.runnerNames.first)
            g.github.push([g.github.job("JobStarted", 1, runner: runner), g.github.job("JobCompleted", 1, runner: runner)])
            try await waitFor { g.clock.sleeping == 3 }
            g.clock.advance(by: Dispatcher<ManualClock>.doneGrace)
            try await waitFor { g.jobBoots.count == 2 }
            await g.shutDown()
        }

        /// GitHub gives any idle runner of the scale set any assigned job.
        @Test func aRunnerThatStartsAnotherJobIsStartedAndTakesItsName() async throws {
            let g = try GitHubServed()
            try await g.waitForPolls()
            g.github.push([g.github.job("JobAvailable", 5)])
            try await waitFor { g.jobBoots.count == 1 && g.clock.sleeping == 2 }
            let runner = try #require(g.github.runnerNames.first)
            g.github.push([g.github.job("JobStarted", 999, runner: runner, repo: "acme/web", name: "lint")])
            try await waitForAsync { await g.state().vms.first?.label == "web: lint" }
            g.clock.advance(by: .seconds(5 * 60))
            try await g.waitForPolls()
            #expect(await g.state().recent.isEmpty, "the start limit no longer holds")
            #expect(g.github.removedRunners.isEmpty)
            await g.shutDown()
        }

        /// A pull request's number, else the branch, from the job's own messages.
        @Test func aJobsLineShowsItsPullRequestOrItsBranch() async throws {
            let g = try GitHubServed(maxVMs: 2)
            try await g.waitForPolls()
            g.github.push([
                g.github.job("JobAssigned", 77, repo: "acme/web", name: "test", ref: "refs/pull/2903/merge"),
                g.github.job("JobAssigned", 78, name: "release"),
            ])
            try await waitFor { g.jobBoots.count == 2 }
            let model = MenuModel(
                state: await g.state(), running: true, check: .passed, checkLines: [],
                settings: Settings(image: "a", command: ["b"]), startsAtLogin: false, now: Date())
            let pr = try #require(model.vms.first { $0.label == "web: test" })
            #expect(pr.ref == "#2903")
            #expect(Array(pr.details.prefix(3)) == [.init(.repo, "acme/web"), .init(.ref, "#2903"), .init(.task, "test")])
            let push = try #require(model.vms.first { $0.label == "app: release" })
            #expect(push.ref == "main")
            #expect(Array(push.details.prefix(3)) == [.init(.repo, "acme/app"), .init(.ref, "main"), .init(.task, "release")])
            // Only the scale set's calls: nothing asks GitHub about a run or a pull request.
            let known = ["/orgs/acme/actions/runners/registration-token", "/actions/runner-registration"]
            #expect(
                g.github.requests.allSatisfy { known.contains($0.path) || $0.path.hasPrefix("/as/") || $0.path.hasPrefix("/queue") },
                "\(Set(g.github.requests.map(\.path)))")
            await g.shutDown()
        }

        @Test(arguments: [
            ("acme/app/.github/workflows/ci.yml@refs/tags/v1.2", "v1.2"),
            ("acme/app/.github/workflows/ci.yml@refs/heads/feature/x", "feature/x"),
            ("acme/app/.github/workflows/ci.yml@refs/pull/7/head", "#7"),
            ("acme/app/.github/workflows/ci.yml@0123abcd", nil),
        ] as [(String, String?)])
        func aWorkflowRefGivesThePullRequestOrTheBranchOrTag(ref: String, shown: String?) throws {
            let json = #"{"messageType":"JobAssigned","jobWorkflowRef":""# + ref + #""}"#
            let m = try JSONDecoder().decode(JobMessage.self, from: Data(json.utf8))
            #expect(GitHubScheduler<ManualClock>.label(m, organization: "acme").ref == shown)
        }

        /// GitHub sends `repositoryName` without its owner.
        @Test(arguments: [
            (#""repositoryName":"app","#, "acme/app"),
            (#""repositoryName":"delicatematter/catflap","#, "delicatematter/catflap"),
            ("", "?"),
        ])
        func aRepositoryIsNamedWithTheScaleSetsOrganization(field: String, shown: String) throws {
            let json = #"{"# + field + #""messageType":"JobAssigned"}"#
            let m = try JSONDecoder().decode(JobMessage.self, from: Data(json.utf8))
            #expect(GitHubScheduler<ManualClock>.label(m, organization: "acme").repository == shown)
        }

        @Test func aJobsRepoDetailNamesTheOrganization() async throws {
            let g = try GitHubServed(maxVMs: 1)
            try await g.waitForPolls()
            g.github.push([g.github.job("JobAssigned", 77, repo: "web", name: "test")])
            try await waitFor { g.jobBoots.count == 1 }
            let model = MenuModel(
                state: await g.state(), running: true, check: .passed, checkLines: [],
                settings: Settings(image: "a", command: ["b"]), startsAtLogin: false, now: Date())
            let row = try #require(model.vms.first)
            #expect(row.label == "web: test")
            #expect(row.details.first == .init(.repo, "acme/web"))
            await g.shutDown()
        }

        @Test func aRunnerThatStartsAnotherJobTakesItsRef() async throws {
            let g = try GitHubServed(maxVMs: 1)
            g.github.push([g.github.job("JobAssigned", 101)])
            try await waitForAsync { await g.state().vms.first?.job.ref == "main" }
            let runner = try #require(g.github.runnerNames.first)
            g.github.push([g.github.job("JobStarted", 102, runner: runner, ref: "refs/pull/12/merge")])
            try await waitForAsync { await g.state().vms.first?.job.ref == "#12" }
            await g.shutDown()
        }

        /// GitHub sends `runnerRequestId` 0 in every message, with or without a `jobId`.
        @Test(arguments: [true, false])
        func aJobAssignedWhileAnotherRunsGetsItsNamedVMAndNoneWaitingForAJob(sendsJobIds: Bool) async throws {
            let g = try GitHubServed(maxVMs: 3)
            g.github.sendsJobIds = sendsJobIds
            try await g.waitForPolls()
            g.github.push([
                g.github.job("JobAssigned", 0, name: "one", jobId: "j1"),
                g.github.job("JobAssigned", 0, name: "two", jobId: "j2"),
            ])
            try await waitFor { g.github.runnerNames.count == 2 }
            let runners = g.github.runnerNames
            g.github.push([
                g.github.job("JobStarted", 0, runner: runners[0], name: "one", jobId: "j1"),
                g.github.job("JobStarted", 0, runner: runners[1], name: "two", jobId: "j2"),
            ])
            g.github.push([
                g.github.job("JobCompleted", 0, runner: runners[0], name: "one", jobId: "j1"),
                g.github.job("JobAssigned", 0, name: "lint", jobId: "j3"),
            ])
            try await waitFor { g.github.count("DELETE", "/queue/3") == 1 }
            try await waitFor { g.jobBoots.count == 3 }
            try await g.waitForPolls(3)
            #expect(g.jobBoots.count == 3)
            let labels = await g.state().vms.map(\.label)
            #expect(!labels.contains("Waiting for a job"))
            #expect(Set(labels) == ["app: one", "app: two", "app: lint"], "\(labels)")
            #expect(!g.logged.lines.contains { $0.contains("no runner here") }, "\(g.logged.lines)")
            await g.shutDown()
        }

        @Test func aJobTakenBackBeforeItStartsFreesOnlyItsOwnRunner() async throws {
            let g = try GitHubServed(maxVMs: 3)
            try await g.waitForPolls()
            g.github.push([
                g.github.job("JobAssigned", 0, name: "one", jobId: "j1"),
                g.github.job("JobAssigned", 0, name: "two", jobId: "j2"),
            ])
            try await waitFor { g.jobBoots.count == 2 }
            var cancelled = g.github.job("JobCompleted", 0, name: "one", jobId: "j1")
            cancelled["result"] = "canceled"
            g.github.push([cancelled])
            try await waitFor { g.github.count("DELETE", "/queue/2") == 1 }
            g.github.push([g.github.job("JobAssigned", 0, name: "three", jobId: "j3")])
            try await waitFor { g.github.count("DELETE", "/queue/3") == 1 }
            try await g.waitForPolls(3)
            #expect(g.jobBoots.count == 2, "the freed runner is the new job's")
            #expect(g.clock.sleeping(due: Dispatcher<ManualClock>.doneGrace) == 0, "no VM is stopped")
            #expect(await g.state().vms.map(\.label) == ["app: one", "app: two"])
            await g.shutDown()
        }

        /// Measured: after its third assignment GitHub keeps a job assigned to
        /// the set and no message names it again. A runner of the set takes it.
        @Test func jobsGitHubHoldsWithNoMessageGetARunnerEachWithinTheSlots() async throws {
            let g = try GitHubServed(maxVMs: 2) { $0.assignWithoutMessage([101, 102, 103]) }
            try await waitFor { g.jobBoots.count == 2 }
            try await g.waitForPolls(3)
            #expect(g.jobBoots.count == 2, "two slots")
            #expect(await g.state().vms.map(\.label) == ["Waiting for a job", "Waiting for a job"])
            #expect(g.logged.lines.contains("github: statistics at start: 0 available, 3 assigned, 0 running, ? runners, ? idle"))
            #expect(g.logged.lines.filter { $0 == "github: a job assigned to the set has no runner here; starting a counted runner" }.count == 2)
            #expect(g.github.headers.allSatisfy { $0 == "3" }, "never below what GitHub counts: \(g.github.headers)")
            await g.shutDown()
        }

        /// Measured: a real idle runner of the set takes a job no message named.
        @Test func aRunnerStartedForTheCountTakesTheNameOfTheJobItStarts() async throws {
            let g = try GitHubServed(maxVMs: 2) { $0.assignWithoutMessage([101]) }
            try await waitFor { g.jobBoots.count == 1 && g.clock.sleeping == 2 }
            #expect(await g.state().vms.map(\.label) == ["Waiting for a job"])
            let runner = try #require(g.github.runnerNames.first)
            g.github.push([g.github.job("JobStarted", 101, runner: runner, repo: "acme/web", name: "lint")])
            try await waitForAsync { await g.state().vms.first?.label == "web: lint" }
            var completed = g.github.job("JobCompleted", 101, runner: runner, repo: "acme/web", name: "lint")
            completed["result"] = "succeeded"
            g.github.push([completed])
            try await waitFor { g.clock.sleeping == 3 }
            g.clock.advance(by: Dispatcher<ManualClock>.doneGrace)
            try await waitForAsync { await g.state().recent.count == 1 }
            #expect(await g.state().recent.first?.label == "web: lint")
            try await g.waitForPolls(3)
            #expect(g.jobBoots.count == 1)
            #expect(g.github.removedRunners.isEmpty)
            #expect(g.logged.lines.contains("github: 1 message: JobCompleted 101 succeeded, runner"))
            await g.shutDown()
        }

        /// The count and a message can name the same job: it gets one runner.
        @Test func aJobTheCountStartedARunnerForGetsNoSecondWhenAMessageNamesIt() async throws {
            let g = try GitHubServed(maxVMs: 4) { $0.assignWithoutMessage([101, 102]) }
            try await waitFor { g.jobBoots.count == 2 }
            g.github.push(
                [
                    g.github.job("JobAssigned", 0, name: "one", jobId: "aaaaaaaa-1111"),
                    g.github.job("JobAssigned", 0, name: "two", jobId: "bbbbbbbb-1111"),
                ], statistics: ["totalAssignedJobs": 2, "totalRunningJobs": 0])
            try await waitFor { g.github.count("DELETE", "/queue/1") == 1 }
            try await g.waitForPolls(3)
            #expect(g.jobBoots.count == 2)
            #expect(g.github.runnerNames.count == 2)
            await g.shutDown()
        }

        /// Measured: cancelling a held run sends a take-back with an id no
        /// message named here, and the count drops.
        @Test func aHeldJobCancelledWhileNoSlotIsFreeStartsNothingForIt() async throws {
            let g = try GitHubServed(maxVMs: 1) {
                $0.assignWithoutMessage([101, 102])
                $0.push([$0.job("JobAssigned", 0, name: "deploy", jobId: "aaaaaaaa-1111")])
            }
            try await waitFor { g.jobBoots.count == 1 && g.clock.sleeping == 2 }
            try await g.waitForPolls(2)
            #expect(g.github.headers.last == "3", "the held jobs and the named one")
            let runner = try #require(g.github.runnerNames.first)
            g.github.push([g.github.job("JobStarted", 0, runner: runner, name: "deploy", jobId: "aaaaaaaa-1111")])
            g.github.push([Self.takeBack(g.github, "eeeeeeee-3333")], statistics: ["totalAssignedJobs": 2, "totalRunningJobs": 1])
            try await waitFor { g.github.count("DELETE", "/queue/3") == 1 }
            try await g.waitForPolls(2)
            #expect(g.jobBoots.count == 1, "no slot")
            #expect(g.github.headers.last == "2")

            var completed = g.github.job("JobCompleted", 0, runner: runner, name: "deploy", jobId: "aaaaaaaa-1111")
            completed["result"] = "succeeded"
            g.github.push([completed], statistics: ["totalAssignedJobs": 1, "totalRunningJobs": 0])
            try await waitFor { g.clock.sleeping == 3 }
            g.clock.advance(by: Dispatcher<ManualClock>.doneGrace)
            try await waitFor { g.jobBoots.count == 2 }
            try await g.waitForPolls(3)
            #expect(g.jobBoots.count == 2, "one held job is left")
            #expect(await g.state().vms.map(\.label) == ["Waiting for a job"])

            await g.served.dispatcher.setPaused(true)
            try await g.waitForPolls(2)
            #expect(g.github.headers.last == "1", "paused: what GitHub counts, no more")
            await g.shutDown()
        }

        /// A runner that cannot reach GitHub tries until the start limit, and its job still waits.
        @Test func aCountedRunnerGivenNoJobByTheStartLimitIsStartedAgainAfterAPauseThatGrows() async throws {
            let g = try GitHubServed { $0.assignWithoutMessage([101]) }
            for (n, pause) in [(1, 5), (2, 10)] {
                try await waitFor { g.jobBoots.count == n && g.clock.sleeping == 2 }
                g.clock.advance(by: .seconds(5 * 60))
                try await waitFor { g.github.removedRunners.count == n }
                g.clock.advance(by: .seconds(pause - 1))
                try await g.waitForPolls(3)
                #expect(g.jobBoots.count == n)
                g.clock.advance(by: .seconds(1))
                try await waitFor { g.jobBoots.count == n + 1 }
            }
            await g.shutDown()
        }

        /// GitHub's running count can lag the `JobStarted` in its own message.
        @Test func aJobStartedOnACountedRunnerStartsNoSecondWhileTheStatisticsLag() async throws {
            let g = try GitHubServed(maxVMs: 2) { $0.assignWithoutMessage([101]) }
            try await waitFor { g.jobBoots.count == 1 }
            let runner = try #require(g.github.runnerNames.first)
            g.github.push(
                [g.github.job("JobStarted", 101, runner: runner, name: "lint")],
                statistics: ["totalAssignedJobs": 1, "totalRunningJobs": 0])
            try await waitForAsync { await g.state().vms.first?.label == "app: lint" }
            try await g.waitForPolls(3)
            #expect(g.jobBoots.count == 1)
            #expect(g.github.runnerNames.count == 1)
            await g.shutDown()
        }

        @Test func aJobAssignedAfterACountedRunnerBootedTakesThatRunner() async throws {
            let g = try GitHubServed(maxVMs: 2) { $0.assignWithoutMessage([101]) }
            try await waitFor { g.jobBoots.count == 1 && g.clock.sleeping == 2 }
            g.github.push(
                [g.github.job("JobAssigned", 0, repo: "acme/web", name: "deploy", jobId: "aaaaaaaa-1111")],
                statistics: ["totalAssignedJobs": 1, "totalRunningJobs": 0])
            try await waitFor { g.github.count("DELETE", "/queue/1") == 1 }
            try await g.waitForPolls(3)
            #expect(g.jobBoots.count == 1)
            #expect(g.github.runnerNames.count == 1)

            let runner = try #require(g.github.runnerNames.first)
            var started = g.github.job("JobStarted", 0, runner: runner, jobId: "aaaaaaaa-1111")
            started["repositoryName"] = nil
            started["jobDisplayName"] = nil
            g.github.push([started], statistics: ["totalAssignedJobs": 1, "totalRunningJobs": 1])
            try await waitForAsync { await g.state().vms.first?.label == "web: deploy" }
            await g.shutDown()
        }

        @Test func aCountedRunnerWhoseJobStartsWithNoNameStopsReadingWaitingForAJob() async throws {
            let g = try GitHubServed(maxVMs: 2) { $0.assignWithoutMessage([101]) }
            try await waitFor { g.jobBoots.count == 1 && g.clock.sleeping == 2 }
            let runner = try #require(g.github.runnerNames.first)
            var started = g.github.job("JobStarted", 101, runner: runner)
            started["repositoryName"] = nil
            started["jobDisplayName"] = nil
            g.github.push([started])
            try await waitForAsync { await g.state().vms.first?.label == "?: ?" }
            await g.shutDown()
        }

        /// Measured: after 300 s the first batch replays the assignments and
        /// their take-backs while GitHub still counts the jobs.
        @Test func jobsTakenBackBeforeTheSessionButStillCountedGetCountedRunnersTheNewAssignmentsTake() async throws {
            let counts = ["totalAssignedJobs": 2, "totalRunningJobs": 0]
            let h = try GitHubServed(maxVMs: 4) {
                $0.sessionStatistics = counts
                $0.push(
                    [
                        $0.job("JobAssigned", 0, name: "one", jobId: "aaaaaaaa-1111"),
                        $0.job("JobAssigned", 0, name: "two", jobId: "bbbbbbbb-1111"),
                        Self.takeBack($0, "aaaaaaaa-1111", name: "one"), Self.takeBack($0, "bbbbbbbb-1111", name: "two"),
                    ], statistics: counts)
            }
            try await waitFor { h.jobBoots.count == 2 }
            try await h.waitForPolls(3)
            #expect(h.jobBoots.count == 2)
            #expect(await h.state().vms.map(\.label) == ["Waiting for a job", "Waiting for a job"])

            h.github.push(
                [
                    h.github.job("JobAssigned", 0, name: "one", jobId: "cccccccc-2222"),
                    h.github.job("JobAssigned", 0, name: "two", jobId: "dddddddd-2222"),
                ], statistics: counts)
            try await waitFor { h.github.count("DELETE", "/queue/2") == 1 }
            try await h.waitForPolls(3)
            #expect(h.jobBoots.count == 2)
            #expect(h.github.runnerNames.count == 2)
            await h.shutDown()
        }

        /// A count can be stale; an available job is really there.
        @Test func anAvailableJobGetsTheLastSlotBeforeACountedRunner() async throws {
            let g = try GitHubServed(maxVMs: 1) {
                $0.sessionStatistics = ["totalAssignedJobs": 1, "totalRunningJobs": 0]
                $0.push([$0.job("JobAvailable", 7, name: "lint")], statistics: ["totalAssignedJobs": 1, "totalRunningJobs": 0])
            }
            try await waitFor { g.jobBoots.count == 1 }
            try await g.waitForPolls(3)
            #expect(await g.state().vms.map(\.label) == ["app: lint"])
            #expect(g.github.runnerNames.count == 1)
            await g.shutDown()
        }

        @Test func twoScaleSetsWithCountedJobsShareTheSlots() async throws {
            let a = try StandInGitHub(), b = try StandInGitHub()
            a.assignWithoutMessage([101, 102])
            b.assignWithoutMessage([201, 202])
            let clock = ManualClock(), slots = FreeSlots(), logged = Logged()
            let schedulers = try [(a, "catflap-a"), (b, "catflap-b")].map { github, name in
                GitHubScheduler(
                    target: try github.target(name: name), token: github.pat, freeSlots: { slots.free(.linux) },
                    clock: clock, pollGap: .zero, memory: ScaleSetMemory(file: nil), log: { logged.add($0) })
            }
            let served = try Served(maxVMs: 2, schedulers: schedulers, clock: clock, slots: slots)
            try await waitFor { served.jobBoots.count == 2 }
            let (pa, pb) = (a.polls, b.polls)
            try await waitFor { a.polls >= pa + 3 && b.polls >= pb + 3 }
            #expect(served.jobBoots.count == 2)
            #expect(await served.state().vms.count == 2)
            await served.shutDown()
            a.stop()
            b.stop()
        }

        @Test func countsOutsideTheirRangeReadAsTheNearestBound() async throws {
            let g = try GitHubServed(maxVMs: 2)
            try await g.waitForPolls()
            g.github.push(
                [],
                statistics: [
                    "totalAssignedJobs": Int.max, "totalRunningJobs": -5, "totalAvailableJobs": Int.min,
                    "totalRegisteredRunners": 3, "totalIdleRunners": -1,
                ])
            try await waitFor { g.jobBoots.count == 2 }
            try await g.waitForPolls(3)
            #expect(g.jobBoots.count == 2)
            #expect(g.logged.lines.contains("github: statistics: 0 available, 1000 assigned, 0 running, 3 runners, 0 idle"))
            #expect(g.github.headers.last == "1000")

            let past = #"{"messageId":2,"messageType":"RunnerScaleSetJobMessages","body":"[]","statistics":{"totalAssignedJobs":1e30}}"#
            g.github.pushRaw(Data(past.utf8))
            try await waitFor { g.github.count("DELETE", "/queue/2") == 1 }
            #expect(g.logged.lines.contains("github: statistics: ? available, 1000 assigned, ? running, ? runners, ? idle"))
            await g.shutDown()
        }

        /// GitHub's JSON cannot carry NaN, but a count that is NaN must read as unknown, not trap.
        @Test func aCountThatIsNaNReadsAsUnknown() throws {
            let decoder = JSONDecoder()
            decoder.nonConformingFloatDecodingStrategy = .convertFromString(
                positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
            let s = try decoder.decode(Statistics.self, from: Data(#"{"totalAssignedJobs":"nan","totalRunningJobs":"inf"}"#.utf8))
            #expect(s.totalAssignedJobs == nil)
            #expect(s.totalRunningJobs == Statistics.most)
        }

        /// Not at once, so a VM that cannot boot is not booted in a loop.
        @Test func aCountedJobWhoseVMFailsToBootGetsAnotherAfterAPauseThatGrows() async throws {
            let g = try GitHubServed(engine: FakeEngine(hang: true, failBoots: [1, 2])) { $0.assignWithoutMessage([101]) }
            try await waitFor { g.jobBoots.count == 1 && g.github.removedRunners == [1] }
            try await g.waitForPolls(3)
            #expect(g.jobBoots.count == 1)
            g.clock.advance(by: .seconds(5))
            try await waitFor { g.jobBoots.count == 2 && g.github.removedRunners == [1, 2] }
            g.clock.advance(by: .seconds(5))
            try await g.waitForPolls(3)
            #expect(g.jobBoots.count == 2, "the second pause is twice the first")
            g.clock.advance(by: .seconds(5))
            try await waitFor { g.jobBoots.count == 3 }
            try await g.waitForPolls(3)
            #expect(g.jobBoots.count == 3, "booted: it waits for a job")
            await g.shutDown()
        }

        /// Seen live: the one working runner of the set kept starting jobs while the others failed at once.
        @Test func aJobStartingOnARunnerFromBeforeTheFailureDoesNotEndThePause() async throws {
            let g = try GitHubServed(maxVMs: 3, engine: FakeEngine(hang: true, failBoots: [2]))
            try await g.waitForPolls()
            g.github.push([g.github.job("JobAssigned", 101)])
            try await waitFor { g.jobBoots.count == 1 }
            let first = try #require(g.github.runnerNames.first)
            g.github.assignWithoutMessage([102])
            g.github.push([])
            try await waitFor { g.jobBoots.count == 2 && g.github.removedRunners.count == 1 }

            g.github.push([g.github.job("JobStarted", 101, runner: first)])
            try await g.waitForPolls(3)
            #expect(g.jobBoots.count == 2)
            g.clock.advance(by: .seconds(5))
            try await waitFor { g.jobBoots.count == 3 }
            await g.shutDown()
        }

        @Test func aCountedRunnerWhoseVMEndsWithNoJobIsStartedAgainAfterAPause() async throws {
            let g = try GitHubServed { $0.assignWithoutMessage([101]) }
            try await waitFor { g.jobBoots.count == 1 }
            try await g.endFirstJobVM()
            try await waitFor { g.github.removedRunners == [1] }
            try await g.waitForPolls(3)
            #expect(g.jobBoots.count == 1)
            g.clock.advance(by: .seconds(5))
            try await waitFor { g.jobBoots.count == 2 }
            await g.shutDown()
        }

        /// The next poll answer can be 50 s away.
        @Test func aCountedRunnerStartsAgainWhenItsPauseEndsWithNoPollAnswer() async throws {
            let g = try GitHubServed(hold: 60) {
                $0.assignWithoutMessage([101])
                $0.push([])
            }
            try await waitFor { g.jobBoots.count == 1 }
            try await g.endFirstJobVM()
            try await waitFor { g.github.removedRunners == [1] }
            g.clock.advance(by: .seconds(5))
            try await waitFor { g.jobBoots.count == 2 }
            await g.shutDown()
        }

        /// GitHub's counts can lag the batch, but a job GitHub only counts can take
        /// the place of ours in it. Holding a counted runner back would strand it.
        @Test func aJobOfOursEndsAndTheCountStaysForAJobNoMessageNamesAndACountedRunnerStarts() async throws {
            let counts = ["totalAssignedJobs": 1, "totalRunningJobs": 0]
            let g = try GitHubServed(maxVMs: 2)
            try await g.waitForPolls()
            g.github.push([g.github.job("JobAssigned", 101)], statistics: counts)
            try await waitFor { g.jobBoots.count == 1 && g.clock.sleeping == 2 }
            let runner = try #require(g.github.runnerNames.first)
            var completed = g.github.job("JobCompleted", 101, runner: runner)
            completed["result"] = "succeeded"
            g.github.push([g.github.job("JobStarted", 101, runner: runner), completed], statistics: counts)
            try await waitFor { g.jobBoots.count == 2 }
            #expect(g.logged.lines.contains("github: a job assigned to the set has no runner here; starting a counted runner"))
            await g.shutDown()
        }

        /// The pause's wake finds the pump in an acquire, and the acquire fails.
        @Test func aCountedRunnerStartsWhenItsPauseEndsDuringAnAcquireThatFails() async throws {
            let g = try GitHubServed(hold: 60) {
                $0.assignWithoutMessage([101])
                $0.push([])
            }
            try await waitFor { g.jobBoots.count == 1 }
            try await g.endFirstJobVM()
            try await waitFor { g.github.removedRunners == [1] }
            g.github.acquireStatus = 500
            g.github.acquireDelay = 1
            g.github.push([g.github.job("JobAvailable", 7)])
            try await waitFor { g.github.count("POST", "/acquirejobs") == 1 }
            g.clock.advance(by: .seconds(5))
            try await waitFor { g.jobBoots.count == 2 }
            await g.shutDown()
        }

        /// A VM once waited 5 minutes for no job and ended as Timeout.
        @Test func aVMWhoseRunnerGetsNoJobIsStoppedAtTheStartLimitAndNoneStartsAtOnceInItsPlace() async throws {
            let g = try GitHubServed()
            g.github.push([g.github.job("JobAssigned", 101)])
            try await waitFor { g.jobBoots.count == 1 && g.clock.sleeping == 2 }
            g.clock.advance(by: .seconds(5 * 60))
            try await waitForAsync { await g.state().recent.count == 1 }
            #expect(await g.state().recent.first?.ending == .outcome(.timedOut))
            // The stand-in counts the removal when it is asked; the line comes after its answer.
            try await waitFor { g.logged.lines.contains("github: removed runner 1: it took no job") }
            #expect(g.github.removedRunners == [1])
            g.github.push([])
            try await g.waitForPolls(3)
            #expect(g.jobBoots.count == 1, "the job is still in the statistics, and the next runner waits")
            await g.shutDown()
        }

        @Test func aRunnerThatEndsWithoutItsJobStartsNoVMInItsPlace() async throws {
            let g = try GitHubServed()
            g.github.push([g.github.job("JobAssigned", 101)])
            try await waitFor { g.jobBoots.count == 1 }
            try await g.endFirstJobVM()
            try await waitFor { g.github.removedRunners == [1] }
            try await g.waitForPolls(3)
            g.github.push([])
            try await g.waitForPolls(3)
            #expect(g.jobBoots.count == 1)
            await g.shutDown()
        }

        @Test func theStandardSettingsHandTheRunnerItsOneJobConfigAndDockerdNothing() async throws {
            let g = try GitHubServed()
            try await g.waitForPolls()
            g.github.push([g.github.job("JobAvailable", 41)])
            try await waitFor { g.jobBoots.first?.config.hasPrefix("catflap-config") == true }
            let name = try #require(g.github.runnerNames.first)
            let jit = Data("jit-for-\(name)".utf8).base64EncodedString()
            let seen = try runGuest(try commandOf(try #require(g.jobBoots.first).config), in: g.served.fixture.root)
            #expect(seen.status == 0)
            #expect(seen.runner.contains("ACTIONS_RUNNER_INPUT_JITCONFIG=\(jit)\n"), "\(seen.runner)")
            #expect(!seen.runner.contains("CATFLAP_OFFER"))
            // run.sh then passes a stop's TERM to the runner, which ends its job on GitHub.
            #expect(seen.runner.contains("RUNNER_MANUALLY_TRAP_SIG=1\n"))
            #expect(!seen.dockerd.contains("CATFLAP_OFFER") && !seen.dockerd.contains("ACTIONS_RUNNER_INPUT_JITCONFIG"))
            await g.shutDown()
        }

        @Test func stoppingRemovesTheRunnersOfRunningJobsThenClosesTheSession() async throws {
            let g = try GitHubServed()
            g.github.push([g.github.job("JobAssigned", 101), g.github.job("JobAssigned", 102)])
            try await waitFor { g.jobBoots.count == 2 }
            let runners = g.github.runnerNames
            g.github.push(zip([Int64(101), 102], runners).map { g.github.job("JobStarted", $0, runner: $1) })
            try await waitFor { g.github.count("DELETE", "/queue/2") == 1 }

            await g.served.shutDown()
            #expect(Set(g.github.removedRunners) == [1, 2])
            #expect(g.logged.lines.filter { $0.hasSuffix(": its VM was stopped during its job") }.count == 2)
            #expect(!g.github.isSessionOpen)
            #expect(g.logged.lines.last == "github: closed the session", "\(g.logged.lines)")
            let requests = g.github.requests
            let close = try #require(requests.lastIndex { $0.method == "DELETE" && $0.path.contains("/sessions/") })
            #expect(requests[..<close].filter { $0.path.contains("/agents/") }.count == 2, "the runners go before the session")
            g.github.stop()
        }

        @Test func stopJobRemovesTheRunnerSoGitHubEndsTheJob() async throws {
            let g = try GitHubServed()
            g.github.push([g.github.job("JobAssigned", 101)])
            try await waitFor { g.jobBoots.count == 1 }
            let runner = try #require(g.github.runnerNames.first)
            g.github.push([g.github.job("JobStarted", 101, runner: runner)])
            try await waitFor { g.github.count("DELETE", "/queue/2") == 1 }
            let vm = try #require(await g.state().vms.first?.id)
            await g.served.dispatcher.stop(vm)
            try await waitFor { g.logged.lines.contains("github: removed runner 1: its VM was stopped during its job") }
            #expect(g.github.removedRunners == [1])
            #expect(g.github.isSessionOpen)
            await g.shutDown()
        }

        @Test func aRunnerWhoseJobCompletedIsNotRemovedAtStop() async throws {
            let g = try GitHubServed()
            g.github.push([g.github.job("JobAssigned", 101)])
            try await waitFor { g.jobBoots.count == 1 }
            let runner = try #require(g.github.runnerNames.first)
            g.github.push([g.github.job("JobStarted", 101, runner: runner), g.github.job("JobCompleted", 101, runner: runner)])
            try await waitFor { g.github.count("DELETE", "/queue/2") == 1 }
            await g.served.shutDown()
            #expect(g.github.removedRunners.isEmpty)
            #expect(!g.github.isSessionOpen)
            g.github.stop()
        }

        /// A short job: both messages come after its VM ended, for another job than the runner was made for.
        @Test func aFailedJobWhoseMessagesComeAfterItsVMsEndReadsAsFailedUnderItsOwnName() async throws {
            let g = try GitHubServed()
            g.github.push([g.github.job("JobAssigned", 101)])
            try await waitFor { g.jobBoots.count == 1 && g.clock.sleeping == 2 }
            let runner = try #require(g.github.runnerNames.first)
            g.served.engine.exit(try #require(g.served.engine.boots.firstIndex { $0.mode == "run" }))
            try await waitFor { g.clock.sleeping(due: Dispatcher<ManualClock>.resultWait) == 1 }
            var completed = g.github.job("JobCompleted", 102, runner: runner, name: "lint")
            completed["result"] = "failed"
            g.github.push([g.github.job("JobStarted", 102, runner: runner, name: "lint"), completed])
            try await waitForAsync { await g.state().recent.count == 1 }
            let ended = await g.state().recent.first
            #expect(ended?.ending == .jobFailed && ended?.label == "app: lint")
            #expect(g.github.removedRunners.isEmpty, "it took a job")
            await g.shutDown()
        }

        @Test func aRunnerThatStartedAJobAndEndedStartsNoNewVM() async throws {
            let g = try GitHubServed()
            g.github.push([g.github.job("JobAssigned", 101)])
            try await waitFor { g.jobBoots.count == 1 }
            let runner = try #require(g.github.runnerNames.first)
            g.github.push([g.github.job("JobStarted", 101, runner: runner)])
            try await waitFor { g.github.count("DELETE", "/queue/2") == 1 }
            // It ends before GitHub says the job completed.
            try await g.endFirstJobVM()
            try await waitForAsync { await g.state().recent.count == 1 }
            try await g.waitForPolls(3)
            #expect(g.jobBoots.count == 1)
            #expect(g.github.removedRunners.isEmpty)
            await g.shutDown()
        }

        @Test(arguments: ["", "export 'CATFLAP_OFFER=@@not-base64@@'\n"])
        func theRunnerCommandWithoutAnOfferThatDecodesFailsAndStartsNothing(offer: String) async throws {
            let f = try Fixture()
            defer { f.remove() }
            let seen = try runGuest(
                offer + "exec '/usr/local/bin/catflap-with-docker' '/home/runner/run.sh'\n", in: f.root)
            #expect(seen.status == 125)
            #expect(seen.output.contains("catflap: ") && seen.output.contains("CATFLAP_OFFER"), "\(seen.output)")
            #expect(!seen.output.contains("@@"))
            #expect(seen.runner.isEmpty && seen.dockerd.isEmpty)
        }

        @Test func stoppingServeClosesTheSessionAndKeepsTheScaleSet() async throws {
            let g = try GitHubServed()
            try await g.waitForPolls()
            #expect(g.github.isSessionOpen)
            await g.served.shutDown()
            #expect(!g.github.isSessionOpen)
            #expect(g.github.count("DELETE", "/runnerscalesets/7") == 0)
            g.github.stop()
        }

        @Test func stoppingServeClosesTheSessionEvenRightAfterAFailedRenewal() async throws {
            let g = try GitHubServed()
            try await g.waitForPolls()
            g.clock.advance(by: GitHubScheduler<ManualClock>.renewGap)
            // The next admin call gets a 401, and the renewal it sets off fails.
            g.github.revokeAdminTokens()
            g.github.failedRegistrations = 1
            g.github.push([g.github.job("JobAvailable", 1)])
            try await waitFor { g.lines.contains { $0.contains("get a registration token") } }
            #expect(g.github.isSessionOpen)
            await g.served.shutDown()
            #expect(!g.github.isSessionOpen)
            g.github.stop()
        }

        @Test func aScaleSetIsCreatedOnceWithItsNameAndTheSharedLabel() async throws {
            let g = try GitHubServed(name: "catflap-mac")
            try await g.waitForPolls()
            let created = try #require(g.github.requests.first { $0.method == "POST" && $0.path.hasSuffix("runnerscalesets") })
            let body = try #require(try JSONSerialization.jsonObject(with: created.body) as? [String: Any])
            #expect(body["name"] as? String == "catflap-mac")
            #expect(
                (body["labels"] as? [[String: String]])
                    == [["name": "catflap-mac", "type": "System"], ["name": "catflap-linux", "type": "System"]])
            #expect(g.github.requests.first { $0.method == "GET" && $0.path.hasSuffix("runnerscalesets") }?.query["name"] == "catflap-mac")
            #expect(g.lines.contains("github: created the scale set catflap-mac with catflap-mac, catflap-linux"))
            await g.served.shutDown()
            #expect(g.github.createdLabels.count == 1)
            g.github.stop()
        }

        @Test func aScaleSetWithOtherLabelsIsDeletedAndCreatedAgainBeforeTheSessionOpens() async throws {
            let g = try GitHubServed(name: "catflap-mac", createdHere: true) { $0.existingScaleSet(labels: ["catflap-mac"]) }
            try await g.waitForPolls()
            let calls = g.github.requests.map { "\($0.method) \($0.path)" }
            let deleted = try #require(calls.firstIndex(of: "DELETE /as/_apis/runtime/runnerscalesets/7"))
            let created = try #require(calls.firstIndex(of: "POST /as/_apis/runtime/runnerscalesets"))
            let opened = try #require(calls.firstIndex(of: "POST /as/_apis/runtime/runnerscalesets/8/sessions"))
            #expect(deleted < created && created < opened)
            #expect(g.github.createdLabels == [["catflap-mac", "catflap-linux"]])
            #expect(
                g.lines.filter { $0.contains("scale set") }
                    == [
                        "github: the scale set catflap-mac has other labels; deleting it",
                        "github: created the scale set catflap-mac with catflap-mac, catflap-linux",
                    ])
            await g.shutDown()
        }

        @Test func aScaleSetIsCreatedWithTheLabelsItAccepts() async throws {
            let g = try GitHubServed(name: "my-mac", accepts: ["fast", "catflap", "Fast"])
            try await g.waitForPolls()
            #expect(g.github.createdLabels == [["my-mac", "fast", "catflap"]])
            #expect(g.lines.contains("github: created the scale set my-mac with my-mac, fast, catflap"))
            await g.shutDown()
        }

        @Test(arguments: ["Default", "default"])
        func theDefaultGroupTakesNoLookup(group: String) async throws {
            let g = try GitHubServed(name: "my-mac", group: group)
            try await g.waitForPolls()
            #expect(g.github.count("GET", "/runnergroups/") == 0)
            #expect(g.github.requests.first { $0.path.hasSuffix("/runnerscalesets") }?.query["runnerGroupId"] == "1")
            #expect(g.github.createdGroups == [1])
            await g.shutDown()
        }

        @Test func aNamedGroupIsLookedUpAndTheSetFoundAndCreatedInIt() async throws {
            let g = try GitHubServed(name: "my-mac", group: "Mac + VMs") { $0.runnerGroups = ["Mac + VMs": 3] }
            try await waitForAsync { await g.state().connections == [.connected] }
            #expect(g.github.requests.first { $0.path.hasSuffix("/runnergroups/") }?.query["groupName"] == "Mac + VMs")
            #expect(g.github.requests.first { $0.path.hasSuffix("/runnerscalesets") }?.query["runnerGroupId"] == "3")
            #expect(g.github.createdGroups == [3])
            await g.shutDown()
        }

        @Test func anUnknownGroupIsAProblemAndNoOtherGroupIsUsed() async throws {
            let g = try GitHubServed(name: "my-mac", group: "Public") { $0.runnerGroups = ["Public repos": 3] }
            try await waitForAsync { await g.state().connections == [.notConnected("acme: no runner group Public")] }
            #expect(g.github.count("GET", "/runnerscalesets") == 0)
            #expect(g.github.createdGroups.isEmpty)
            #expect(g.github.count("POST", "/sessions") == 0)
            #expect(
                g.lines.contains {
                    $0.hasPrefix("github: no runner group Public on GitHub; create it or change Group in Settings; trying again")
                }, "\(g.lines)")
            await g.shutDown()
        }

        /// No answer but one group of exactly the typed name is used.
        @Test(arguments: [
            (200, #"{"count": 1, "value": [{"id": 3, "name": "public"}]}"#, "no runner group Public"),
            (200, #"{"count": 2, "value": [{"id": 3, "name": "Public"}, {"id": 4, "name": "public"}]}"#, "more than one runner group Public"),
            (200, #"{"count": 1, "value": [{"id": 0, "name": "Public"}]}"#, "unusable answer"),
            (200, #"{"count": 1, "value": []}"#, "unusable answer"),
            (403, "{}", "HTTP 403"),
        ])
        func aGroupAnswerThatIsNotExactlyTheNamedGroupIsRefused(status: Int, body: String, problem: String) async throws {
            let json = try JSONSerialization.jsonObject(with: Data(body.utf8))
            let g = try GitHubServed(name: "my-mac", group: "Public") { $0.runnerGroupAnswer = (status, json) }
            try await waitForAsync { await g.state().connections == [.notConnected("acme: \(problem)")] }
            #expect(g.github.count("GET", "/runnerscalesets") == 0)
            #expect(g.github.createdGroups.isEmpty)
            await g.shutDown()
        }

        /// A name is unique only within a group: the set left behind would keep taking jobs with no session.
        @Test func aSetCatflapCreatedIsDeletedWhenItsGroupChanges() async throws {
            let github = try StandInGitHub()
            defer { github.stop() }
            github.runnerGroups = ["Public": 3]
            let memory = ScaleSetMemory(file: nil), clock = ManualClock(), logged = Logged()
            for group in ["Default", "Public"] {
                let scheduler = GitHubScheduler(
                    target: try github.target(name: "my-mac", group: group), token: github.pat, freeSlots: { 1 },
                    clock: clock, pollGap: .zero, memory: memory, log: { logged.add($0) })
                let run = Task { await scheduler.run { _ in } }
                try await waitFor { github.isSessionOpen }
                run.cancel()
                await run.value
            }
            #expect(github.count("DELETE", "/runnerscalesets/7") == 1)
            #expect(github.createdGroups == [1, 3])
            #expect(github.setGroups == [8: 3])
            #expect(logged.lines.contains("github: deleted the scale set my-mac Catflap created in another runner group"))
        }

        /// The new group already has a set of the name, adopted or kept: the old one still goes.
        @Test(arguments: [["my-mac", "catflap-linux"], nil] as [[String]?])
        func aSetCatflapCreatedIsDeletedWhenTheNewGroupHasOne(labels: [String]?) async throws {
            let memory = ScaleSetMemory(file: nil)
            try memory.remember(7, for: GitHubTarget(options: ["organization": "acme", "name": "my-mac"], guest: .linux, accepts: []))
            let g = try GitHubServed(name: "my-mac", group: "Public", memory: memory) {
                $0.runnerGroups = ["Public": 3]
                $0.existingScaleSet(labels: ["my-mac", "catflap-linux"], group: 1)
                $0.existingScaleSet(labels: labels, group: 3)
            }
            try await waitForAsync { await g.state().connections == [.connected] }
            #expect(g.github.count("DELETE", "/runnerscalesets/7") == 1)
            #expect(g.github.createdGroups.isEmpty)
            #expect(g.github.setGroups == [8: 3])
            #expect(g.memory.id(for: g.target) == (labels == nil ? nil : 8))
            await g.shutDown()
        }

        @Test func anUnknownGroupLeavesTheRememberedSetAlone() async throws {
            let memory = ScaleSetMemory(file: nil)
            try memory.remember(7, for: GitHubTarget(options: ["organization": "acme", "name": "my-mac"], guest: .linux, accepts: []))
            let g = try GitHubServed(name: "my-mac", group: "Public", memory: memory) {
                $0.existingScaleSet(labels: ["my-mac", "catflap-linux"])
            }
            try await waitForAsync { await g.state().connections == [.notConnected("acme: no runner group Public")] }
            #expect(g.github.count("DELETE", "/runnerscalesets/7") == 0)
            #expect(g.github.setGroups == [7: 1])
            await g.shutDown()
        }

        @Test(arguments: [403, 500])
        func aFailedDeleteOfTheOldSetCreatesNothing(status: Int) async throws {
            let memory = ScaleSetMemory(file: nil)
            try memory.remember(7, for: GitHubTarget(options: ["organization": "acme", "name": "my-mac"], guest: .linux, accepts: []))
            let g = try GitHubServed(name: "my-mac", group: "Public", memory: memory) {
                $0.runnerGroups = ["Public": 3]
                $0.existingScaleSet(labels: ["my-mac", "catflap-linux"])
                $0.deleteStatus = status
            }
            try await waitForAsync { await g.state().connections == [.notConnected("acme: HTTP \(status)")] }
            #expect(g.github.createdGroups.isEmpty)
            #expect(g.github.count("POST", "/sessions") == 0)
            await g.shutDown()
        }

        /// Another fleet's set may have this name in another group.
        @Test func aSetInAnotherGroupThatCatflapDidNotCreateIsLeftAlone() async throws {
            let g = try GitHubServed(name: "my-mac", group: "Public") {
                $0.runnerGroups = ["Public": 3]
                $0.existingScaleSet(labels: ["my-mac", "catflap-linux"], group: 1)
            }
            try await waitForAsync { await g.state().connections == [.connected] }
            #expect(g.github.count("DELETE", "/runnerscalesets/7") == 0)
            #expect(g.github.createdGroups == [3])
            #expect(g.github.setGroups == [7: 1, 8: 3])
            await g.shutDown()
        }

        /// Gone already: someone deleted it after the find.
        @Test func aScaleSetDeleteAnswered404CountsAsDeleted() async throws {
            let g = try GitHubServed(name: "catflap-mac", createdHere: true) {
                $0.existingScaleSet(labels: ["catflap-mac"])
                $0.deleteStatus = 404
            }
            try await g.waitForPolls()
            #expect(g.github.createdLabels == [["catflap-mac", "catflap-linux"]])
            await g.shutDown()
        }

        @Test func aScaleSetDeleteThatFailsFailsTheStartAndCreatesNothing() async throws {
            let g = try GitHubServed(name: "catflap-mac", createdHere: true) {
                $0.existingScaleSet(labels: ["catflap-mac"])
                $0.deleteStatus = 500
            }
            try await waitForAsync { await g.state().connections == [.notConnected("acme: HTTP 500")] }
            #expect(g.github.createdLabels.isEmpty)
            #expect(g.github.count("POST", "/sessions") == 0)
            await g.shutDown()
        }

        @Test func aCreateThatFailsAfterADeleteLeavesTheNextStartToCreateTheSet() async throws {
            let g = try GitHubServed(name: "catflap-mac", createdHere: true) {
                $0.existingScaleSet(labels: ["catflap-mac"])
                $0.failedCreates = 1
            }
            try await waitForAsync { await g.state().connections == [.notConnected("acme: HTTP 500")] }
            #expect(g.github.count("POST", "/sessions") == 0)
            g.clock.advance(by: .seconds(120))
            try await waitForAsync { await g.state().connections == [.connected] }
            #expect(g.github.count("DELETE", "/runnerscalesets/7") == 1)
            #expect(g.github.createdLabels == [["catflap-mac", "catflap-linux"], ["catflap-mac", "catflap-linux"]])
            await g.shutDown()
        }

        @Test(arguments: [["CATFLAP-LINUX", "catflap-mac"], [], nil])
        func aScaleSetWithTheWantedLabelsOrNoneListedIsKept(labels: [String]?) async throws {
            let g = try GitHubServed(name: "catflap-mac") { $0.existingScaleSet(labels: labels) }
            try await g.waitForPolls()
            #expect(g.github.count("DELETE", "/runnerscalesets/7") == 0)
            #expect(g.github.createdLabels.isEmpty)
            await g.shutDown()
        }

        @Test(arguments: [[], nil] as [[String]?])
        func aScaleSetListedWithNoLabelsIsKeptAndNotCountedAsCreated(labels: [String]?) async throws {
            let g = try GitHubServed(name: "catflap-mac") { $0.existingScaleSet(labels: labels) }
            try await waitForAsync { await g.state().connections == [.connected] }
            #expect(g.memory.id(for: g.target) == nil)
            await g.shutDown()
        }

        @Test func aCorruptMemoryFileReadsAsEmptyAndDeletesNoScaleSet() async throws {
            let f = try Fixture()
            defer { f.remove() }
            let file = f.root.appending(path: "scale-sets.json")
            try Data(#"{"acme/catflap-mac":7"#.utf8).write(to: file)
            let g = try GitHubServed(name: "catflap-mac", memory: ScaleSetMemory(file: file)) {
                $0.existingScaleSet(labels: ["catflap-mac"])
            }
            #expect(g.memory.id(for: g.target) == nil)
            try await waitForAsync { await g.state().connections == [.notConnected("acme: scale set name catflap-mac in use")] }
            #expect(g.github.count("DELETE", "/runnerscalesets/7") == 0)
            await g.shutDown()
        }

        /// Another fleet's set, or another Mac's, may have this name.
        @Test func aScaleSetCatflapDidNotCreateIsNeverDeleted() async throws {
            let g = try GitHubServed(name: "catflap-mac") { $0.existingScaleSet(labels: ["catflap-mac"]) }
            try await waitForAsync { await g.state().connections == [.notConnected("acme: scale set name catflap-mac in use")] }
            #expect(g.github.count("DELETE", "/runnerscalesets/7") == 0)
            #expect(g.github.createdLabels.isEmpty)
            #expect(g.github.count("POST", "/sessions") == 0)
            #expect(
                g.lines.contains {
                    $0.hasPrefix(
                        "github: the scale set catflap-mac has other labels and Catflap did not create it; "
                            + "delete it on GitHub or pick another name")
                }, "\(g.lines)")
            await g.shutDown()
        }

        /// A set Catflap created, or found with its labels as after an update, is its own to delete.
        @Test(arguments: [false, true])
        func aScaleSetCatflapCreatedOrFoundWithItsLabelsIsDeletedWhenTheLabelsChange(found: Bool) async throws {
            let github = try StandInGitHub()
            defer { github.stop() }
            if found { github.existingScaleSet(labels: ["catflap-mac", "catflap-linux"]) }
            let memory = ScaleSetMemory(file: nil), clock = ManualClock(), logged = Logged()
            for accepts in [["catflap-linux"], ["fast"]] {
                let scheduler = GitHubScheduler(
                    target: try github.target(name: "catflap-mac", accepts: accepts), token: github.pat, freeSlots: { 1 },
                    clock: clock, pollGap: .zero, memory: memory, log: { logged.add($0) })
                let run = Task { await scheduler.run { _ in } }
                try await waitFor { github.isSessionOpen }
                run.cancel()
                await run.value
            }
            #expect(github.count("DELETE", "/runnerscalesets/7") == 1)
            #expect(github.createdLabels.suffix(1) == [["catflap-mac", "fast"]])
        }

        @Test func theScaleSetsCatflapCreatedAreKeptInAFile() throws {
            let f = try Fixture()
            defer { f.remove() }
            let file = f.root.appending(path: "Catflap/scale-sets.json")
            let target = try GitHubTarget(options: ["organization": "acme", "name": "my-mac"], guest: .linux, accepts: [])
            try ScaleSetMemory(file: file).remember(12, for: target)
            #expect(ScaleSetMemory(file: file).id(for: target) == 12)
            try ScaleSetMemory(file: file).remember(nil, for: target)
            #expect(ScaleSetMemory(file: file).id(for: target) == nil)
        }

        @Test func rememberCallsAtOnceOnOneMemoryLoseNoEntry() async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "catflap-test-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appending(path: "Catflap/scale-sets.json")
            let memory = ScaleSetMemory(file: file)
            let targets = try (1...20).map {
                try GitHubTarget(options: ["organization": "acme", "name": "mac\($0)"], guest: .linux, accepts: [])
            }
            try await withThrowingTaskGroup(of: Void.self) { group in
                for (i, target) in targets.enumerated() { group.addTask { try memory.remember(i + 1, for: target) } }
                try await group.waitForAll()
            }
            let restarted = ScaleSetMemory(file: file)
            #expect(targets.map { restarted.id(for: $0) } == Array(1...20))
        }

        /// A set it could not write down is not its own after a restart, so it is never deleted.
        @Test func aSetWhoseWriteFailsIsNotKnownAfterARestart() throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "catflap-test-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let folder = root.appending(path: "Catflap")
            let file = folder.appending(path: "scale-sets.json")
            let old = try GitHubTarget(options: ["organization": "acme", "name": "old"], guest: .linux, accepts: [])
            let new = try GitHubTarget(options: ["organization": "acme", "name": "new"], guest: .linux, accepts: [])
            try ScaleSetMemory(file: file).remember(5, for: old)
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
            #expect(throws: (any Error).self) { try ScaleSetMemory(file: file).remember(12, for: new) }
            let restarted = ScaleSetMemory(file: file)
            #expect(restarted.id(for: new) == nil)
            #expect(restarted.id(for: old) == 5)
        }

        /// The header is the jobs the set can hold now: GitHub holds the rest for other sets.
        @Test func theCapacityHeaderIsTheSetsJobsAndTheFreeSlots() async throws {
            let g = try GitHubServed(maxVMs: 1)
            func header() -> String? { g.github.requests.last { $0.path == "/queue" }?.headers["x-scalesetmaxcapacity"] }
            try await g.waitForPolls()
            #expect(header() == "1")

            g.github.push([g.github.job("JobAvailable", 1)])
            try await waitFor { g.jobBoots.count == 1 && g.clock.sleeping == 2 }
            try await g.waitForPolls()
            #expect(header() == "1", "its own job")

            // The job is over, and its VM holds the slot for the grace.
            let runner = try #require(g.github.runnerNames.first)
            g.github.push([g.github.job("JobStarted", 1, runner: runner), g.github.job("JobCompleted", 1, runner: runner)])
            try await waitFor { g.clock.sleeping == 3 }
            try await g.waitForPolls()
            #expect(header() == "0")

            g.clock.advance(by: Dispatcher<ManualClock>.doneGrace)
            try await waitForAsync { await g.state().vms.isEmpty }
            try await g.waitForPolls()
            #expect(header() == "1")

            await g.served.dispatcher.setPaused(true)
            try await g.waitForPolls()
            #expect(header() == "0", "a paused Mac takes no job")
            await g.shutDown()
        }

        @Test func aJobAssignedWithNoRunnerYetCountsInTheCapacityHeader() async throws {
            let g = try GitHubServed(maxVMs: 1)
            func header() -> String? { g.github.requests.last { $0.path == "/queue" }?.headers["x-scalesetmaxcapacity"] }
            g.github.push([g.github.job("JobAvailable", 1)])
            try await waitFor { g.jobBoots.count == 1 && g.clock.sleeping == 2 }
            g.github.push([g.github.job("JobAssigned", 2)])
            try await waitFor { g.lines.contains { $0.contains("job 2 waits") } }
            try await g.waitForPolls()
            #expect(header() == "2", "its runner's job and the one waiting for a slot")
            await g.shutDown()
        }
    }
}

@Suite struct GitHubSettingsTests {
    /// Without the dispatcher: an offer handed over whose VM never ends.
    @Test func aStopRemovesTheRunnersOfVMsThatDoNotEndInTimeAndClosesTheSession() async throws {
        let github = try StandInGitHub()
        defer { github.stop() }
        github.push([github.job("JobAssigned", 101)])
        let clock = ManualClock(), logged = Logged()
        let scheduler = GitHubScheduler(
            target: try github.target(), token: github.pat, freeSlots: { 2 }, clock: clock, pollGap: .zero,
            memory: ScaleSetMemory(file: nil), log: { logged.add($0) })
        let run = Task { await scheduler.run { _ in } }
        _ = try await scheduler.nextOffer()
        run.cancel()
        try await waitFor { logged.lines.contains("github: stopping: waiting for 1 VM to end") }
        #expect(github.isSessionOpen)
        try await waitFor { clock.sleeping == 1 }
        clock.advance(by: GitHubScheduler<ManualClock>.stopWait)
        await run.value
        #expect(logged.lines.contains("github: stopping: 1 VM has not ended after 5.0 seconds; removing their runners"))
        #expect(github.removedRunners == [1])
        #expect(!github.isSessionOpen)
    }

    @Test func aScaleSetCarriesItsNameThenWhatItAcceptsEachOnceCaseAside() throws {
        func labels(_ name: String, _ accepts: [String]) throws -> [String] {
            try GitHubTarget(options: ["organization": "acme", "name": name], guest: .linux, accepts: accepts).labels
        }
        #expect(try labels("my-mac", ["catflap-linux"]) == ["my-mac", "catflap-linux"])
        #expect(try labels("my-mac", ["fast", "catflap"]) == ["my-mac", "fast", "catflap"])
        #expect(try labels("my-mac", []) == ["my-mac"], "an empty field means the name only")
        #expect(try labels("Catflap-Linux", ["catflap-linux"]) == ["Catflap-Linux"])
        #expect(try labels("my-mac", ["fast", "Fast", "My-Mac"]) == ["my-mac", "fast"])
    }

    @Test func aLabelIsWhatARCsChartTakesWithNoSpace() throws {
        for good in ["self-hosted", "a", "ünïcode", String(repeating: "a", count: 255), "x/y:z,1"] {
            #expect(GitHubTarget.isLabel(good), "\(good)")
        }
        for bad in [
            "", String(repeating: "a", count: 256), String(repeating: "é", count: 128), "a b", "a\tb", "a\u{7}",
            "a\u{200B}b", "\u{200E}x", "a\u{202E}b", "\u{FEFF}x", "a\u{2060}", "a\u{A0}b", "a\u{2028}b",
        ] {
            #expect(!GitHubTarget.isLabel(bad), "\(bad)")
            #expect(throws: CatflapError.self, "\(bad)") {
                try GitHubTarget(options: ["organization": "acme", "name": "mac"], guest: .linux, accepts: ["ok", bad])
            }
        }
    }

    @Test func onlyAnOrganizationsNameAndAPlainNameAreTaken() throws {
        let org = try GitHubTarget(options: ["organization": "acme", "name": "mac"], guest: .linux, accepts: [])
        #expect(org.registrationTokenPath == "orgs/acme/actions/runners/registration-token")
        #expect(org.url == "https://github.com/acme")
        for bad in [
            ["organization": "https://github.com/acme", "name": "mac"], ["organization": "acme/app", "name": "mac"],
            ["organization": "../x", "name": "mac"], ["organization": "acme.io", "name": "mac"],
            ["organization": "acme", "name": "a b"], ["organization": "acme", "name": "-x"],
            ["organization": "acme"], ["organization": "acme", "name": "mac", "token": "x"],
            ["url": "https://github.com/acme", "name": "mac"],
        ] {
            #expect(throws: CatflapError.self, "\(bad)") { try GitHubTarget(options: bad, guest: .linux, accepts: []) }
        }
    }

    @Test func onlyTheActionsServiceMayGetAToken() throws {
        let hosts = try GitHubHosts.github()
        for good in [
            "https://pipelinesghubeus6.actions.githubusercontent.com/abc/", "https://broker.actions.githubusercontent.com/q",
            "https://Pipelines.Actions.GitHubUserContent.com/", "https://x.actions.githubusercontent.com:443/",
        ] {
            #expect(hosts.allowsService(try #require(URL(string: good))), "\(good)")
        }
        for bad in [
            "https://evil.example/", "https://127.0.0.1/", "https://10.0.0.1/", "https://169.254.169.254/",
            "https://[::1]/", "http://pipelines.actions.githubusercontent.com/",
            "https://user:pw@pipelines.actions.githubusercontent.com/", "https://user@pipelines.actions.githubusercontent.com/",
            "https://actions.githubusercontent.com.evil.example/", "https://evilactions.githubusercontent.com/",
            "https://actions.githubusercontent.com/", "https://x.actions.githubusercontent.com:8443/",
            "https://x.actions.githubusercontent.com./", "https://api.github.com/",
        ] {
            #expect(!hosts.allowsService(try #require(URL(string: bad))), "\(bad)")
            if !bad.hasPrefix("https://api.github.com") {
                #expect(!hosts.allows(try #require(URL(string: bad))), "\(bad)")
            }
        }
        #expect(hosts.allows(try #require(URL(string: "https://api.github.com/orgs/x"))))
        for bad in ["http://api.github.com/", "https://api.github.com.evil.example/", "https://u@api.github.com/"] {
            #expect(!hosts.allows(try #require(URL(string: bad))), "\(bad)")
        }
    }

    @Test func aRequestToAnUnlistedAddressIsNeverSent() async throws {
        let standIn = try StandInGitHub()
        defer { standIn.stop() }
        let http = GitHubHTTP(hosts: try .github())
        for address in ["\(standIn.api.absoluteString)/queue", "https://127.0.0.1:\(standIn.port)/queue"] {
            await #expect(throws: GitHubError(step: "read messages: refused the host 127.0.0.1", status: nil)) {
                try await http.send("GET", try #require(URL(string: address)), headers: [:], step: "read messages")
            }
        }
        #expect(standIn.requests.isEmpty)
    }

    @Test func aTokenIsOneLineOfTokenCharacters() throws {
        #expect(try readGitHubToken(Data("github_pat_ABCDEFGHIJKLMNOPQRSTUV0123\n".utf8)) == "github_pat_ABCDEFGHIJKLMNOPQRSTUV0123")
        for bad in ["", "short", "github_pat_ABCDEFGHIJKLMNOPQRSTUV\r\nX-Evil: 1", String(repeating: "a", count: 2000)] {
            #expect(throws: CatflapError.self) { try readGitHubToken(Data(bad.utf8)) }
        }
    }
}

func waitForAsync(_ condition: () async -> Bool) async throws {
    for _ in 0..<150 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(100))
    }
    Issue.record("condition not met in 15s")
}

/// The written bytes of every file under `root`. Disks are sparse, so only
/// their data regions are read.
func allFiles(under root: URL) throws -> [Data] {
    guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }
    return walk.compactMap { item -> Data? in
        guard let url = item as? URL else { return nil }
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var out = Data()
        var offset: off_t = 0
        while true {
            let start = lseek(fd, offset, SEEK_DATA)
            guard start >= 0 else { break }
            let end = lseek(fd, start, SEEK_HOLE)
            guard end > start else { break }
            var buf = [UInt8](repeating: 0, count: Int(min(end - start, 1 << 24)))
            let n = pread(fd, &buf, buf.count, start)
            guard n > 0 else { break }
            out.append(contentsOf: buf.prefix(n))
            offset = start + off_t(n)
        }
        return out
    }
}


/// Runs a job VM's command as the guest would, with the actions-runner setup's
/// `catflap-with-docker` and stand-ins for dockerd, docker, runuser and the
/// runner. Returns its exit status and output, and the environment the
/// runner and dockerd each got.
func runGuest(_ command: String, in root: URL) throws -> (
    status: Int32, output: String, runner: String, dockerd: String
) {
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let setup = try String(contentsOf: repo.appending(path: "setup/actions-runner.sh"), encoding: .utf8)
    guard let start = setup.range(of: "cat >/usr/local/bin/catflap-with-docker <<'SCRIPT'\n"),
        let end = setup.range(of: "\nSCRIPT\n", range: start.upperBound..<setup.endIndex)
    else { throw CatflapError("no catflap-with-docker in the setup script") }
    let dir = root.appending(path: "guest-\(UUID().uuidString)")
    let bin = dir.appending(path: "bin")
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    let d = dir.path
    let files = [
        "bin/catflap-with-docker": String(setup[start.upperBound..<end.lowerBound])
            .replacingOccurrences(of: "/var/log/dockerd.log", with: "\(d)/dockerd.log")
            .replacingOccurrences(of: "cd /home/runner", with: "cd '\(d)'"),
        "bin/dockerd": "#!/bin/sh\nenv >'\(d)/dockerd.env'\n",
        "bin/docker": "#!/bin/sh\n[ -f '\(d)/dockerd.env' ]\n",
        // setpriv --reuid=runner --regid=runner --init-groups -- COMMAND...
        "bin/setpriv": "#!/bin/sh\nshift 4\nexec \"$@\"\n",
        "run.sh": "#!/bin/sh\nenv >'\(d)/runner.env'\n",
        "command": command.replacingOccurrences(of: "/usr/local/bin/", with: "\(d)/bin/")
            .replacingOccurrences(of: "/home/runner/run.sh", with: "\(d)/run.sh"),
    ]
    for (path, text) in files {
        let url = dir.appending(path: path)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
    let sh = Process()
    sh.executableURL = URL(fileURLWithPath: "/bin/sh")
    sh.arguments = [dir.appending(path: "command").path]
    sh.environment = ["PATH": "\(bin.path):/usr/bin:/bin"]
    let out = Pipe()
    sh.standardOutput = out
    sh.standardError = out
    try sh.run()
    let output = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    sh.waitUntilExit()
    let read = { (name: String) in (try? String(contentsOf: dir.appending(path: name), encoding: .utf8)) ?? "" }
    return (sh.terminationStatus, output, read("runner.env"), read("dockerd.env"))
}

/// The command a job VM runs, from its config disk.
func commandOf(_ configDisk: String) throws -> String {
    let lines = configDisk.split(separator: "\n", maxSplits: 2, omittingEmptySubsequences: false)
    guard lines.count == 3, let n = Int(lines[1]) else { throw CatflapError("not a config disk") }
    return String(decoding: Data(lines[2].utf8).prefix(n), as: UTF8.self)
}
