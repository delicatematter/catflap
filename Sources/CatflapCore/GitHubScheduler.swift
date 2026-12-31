import CatflapShared
import Foundation

/// Takes GitHub Actions jobs through a runner scale set, one VM and one-job
/// runner config per job: one a message names, or a counted runner for one
/// only the statistics show. See docs/architecture/github.md.
public actor GitHubScheduler<C: Clock>: Scheduler where C.Duration == Duration {
    /// Jobs remembered with no runner, of each kind.
    static var maxWaiting: Int { 100 }
    /// How long a stop waits for the VMs to end before it removes their runners anyway.
    static var stopWait: Duration { .seconds(5) }
    static var apiVersion: String { "6.0-preview" }
    /// The owner's token is used at most this often, whatever the admin token's expiry says.
    static var renewGap: Duration { .seconds(60) }

    private let target: GitHubTarget
    private let token: String
    /// The dispatcher's free slots for this guest, read at each poll.
    private let freeSlots: @Sendable () -> Int
    private let paused: @Sendable () -> Bool
    private let lowOnDisk: @Sendable () -> Bool
    /// A macOS base build holds a slot of this set's guest.
    private let building: @Sendable () -> Bool
    private let clock: C
    private let log: @Sendable (String) -> Void
    private let http: GitHubHTTP
    /// The least time between polls, whatever GitHub answers.
    private let pollGap: Duration
    private let memory: ScaleSetMemory

    private var admin: (url: URL, token: String, expires: Date)?
    private var renewedAt: C.Instant?
    private var renewals = 0
    private var lastPoll: C.Instant?
    /// Reset only by a poll that worked, so a failing session backs off to the most.
    private var sessionBackoff = Backoff(first: .seconds(5), most: .seconds(120))
    private var scaleSetID: Int?
    private var session: (id: UUID, queue: URL, token: String)?
    private var lastMessageID = 0

    /// Jobs GitHub offers to the scale set, not yet acquired.
    private var available: [Waiting] = []
    /// Jobs a message assigned to the scale set that have no runner yet.
    private var assigned: [Waiting] = []
    private var statistics = Statistics()
    private var loggedStatistics: Statistics?
    private var loggedCapacity: Int?
    /// `gitHubWaiting` when a runner reached the start limit with no job:
    /// no counted runner starts until it changes.
    private var held: Int?
    /// After a runner ended with no job in another way, no counted runner starts before this.
    private var retryAt: C.Instant?
    private var retry = Backoff(first: .seconds(5), most: .seconds(120))
    /// How many hold-offs came so far.
    private var holds = 0
    /// Runs the pump when `retryAt` passes: the next poll answer can be 50 s away.
    private var wake: Task<Void, Never>?
    /// The first poll has answered, so a job its batch names gets a named runner.
    private var polled = false
    /// The job being acquired is already in the statistics.
    private var acquiring = false
    /// Set when `run` is cancelled: no new runner, and every runner goes.
    private var stopping = false
    /// Removals in flight, so a stop closes the session only after them.
    private var removing = 0
    private var drained: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var pumping = false
    /// Waiting jobs already named in the log.
    private var loggedWaiting: Set<String> = []
    private var ready: [Offer] = []
    private var waiter: (id: UUID, c: CheckedContinuation<Offer, Error>)?
    private var runners: [String: Runner] = [:]
    private var signals: [Signal: [UUID: CheckedContinuation<Void, Error>]] = [:]
    private var report: @Sendable (Connection) -> Void = { _ in }
    private var connection: Connection?

    private struct Waiting {
        var job: String
        /// For the acquire and the log.
        var request: Int64
        var label: JobLabel
    }

    private struct Runner {
        /// The job it was started for. GitHub gives any idle runner any
        /// assigned job, so until it starts this is only a guess. Nil for a
        /// counted runner until a message names a job, and once another runner started it.
        var job: String?
        /// Removed if the runner never takes a job.
        var registration: Int64?
        var label: JobLabel?
        var started = false
        var done = false
        /// Handed to the dispatcher, so it will hear how the VM ended.
        var handed = false
        var result = JobResult.unknown
        /// `holds` when it was made.
        var holds = 0
    }

    private struct Signal: Hashable {
        var runner: String
        var done: Bool
    }

    public init(
        target: GitHubTarget, token: String, freeSlots: @escaping @Sendable () -> Int,
        paused: @escaping @Sendable () -> Bool = { false }, lowOnDisk: @escaping @Sendable () -> Bool = { false },
        building: @escaping @Sendable () -> Bool = { false }, clock: C, memory: ScaleSetMemory,
        log: @escaping @Sendable (String) -> Void
    ) {
        self.init(
            target: target, token: token, freeSlots: freeSlots, paused: paused, lowOnDisk: lowOnDisk,
            building: building, clock: clock, pollGap: .seconds(1), memory: memory, log: log)
    }

    init(
        target: GitHubTarget, token: String, freeSlots: @escaping @Sendable () -> Int,
        paused: @escaping @Sendable () -> Bool = { false }, lowOnDisk: @escaping @Sendable () -> Bool = { false },
        building: @escaping @Sendable () -> Bool = { false }, clock: C, pollGap: Duration, memory: ScaleSetMemory,
        log: @escaping @Sendable (String) -> Void
    ) {
        self.pollGap = pollGap
        self.memory = memory
        self.target = target
        self.token = token
        self.freeSlots = freeSlots
        self.paused = paused
        self.lowOnDisk = lowOnDisk
        self.building = building
        self.clock = clock
        self.log = { log("github: \($0)") }
        http = GitHubHTTP(hosts: target.hosts)
    }

    // MARK: Scheduler

    public func nextOffer() async throws -> Offer {
        if stopping { throw CancellationError() }
        if !ready.isEmpty {
            let offer = ready.removeFirst()
            runners[offer.id.raw]?.handed = true
            return offer
        }
        let id = UUID()
        let offer = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Offer, Error>) in
                if Task.isCancelled { return c.resume(throwing: CancellationError()) }
                waiter = (id, c)
                // A job seen while no slot was free can be taken now, not at the next poll.
                Task { await self.pump() }
            }
        } onCancel: {
            Task { await self.dropWaiter(id) }
        }
        return offer
    }

    public func started(_ id: Offer.ID) async throws -> JobLabel? {
        try await wait(Signal(runner: id.raw, done: false))
        return runners[id.raw]?.label
    }

    public func done(_ id: Offer.ID) async throws -> JobResult {
        try await wait(Signal(runner: id.raw, done: true))
        return runners[id.raw]?.result ?? .unknown
    }

    public func ended(_ id: Offer.ID, _ ending: Ending) async {
        guard let runner = runners.removeValue(forKey: id.raw) else { return }
        defer { settle() }
        let cut = ending == .stopped || ending == .outcome(.timedOut)
        if runner.started {
            // Catflap ended the VM before GitHub said the job was over. Without
            // its runner GitHub ends the job now, not when it misses the runner.
            guard cut, !runner.done, let registration = runner.registration else { return }
            await removeRegistration(registration, why: "its VM was stopped during its job")
            return
        }
        // Stopped by Catflap or the owner, as a pause does to an offer: that
        // says nothing about the next runner, so it waits for nothing.
        if !stopping, !runner.done, ending != .stopped {
            // Online until the start limit and given no job: another runner would get none either.
            if ending == .outcome(.timedOut) { held = gitHubWaiting } else { holdOff() }
        }
        if let registration = runner.registration { await removeRegistration(registration, why: "it took no job") }
    }

    public func run(_ report: @escaping @Sendable (Connection) -> Void) async {
        self.report = report
        while !Task.isCancelled {
            do {
                try await openSession()
                try await poll()
            } catch is CancellationError {
                break
            } catch let e as GitHubError where e.status == 409 && e.step == Self.openStep {
                // A crash leaves the old session open; how long GitHub keeps it is not known.
                setConnection(.notConnected("\(target.organization): session already open"))
                let wait = sessionBackoff.next()
                log("a session for this scale set is already open; trying again in \(wait)")
                try? await clock.sleep(for: wait)
            } catch {
                setConnection(.notConnected("\(target.organization): \(Self.problem(error))"))
                let wait = sessionBackoff.next()
                log("\(error); trying again in \(wait)")
                await closeSession()
                // The set may be gone: deleted by its owner, or by another Mac of the same name.
                // Safe on any 404: the find returns the same set if it is still there, and a
                // create comes only when none is found, under this backoff.
                if (error as? GitHubError)?.status == 404 { scaleSetID = nil }
                try? await clock.sleep(for: wait)
            }
        }
        // Cancelled: the removals and the close must still reach GitHub.
        await Task.detached { await self.stop() }.value
        http.close()
    }

    /// Takes no new job, waits up to `stopWait` for the VMs to end, removes
    /// the runner of every job not over, and closes the session.
    private func stop() async {
        stopping = true
        wake?.cancel()
        wake = nil
        if let w = waiter {
            waiter = nil
            w.c.resume(throwing: CancellationError())
        }
        // An offer never handed over has no VM: its runner goes with the rest.
        ready = []
        let vms = runners.values.filter(\.handed).count
        if vms > 0 {
            log("stopping: waiting for \(vms) \(vms == 1 ? "VM" : "VMs") to end")
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await self.untilDrained() }
                group.addTask { try? await self.clock.sleep(for: Self.stopWait) }
                await group.next()
                group.cancelAll()
            }
        }
        let left = runners.filter { !$0.value.done }
        let stuck = left.values.filter(\.handed).count
        if stuck > 0 {
            log("stopping: \(stuck) \(stuck == 1 ? "VM has" : "VMs have") not ended after \(Self.stopWait); removing their runners")
        }
        for name in left.keys { runners[name] = nil }
        await withTaskGroup(of: Void.self) { group in
            for registration in left.values.compactMap(\.registration) {
                group.addTask { await self.removeRegistration(registration, why: "Catflap stopped") }
            }
        }
        await closeSession()
    }

    private var isDrained: Bool { removing == 0 && !runners.values.contains(where: \.handed) }

    private func settle() {
        guard isDrained else { return }
        for c in drained.values { c.resume() }
        drained = [:]
    }

    private func untilDrained() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                if Task.isCancelled || isDrained { return c.resume() }
                drained[id] = c
            }
        } onCancel: {
            Task { await self.dropDrained(id) }
        }
    }

    private func dropDrained(_ id: UUID) { drained.removeValue(forKey: id)?.resume() }

    /// Told only on a change.
    private func setConnection(_ c: Connection) {
        guard c != connection else { return }
        connection = c
        report(c)
    }

    /// `HTTP 403`, or a few constant words: never an address or a body.
    static func problem(_ error: any Error) -> String {
        if let taken = error as? ScaleSetTaken { return "scale set name \(taken.name) in use" }
        if let group = error as? RunnerGroupError { return group.problem }
        guard let e = error as? GitHubError else { return "failed" }
        if let status = e.status { return "HTTP \(status)" }
        let known = [
            ("refused the host", "refused a host"), ("unreadable answer", "unreadable answer"),
            ("unusable answer", "unusable answer"), ("answer over", "answer too large"),
            ("more than one", "more than one scale set"), ("tried less than a minute ago", "token used under a minute ago"),
        ]
        return known.first { e.step.contains($0.0) }?.1 ?? "no answer"
    }

    // MARK: Offers

    private func deliver(_ offer: Offer) {
        if let w = waiter {
            waiter = nil
            runners[offer.id.raw]?.handed = true
            w.c.resume(returning: offer)
        } else {
            ready.append(offer)
        }
    }

    private func dropWaiter(_ id: UUID) {
        guard let w = waiter, w.id == id else { return }
        waiter = nil
        w.c.resume(throwing: CancellationError())
    }

    private func wait(_ signal: Signal) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { return c.resume(throwing: CancellationError()) }
                guard let r = runners[signal.runner] else {
                    return c.resume(throwing: CatflapError("no such runner"))
                }
                if signal.done ? r.done : r.started { return c.resume() }
                signals[signal, default: [:]][id] = c
            }
        } onCancel: {
            Task { await self.dropSignal(signal, id) }
        }
    }

    private func dropSignal(_ signal: Signal, _ id: UUID) {
        signals[signal]?.removeValue(forKey: id)?.resume(throwing: CancellationError())
        if signals[signal]?.isEmpty == true { signals[signal] = nil }
    }

    private func fire(_ signal: Signal) {
        for c in (signals.removeValue(forKey: signal) ?? [:]).values { c.resume() }
    }

    /// Works only while the dispatcher waits for an offer and none is on its
    /// way. An assigned job gets its runner first, then an available job is
    /// acquired, and the acquire's answer is its assignment: GitHub's own
    /// client never waits for a JobAssigned message. A counted runner comes
    /// last, so a stale count never takes a slot from a job that is there.
    private func pump() async {
        guard !pumping, !stopping, session != nil else { return }
        pumping = true
        defer { pumping = false }
        // The next poll retries a failed acquire. A counted runner goes on:
        // a wake that found this pump in flight did not run.
        var acquireFailed = false
        while waiter != nil, ready.isEmpty {
            if !assigned.isEmpty {
                await makeOffer(assigned.removeFirst())
                continue
            }
            if !acquireFailed, let job = available.first {
                let got: Bool
                acquiring = true
                do {
                    got = try await acquire(job.request)
                    acquiring = false
                } catch {
                    acquiring = false
                    if error is CancellationError { return }
                    log("\(error)")
                    acquireFailed = true
                    continue
                }
                available.removeAll { $0.job == job.job }
                log("job \(job.request) \(got ? "acquired" : "not acquired")")
                if got { assign(job) }
                continue
            }
            guard countedRunnersWanted > 0 else { return }
            log("a job assigned to the set has no runner here; starting a counted runner")
            await makeOffer(nil)
        }
    }

    private func hasRunner(_ job: String) -> Bool { runners.values.contains { $0.job == job && !$0.done } }

    /// A counted runner not yet on a job takes the name, so the job gets no second runner.
    private func assign(_ job: Waiting) {
        guard !hasRunner(job.job), !assigned.contains(where: { $0.job == job.job }) else { return }
        if let free = runners.first(where: { $0.value.job == nil && !$0.value.started && !$0.value.done })?.key {
            runners[free]?.job = job.job
            runners[free]?.label = job.label
            return
        }
        assigned.append(job)
        if assigned.count > Self.maxWaiting { assigned.removeFirst() }
    }

    /// GitHub's jobs for the set that no runner has started. GitHub's running
    /// count can lag a `JobStarted` for a runner of ours.
    private var gitHubWaiting: Int {
        let ours = runners.values.filter { $0.started && !$0.done }.count
        return max(0, (statistics.totalAssignedJobs ?? 0) - max(statistics.totalRunningJobs ?? 0, ours))
    }

    /// One per job GitHub holds for the set that no runner here waits for.
    /// Any runner of the set may take any of them.
    private var countedRunnersWanted: Int {
        guard polled, held == nil, retryAt.map({ clock.now >= $0 }) ?? true else { return 0 }
        let waiting = runners.values.filter { !$0.started && !$0.done }.count + assigned.count + (acquiring ? 1 : 0)
        return max(0, gitHubWaiting - waiting)
    }

    private func holdOff() {
        holds += 1
        let at = clock.now.advanced(by: retry.next())
        retryAt = at
        wake?.cancel()
        wake = Task { [clock] in
            guard (try? await clock.sleep(until: at, tolerance: nil)) != nil else { return }
            await self.pump()
        }
    }

    /// Logs a line at the session's start and each time a count changes.
    private func updateStatistics(_ s: Statistics, atStart: Bool) {
        statistics = s
        if let held, held != gitHubWaiting { self.held = nil }
        guard atStart || s != loggedStatistics else { return }
        loggedStatistics = s
        func n(_ v: Int?) -> String { v.map(String.init) ?? "?" }
        log(
            "statistics\(atStart ? " at start" : ""): \(n(s.totalAvailableJobs)) available, \(n(s.totalAssignedJobs)) assigned, "
                + "\(n(s.totalRunningJobs)) running, \(n(s.totalRegisteredRunners)) runners, \(n(s.totalIdleRunners)) idle")
    }

    private func handle(_ m: JobMessage) async {
        let label = Self.label(m, organization: target.organization)
        let id = Self.key(m)
        switch m.messageType {
        case "JobAvailable":
            guard let request = m.runnerRequestId, request > 0, !hasRunner(id),
                !available.contains(where: { $0.job == id }), !assigned.contains(where: { $0.job == id })
            else { return }
            available.append(Waiting(job: id, request: request, label: label))
            if available.count > Self.maxWaiting { available.removeFirst() }
        case "JobAssigned":
            // Assigned to the scale set, whoever acquired it: also a job GitHub
            // assigned by itself, or requeued after a runner did not take it.
            available.removeAll { $0.job == id }
            assign(Waiting(job: id, request: m.runnerRequestId ?? 0, label: label))
        case "JobStarted":
            forget(id)
            guard let name = m.runner, runners[name] != nil else { return }
            // Another runner kept for this job is free for any other.
            for (other, r) in runners where other != name && r.job == id && !r.started { free(other) }
            runners[name]?.job = id
            // A counted runner never named reads `?` rather than `Waiting for a job` while its job runs.
            if m.repositoryName != nil || m.jobDisplayName != nil || runners[name]?.label == nil {
                runners[name]?.label = label
            }
            runners[name]?.started = true
            // A runner from before the latest hold-off says nothing about whether the next VM can start.
            if runners[name]?.holds == holds {
                retry.reset()
                retryAt = nil
            }
            fire(Signal(runner: name, done: false))
        case "JobCompleted":
            forget(id)
            guard let name = m.runner else { return takeBack(id) }
            guard runners[name] != nil else { return }
            runners[name]?.done = true
            runners[name]?.result = JobResult(word: m.result)
            fire(Signal(runner: name, done: true))
        default:
            return
        }
    }

    /// GitHub took the assignment back before a runner of ours took it. A
    /// runner kept for it is free: GitHub may give it any job of the set
    /// within a second, so it is not stopped. One not handed over goes.
    private func takeBack(_ job: String) {
        for (name, r) in runners where r.job == job && !r.started && !r.done {
            if let i = ready.firstIndex(where: { $0.id.raw == name }) {
                ready.remove(at: i)
                if let registration = runners.removeValue(forKey: name)?.registration {
                    Task { await removeRegistration(registration, why: "it took no job") }
                }
                continue
            }
            free(name)
            if !assigned.isEmpty { assign(assigned.removeFirst()) }
        }
    }

    /// Free for any job of the set: no job and no label, as a counted runner.
    private func free(_ name: String) {
        runners[name]?.job = nil
        runners[name]?.label = nil
    }

    /// Read only from the message, so no job costs a GitHub call. The workflow
    /// ref ends in `@refs/pull/2903/merge`, `@refs/heads/main` or `@refs/tags/v1.2`.
    /// A reusable workflow's job carries that workflow's own ref.
    /// GitHub names the repository without its owner; the scale set's
    /// organization owns every repository whose jobs it gets.
    static func label(_ m: JobMessage, organization: String) -> JobLabel {
        var ref: String?
        if let full = m.jobWorkflowRef?.value, let at = full.range(of: "@refs/") {
            let rest = full[at.upperBound...]
            if let pr = rest.wholeMatch(of: /pull\/([0-9]{1,10})\/(?:merge|head)/).flatMap({ Int64($0.1) }), pr > 0 {
                ref = "#\(pr)"
            } else if let name = rest.wholeMatch(of: /(?:heads|tags)\/(.+)/) {
                ref = String(name.1)
            }
        }
        let repository = m.repositoryName.map { $0.contains("/") ? $0 : "\(organization)/\($0)" }
        return JobLabel(repository: repository ?? "?", name: m.jobDisplayName ?? "?", ref: ref)
    }

    /// GitHub sends `runnerRequestId` 0 in every message, so it cannot tell jobs
    /// apart. A job with neither id gets a key of its own and matches no other.
    static func key(_ m: JobMessage) -> String {
        if let job = m.jobId?.value, !job.isEmpty, job.utf8.count <= 100 { return "job " + job }
        if let request = m.runnerRequestId, request > 0 { return "request \(request)" }
        return UUID().uuidString
    }

    private func forget(_ job: String) {
        available.removeAll { $0.job == job }
        assigned.removeAll { $0.job == job }
    }

    /// With no job, a counted runner.
    private func makeOffer(_ job: Waiting?) async {
        let name = "catflap-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased()
        // Held before the call, so a JobAssigned that comes meanwhile adds no second runner.
        runners[name] = Runner(job: job?.job, holds: holds)
        do {
            let (config, registration) = try await generateConfig(name)
            // Over already: GitHub named it in a `JobCompleted` while the config came.
            guard let runner = runners[name], !runner.done, !stopping else {
                runners[name] = nil
                if let registration { await removeRegistration(registration, why: "it took no job") }
                return
            }
            runners[name]?.registration = registration
            // Freed meanwhile, it has no job and is offered as counted.
            let label = runner.job == nil ? .counted : runner.label ?? job?.label ?? .counted
            deliver(Offer(id: Offer.ID(name), label: label, config: Data(config.utf8)))
        } catch {
            runners[name] = nil
            guard !(error is CancellationError) else { return }
            log("\(error)")
            // Else the count asks again at once.
            holdOff()
        }
    }

    // MARK: Calls

    private static var openStep: String { "open a message session" }

    /// The only call that sends the owner's token.
    private var mayRenew: Bool { renewedAt.map { $0.duration(to: clock.now) >= Self.renewGap } ?? true }

    /// `pastFloor` lets one renewal through the once-a-minute floor.
    private func adminConnection(pastFloor: Bool = false) async throws -> (url: URL, token: String) {
        let mayRenew = mayRenew || pastFloor
        // A token with a wrong expiry must not make every call use the owner's.
        if let a = admin, a.expires.timeIntervalSinceNow > 60 || !mayRenew { return (a.url, a.token) }
        guard mayRenew else { throw GitHubError(step: "get a registration token: tried less than a minute ago", status: nil) }
        renewedAt = clock.now
        renewals += 1
        let reg = try await http.send(
            "POST", target.api.appending(path: target.registrationTokenPath),
            headers: [
                "Authorization": "Bearer \(token)", "Accept": "application/vnd.github+json",
                "X-GitHub-Api-Version": "2022-11-28",
            ], step: "get a registration token")
        guard reg.status == 201 else { throw GitHubError(step: "get a registration token", status: reg.status) }
        let registration = try decodeGitHub(RegistrationToken.self, reg.body, step: "get a registration token")

        let step = "get the Actions service address"
        let body = try JSONEncoder().encode(["url": target.url, "runner_event": "register"])
        var tries = 0
        while true {
            tries += 1
            let answer = try await http.send(
                "POST", target.api.appending(path: "actions/runner-registration"),
                headers: ["Authorization": "RemoteAuth \(registration.token)", "Content-Type": "application/json"],
                body: body, step: step)
            // A fresh registration token is not always usable at once.
            if [401, 403].contains(answer.status) && tries < 4 {
                try await clock.sleep(for: .seconds(tries))
                continue
            }
            guard (200..<300).contains(answer.status) else { throw GitHubError(step: step, status: answer.status) }
            let conn = try decodeGitHub(AdminConnection.self, answer.body, step: step)
            guard let url = URL(string: conn.url), let expires = jwtExpiry(conn.token) else {
                throw GitHubError(step: "\(step): unusable answer", status: nil)
            }
            guard target.hosts.allowsService(url) else { throw GitHubHosts.refused(url, step: step) }
            admin = (url, conn.token, expires)
            return (url, conn.token)
        }
    }

    /// A 401 gets a new admin token and one more try. With `pastFloor`, the
    /// call may use the owner's token once even inside the floor.
    private func service(
        _ method: String, _ path: String, query: [URLQueryItem] = [], body: Data? = nil, queueToken: String? = nil,
        pastFloor: Bool = false, step: String
    ) async throws -> HTTPAnswer {
        var fresh = false
        var pastFloor = pastFloor
        while true {
            let before = renewals
            let conn = try await adminConnection(pastFloor: pastFloor)
            if renewals != before { pastFloor = false }
            var parts = URLComponents(url: conn.url.appending(path: path), resolvingAgainstBaseURL: false)
            parts?.queryItems = query + [URLQueryItem(name: "api-version", value: Self.apiVersion)]
            // URLComponents leaves `+`, which a server reads as a space.
            let encoded = parts?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            parts?.percentEncodedQuery = encoded
            guard let url = parts?.url else { throw GitHubError(step: "\(step): bad address", status: nil) }
            let answer = try await http.send(
                method, url,
                headers: ["Authorization": "Bearer \(queueToken ?? conn.token)", "Content-Type": "application/json"],
                body: body, step: step)
            if answer.status == 401 && queueToken == nil && !fresh && (mayRenew || pastFloor) {
                admin = nil
                fresh = true
                continue
            }
            return answer
        }
    }

    private func openSession() async throws {
        if scaleSetID == nil { scaleSetID = try await findOrCreateScaleSet() }
        guard let set = scaleSetID else { return }
        let answer = try await service(
            "POST", "_apis/runtime/runnerscalesets/\(set)/sessions",
            body: try JSONEncoder().encode(["ownerName": "catflap"]), step: Self.openStep)
        guard answer.status == 200 else { throw GitHubError(step: Self.openStep, status: answer.status) }
        let (id, queue, token, statistics) = try readSession(answer.body, step: Self.openStep)
        session = (id, queue, token)
        lastMessageID = 0
        polled = false
        setConnection(.connected)
        log("listening for jobs as \(target.name)")
        // No message may ever name a job GitHub held for the set before the session.
        updateStatistics(statistics ?? Statistics(), atStart: true)
    }

    private func readSession(_ body: Data, step: String) throws -> (UUID, URL, String, Statistics?) {
        let s = try decodeGitHub(Session.self, body, step: step)
        guard let id = UUID(uuidString: s.sessionId), let queue = URL(string: s.messageQueueUrl) else {
            throw GitHubError(step: "\(step): unusable answer", status: nil)
        }
        guard target.hosts.allowsService(queue) else { throw GitHubHosts.refused(queue, step: step) }
        return (id, queue, s.messageQueueAccessToken, s.statistics)
    }

    /// One line per job that waits after a batch, so a silent wait explains itself.
    private func logWaiting() {
        // Low on disk before the build: the owner can act on that one.
        let why =
            paused() ? "paused" : lowOnDisk() ? "low on disk"
            : waiter == nil ? (building() ? "macOS base is being built" : "no VM slot") : "one job at a time"
        for job in assigned + available where !loggedWaiting.contains(job.job) {
            loggedWaiting.insert(job.job)
            log("job \(job.request) waits: \(why)")
        }
        let waiting = Set((assigned + available).map(\.job))
        loggedWaiting.formIntersection(waiting)
    }

    /// GitHub sets labels only on create, so a set with other labels is
    /// deleted and created again, if Catflap created it. A set found with the
    /// wanted labels counts as created here: an install from before the
    /// memory keeps its set.
    private func findOrCreateScaleSet() async throws -> Int {
        let path = "_apis/runtime/runnerscalesets"
        let group = try await runnerGroupID()
        let answer = try await service(
            "GET", path, query: [.init(name: "runnerGroupId", value: "\(group)"), .init(name: "name", value: target.name)],
            step: "find the scale set")
        guard answer.status == 200 else { throw GitHubError(step: "find the scale set", status: answer.status) }
        let list = try decodeGitHub(ScaleSetList.self, answer.body, step: "find the scale set")
        guard list.count <= 1 else { throw GitHubError(step: "find the scale set: more than one", status: nil) }
        let found = list.count == 1 ? list.value.first : nil
        // A name is unique only within a group, so a set this Mac left in another group would keep taking jobs.
        // A quit between this delete and a create leaves no set until the next start.
        if let old = memory.id(for: target), old != found?.id, try await deleteScaleSet(old) {
            log("deleted the scale set \(target.name) Catflap created in another runner group")
        }
        if let set = found {
            let wanted = Set(target.labels.map { $0.lowercased() })
            guard let labels = set.labels, !labels.isEmpty else { return set.id }
            if Set(labels.map { $0.name.lowercased() }) == wanted {
                if memory.id(for: target) != set.id { remember(set.id) }
                return set.id
            }
            guard memory.id(for: target) == set.id else { throw ScaleSetTaken(name: target.name) }
            log("the scale set \(target.name) has other labels; deleting it")
            _ = try await deleteScaleSet(set.id)
        }

        let created = try await service(
            "POST", path, body: try JSONEncoder().encode(NewScaleSet(target, group: group)), step: "create the scale set")
        guard created.status == 200 else { throw GitHubError(step: "create the scale set", status: created.status) }
        log("created the scale set \(target.name) with \(target.labels.joined(separator: ", "))")
        let id = try decodeGitHub(ScaleSet.self, created.body, step: "create the scale set").id
        remember(id)
        return id
    }

    /// False when GitHub had no such set.
    private func deleteScaleSet(_ id: Int) async throws -> Bool {
        let step = "delete the scale set"
        let deleted = try await service("DELETE", "_apis/runtime/runnerscalesets/\(id)", step: step)
        guard deleted.status == 204 || deleted.status == 404 else { throw GitHubError(step: step, status: deleted.status) }
        remember(nil)
        return deleted.status == 204
    }

    /// Default takes no call. Any other name is looked up each time a set is
    /// found; only a group of exactly that name is used, never another.
    private func runnerGroupID() async throws -> Int {
        if target.group.lowercased() == GitHubTarget.defaultGroup.lowercased() { return GitHubTarget.defaultGroupID }
        let step = "find the runner group"
        let answer = try await service(
            "GET", "_apis/runtime/runnergroups/", query: [.init(name: "groupName", value: target.group)], step: step)
        guard answer.status == 200 else { throw GitHubError(step: step, status: answer.status) }
        let list = try decodeGitHub(RunnerGroupList.self, answer.body, step: step)
        guard list.count <= 1, list.value.count <= 1 else { throw RunnerGroupError.several(target.group) }
        guard list.count == list.value.count else { throw GitHubError(step: "\(step): unusable answer", status: nil) }
        // GitHub's match may ignore case: a group of another name is not the one typed.
        guard let group = list.value.first, group.name == target.group else { throw RunnerGroupError.missing(target.group) }
        guard group.id >= 1 else { throw GitHubError(step: "\(step): unusable answer", status: nil) }
        return group.id
    }

    private func remember(_ id: Int?) {
        do { try memory.remember(id, for: target) } catch { log("could not save which scale set Catflap created") }
    }

    private func refreshSession() async throws {
        guard let set = scaleSetID, let s = session else { return }
        let step = "refresh the session"
        let answer = try await service(
            "PATCH", "_apis/runtime/runnerscalesets/\(set)/sessions/\(s.id.uuidString.lowercased())", step: step)
        guard answer.status == 200 else { throw GitHubError(step: step, status: answer.status) }
        let (id, queue, token, _) = try readSession(answer.body, step: step)
        session = (id, queue, token)
    }

    private func closeSession() async {
        guard let set = scaleSetID, let s = session else { return }
        session = nil
        do {
            let answer = try await service(
                "DELETE", "_apis/runtime/runnerscalesets/\(set)/sessions/\(s.id.uuidString.lowercased())",
                // A session left open blocks the next start until GitHub drops it.
                pastFloor: true, step: "close the session")
            if answer.status != 204 { return log("\(GitHubError(step: "close the session", status: answer.status))") }
            if stopping { log("closed the session") }
        } catch {
            log("\(error)")
        }
    }

    /// A 401 refreshes the queue token and tries once more.
    private func queueCall(_ call: (_ queue: URL, _ token: String) async throws -> HTTPAnswer) async throws -> HTTPAnswer
    {
        guard let s = session else { throw GitHubError(step: "no session", status: nil) }
        let answer = try await call(s.queue, s.token)
        guard answer.status == 401 else { return answer }
        try await refreshSession()
        guard let fresh = session else { throw GitHubError(step: "no session", status: nil) }
        return try await call(fresh.queue, fresh.token)
    }

    private func poll() async throws {
        var backoff = Backoff(first: .seconds(1), most: .seconds(60))
        while true {
            try Task.checkCancellation()
            if let last = lastPoll { try await clock.sleep(until: last.advanced(by: pollGap), tolerance: nil) }
            lastPoll = clock.now
            let header = capacity
            if header != loggedCapacity {
                loggedCapacity = header
                log("capacity header \(header)")
            }
            let answer: HTTPAnswer
            do {
                answer = try await queueCall { queue, token in
                    var parts = URLComponents(url: queue, resolvingAgainstBaseURL: false)
                    if lastMessageID > 0 {
                        let items = parts?.queryItems ?? []
                        parts?.queryItems = items + [URLQueryItem(name: "lastMessageId", value: "\(lastMessageID)")]
                    }
                    guard let url = parts?.url else { throw GitHubError(step: "read messages: bad address", status: nil) }
                    // GitHub holds the poll about 50 s when nothing waits.
                    return try await http.send(
                        "GET", url,
                        headers: [
                            "Authorization": "Bearer \(token)", "Accept": "application/json; api-version=\(Self.apiVersion)",
                            "X-ScaleSetMaxCapacity": "\(header)",
                        ], timeout: 120, step: "read messages")
                }
            } catch let e as GitHubError where e.status == nil {
                // A dropped connection: the same session, after a pause.
                setConnection(.notConnected("\(target.organization): \(Self.problem(e))"))
                let wait = backoff.next()
                log("\(e); trying again in \(wait)")
                try await clock.sleep(for: wait)
                continue
            }
            switch answer.status {
            case 202:
                break
            case 200:
                guard try await handleBatch(answer.body) else {
                    // No id to acknowledge, so it comes again: back off like a dropped poll.
                    let wait = backoff.next()
                    log("a message could not be read; trying again in \(wait)")
                    try await clock.sleep(for: wait)
                    continue
                }
            default:
                throw GitHubError(step: "read messages", status: answer.status)
            }
            backoff.reset()
            sessionBackoff.reset()
            setConnection(.connected)
            polled = true
            await pump()
            if answer.status == 200 { logWaiting() }
        }
    }

    private var capacity: Int {
        let ours = runners.values.filter { !$0.done }.count + assigned.count
        return max(statistics.totalAssignedJobs ?? 0, ours + freeSlots())
    }

    /// The most job messages one batch may hold. A bigger one is skipped whole;
    /// GitHub's statistics still say how many jobs wait.
    static var mostMessages: Int { 50 }

    /// False when the envelope cannot be read.
    private func handleBatch(_ body: Data) async throws -> Bool {
        guard let envelope = try? decodeGitHub(MessageEnvelope.self, body, step: "read messages") else { return false }
        if envelope.messageType != "RunnerScaleSetJobMessages" {
            log("a message of another type; skipped")
        } else if let text = envelope.body {
            if let list = try? JSONDecoder().decode([Lenient<JobMessage>].self, from: Data(text.utf8)) {
                if list.count > Self.mostMessages {
                    log("a batch of \(list.count) job messages; skipped")
                } else {
                    let messages = list.compactMap(\.value)
                    log(Self.summary(messages))
                    let unread = list.count - messages.count
                    if unread > 0 { log("\(unread) of \(list.count) job messages could not be read; skipped") }
                    for m in messages { await handle(m) }
                }
            } else {
                log("a message could not be read; skipped")
            }
        }
        // After the batch, whose messages it counts.
        if let s = envelope.statistics { updateStatistics(s, atStart: false) }
        // Acknowledged once handled; an unknown type is acknowledged and ignored.
        lastMessageID = max(lastMessageID, envelope.messageId)
        let id = envelope.messageId
        let ack = try await queueCall { queue, token in
            try await http.send(
                "DELETE", queue.appending(path: "\(id)"),
                headers: ["Authorization": "Bearer \(token)", "Content-Type": "application/json"],
                step: "acknowledge a message")
        }
        if ack.status != 204 { log("\(GitHubError(step: "acknowledge a message", status: ack.status))") }
        return true
    }

    /// `2 messages: JobAssigned 3f2a9c1b, JobCompleted 3f2a9c1b canceled, no runner`: the
    /// first 8 characters of the `jobId`, else the `runnerRequestId`. Known
    /// types and results only, so GitHub's text reaches the log only cleaned.
    static func summary(_ list: [JobMessage]) -> String {
        let known: Set = ["JobAvailable", "JobAssigned", "JobStarted", "JobCompleted"]
        let results: Set = ["succeeded", "canceled", "cancelled", "failed"]
        let parts = list.map { m in
            let type = known.contains(m.messageType) ? m.messageType : "other"
            let job = m.jobId?.value.map { Offer.cleanLabel(String($0.prefix(8))) }.flatMap { $0.isEmpty ? nil : $0 }
            var part = (job ?? m.runnerRequestId.map(String.init)).map { "\(type) \($0)" } ?? type
            if type == "JobCompleted" {
                let result = m.result.map { results.contains($0) ? $0 : "other result" } ?? "no result"
                part += " \(result), \(m.runner == nil ? "no runner" : "runner")"
            }
            return part
        }
        let head = "\(list.count) \(list.count == 1 ? "message" : "messages")"
        return parts.isEmpty ? head : "\(head): \(parts.joined(separator: ", "))"
    }

    private func acquire(_ id: Int64) async throws -> Bool {
        guard let set = scaleSetID else { return false }
        let step = "acquire a job"
        let answer = try await queueCall { _, token in
            try await service(
                "POST", "_apis/runtime/runnerscalesets/\(set)/acquirejobs", body: try JSONEncoder().encode([id]),
                queueToken: token, step: step)
        }
        guard answer.status == 200 else { throw GitHubError(step: step, status: answer.status) }
        return try decodeGitHub(AcquiredJobs.self, answer.body, step: step).value.contains(id)
    }

    /// The config, and the runner's registration id if GitHub sent one.
    private func generateConfig(_ name: String) async throws -> (String, Int64?) {
        guard let set = scaleSetID else { throw GitHubError(step: "no scale set", status: nil) }
        let step = "get a one-job runner config"
        let answer = try await service(
            "POST", "_apis/runtime/runnerscalesets/\(set)/generatejitconfig",
            body: try JSONEncoder().encode(["name": name, "workFolder": ""]), step: step)
        guard answer.status == 200 else { throw GitHubError(step: step, status: answer.status) }
        let jit = try decodeGitHub(JITConfig.self, answer.body, step: step)
        let config = jit.encodedJITConfig
        // Base64 only, so the VM's script reads exactly what GitHub meant.
        guard !config.isEmpty, config.utf8.count <= Offer.maxConfig,
            config.wholeMatch(of: /[A-Za-z0-9+\/=]+/) != nil
        else { throw GitHubError(step: "\(step): unusable answer", status: nil) }
        return (config, jit.runner?.id)
    }

    /// A runner that took no job stays registered and offline at GitHub until
    /// removed. One whose job Catflap cut holds that job in progress until then.
    private func removeRegistration(_ runner: Int64, why: String) async {
        let step = "remove a runner"
        removing += 1
        defer {
            removing -= 1
            settle()
        }
        do {
            let answer = try await service("DELETE", "_apis/distributedtask/pools/0/agents/\(runner)", step: step)
            guard answer.status == 204 else { return log("\(GitHubError(step: step, status: answer.status))") }
            log("removed runner \(runner): \(why)")
        } catch {
            if !(error is CancellationError) { log("\(error)") }
        }
    }
}

/// A set of this name that Catflap did not create has other labels.
struct ScaleSetTaken: Error, CustomStringConvertible {
    var name: String
    var description: String {
        "the scale set \(name) has other labels and Catflap did not create it; delete it on GitHub or pick another name"
    }
}

/// The runner group the entry names is not on GitHub, or not just once.
enum RunnerGroupError: Error, CustomStringConvertible {
    case missing(String)
    case several(String)

    /// What the entry's line reads.
    var problem: String {
        switch self {
        case .missing(let name): "no runner group \(Offer.cleanLabel(name))"
        case .several(let name): "more than one runner group \(Offer.cleanLabel(name))"
        }
    }

    var description: String { "\(problem) on GitHub; create it or change Group in Settings" }
}

struct Backoff {
    let first: Duration
    let most: Duration
    private var current: Duration?

    init(first: Duration, most: Duration) {
        self.first = first
        self.most = most
    }

    mutating func next() -> Duration {
        let d = current.map { min($0 * 2, most) } ?? first
        current = d
        return d
    }

    mutating func reset() { current = nil }
}
