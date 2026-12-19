import CatflapShared
import Foundation

/// Takes GitHub Actions jobs through a runner scale set. A job is acquired
/// only while the dispatcher waits for an offer, and each acquired job gets
/// one one-job runner config. The calls are listed in docs/architecture/github.md.
public actor GitHubScheduler<C: Clock>: Scheduler where C.Duration == Duration {
    static var maxAvailable: Int { 100 }
    /// An acquired job not assigned by then is forgotten, so it cannot block the next.
    static var assignWait: Duration { .seconds(300) }
    static var apiVersion: String { "6.0-preview" }
    /// The owner's token is used at most this often, whatever the admin token's expiry says.
    static var renewGap: Duration { .seconds(60) }

    private let target: GitHubTarget
    private let token: String
    private let cap: Int
    private let clock: C
    private let log: @Sendable (String) -> Void
    private let http: GitHubHTTP
    /// The least time between polls, whatever GitHub answers.
    private let pollGap: Duration

    private var admin: (url: URL, token: String, expires: Date)?
    private var renewedAt: C.Instant?
    private var renewals = 0
    private var lastPoll: C.Instant?
    /// Reset only by a poll that worked, so a failing session backs off to the most.
    private var sessionBackoff = Backoff(first: .seconds(5), most: .seconds(120))
    private var scaleSetID: Int?
    private var session: (id: UUID, queue: URL, token: String)?
    private var lastMessageID = 0

    private var available: [Int64] = []
    private var acquired: [Int64: C.Instant] = [:]
    private var acquiring = false
    private var ready: [Offer] = []
    private var waiter: (id: UUID, c: CheckedContinuation<Offer, Error>)?
    private var runners: [String: Runner] = [:]
    private var signals: [Signal: [UUID: CheckedContinuation<Void, Error>]] = [:]

    private struct Runner {
        /// The job assigned to this runner name; other jobs' messages for it are ignored.
        var job: Int64
        var started = false
        var done = false
    }

    private struct Signal: Hashable {
        var runner: String
        var done: Bool
    }

    public init(
        target: GitHubTarget, token: String, cap: Int, clock: C, log: @escaping @Sendable (String) -> Void
    ) {
        self.init(target: target, token: token, cap: cap, clock: clock, pollGap: .seconds(1), log: log)
    }

    init(
        target: GitHubTarget, token: String, cap: Int, clock: C, pollGap: Duration,
        log: @escaping @Sendable (String) -> Void
    ) {
        self.pollGap = pollGap
        self.target = target
        self.token = token
        self.cap = cap
        self.clock = clock
        self.log = { log("github: \($0)") }
        http = GitHubHTTP(hosts: target.hosts)
    }

    // MARK: Scheduler

    public func nextOffer() async throws -> Offer {
        if !ready.isEmpty { return ready.removeFirst() }
        let id = UUID()
        let offer = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Offer, Error>) in
                if Task.isCancelled { return c.resume(throwing: CancellationError()) }
                waiter = (id, c)
                // A job seen while no slot was free can be taken now, not at the next poll.
                Task { await self.acquireIfWanted() }
            }
        } onCancel: {
            Task { await self.dropWaiter(id) }
        }
        return offer
    }

    public func started(_ id: Offer.ID) async throws { try await wait(Signal(runner: id.raw, done: false)) }

    public func done(_ id: Offer.ID) async throws { try await wait(Signal(runner: id.raw, done: true)) }

    public func ended(_ id: Offer.ID, _ ending: Ending) async {
        runners[id.raw] = nil
    }

    public func run() async {
        while !Task.isCancelled {
            do {
                try await openSession()
                try await poll()
            } catch is CancellationError {
                break
            } catch let e as GitHubError where e.status == 409 && e.step == Self.openStep {
                // A crash leaves the old session open; how long GitHub keeps it is not known.
                let wait = sessionBackoff.next()
                log("a session for this scale set is already open; trying again in \(wait)")
                try? await clock.sleep(for: wait)
            } catch {
                let wait = sessionBackoff.next()
                log("\(error); trying again in \(wait)")
                await closeSession()
                try? await clock.sleep(for: wait)
            }
        }
        // Cancelled: the close must still reach GitHub.
        await Task.detached { await self.closeSession() }.value
        http.close()
    }

    // MARK: Offers

    private func deliver(_ offer: Offer) {
        if let w = waiter {
            waiter = nil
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
    }

    private func fire(_ signal: Signal) {
        for c in (signals.removeValue(forKey: signal) ?? [:]).values { c.resume() }
    }

    /// One job at a time, and only while the dispatcher waits for an offer and
    /// no other is on its way to it: GitHub's statistics never size anything.
    private func acquireIfWanted() async {
        let now = clock.now
        acquired = acquired.filter { $0.value.duration(to: now) < Self.assignWait }
        guard waiter != nil, ready.isEmpty, acquired.isEmpty, !acquiring, session != nil else { return }
        acquiring = true
        defer { acquiring = false }
        while waiter != nil, acquired.isEmpty, let id = available.first {
            // Before the call: its JobAssigned can arrive while we wait for the answer.
            acquired[id] = clock.now
            do {
                let got = try await acquire(id)
                available.removeAll { $0 == id }
                if !got { acquired[id] = nil }
            } catch {
                acquired[id] = nil
                if !(error is CancellationError) { log("\(error)") }
                return
            }
        }
    }

    private func handle(_ m: JobMessage) async {
        switch m.messageType {
        case "JobAvailable":
            guard let id = m.runnerRequestId, acquired[id] == nil, !available.contains(id) else { return }
            available.append(id)
            if available.count > Self.maxAvailable { available.removeFirst() }
        case "JobAssigned":
            guard let id = m.runnerRequestId else { return }
            available.removeAll { $0 == id }
            // Only a job we acquired gets a VM, and only once.
            guard acquired.removeValue(forKey: id) != nil else { return }
            await makeOffer(for: m, job: id)
        case "JobStarted":
            if let id = m.runnerRequestId { available.removeAll { $0 == id } }
            guard let name = m.runnerName, let id = m.runnerRequestId, runners[name]?.job == id else { return }
            runners[name]?.started = true
            fire(Signal(runner: name, done: false))
        case "JobCompleted":
            if let id = m.runnerRequestId {
                available.removeAll { $0 == id }
                acquired[id] = nil
            }
            guard let name = m.runnerName, let id = m.runnerRequestId, runners[name]?.job == id else { return }
            if let i = ready.firstIndex(where: { $0.id.raw == name }) {
                ready.remove(at: i)
                runners[name] = nil
                return
            }
            runners[name]?.done = true
            fire(Signal(runner: name, done: true))
        default:
            return
        }
    }

    private func makeOffer(for m: JobMessage, job: Int64) async {
        let name = "catflap-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased()
        do {
            let config = try await generateConfig(name)
            runners[name] = Runner(job: job)
            let label = "\(m.repositoryName ?? "?"): \(m.jobDisplayName ?? "?")"
            deliver(Offer(id: Offer.ID(name), label: label, config: Data(config.utf8)))
        } catch {
            if !(error is CancellationError) { log("\(error)") }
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
        session = try readSession(answer.body, step: Self.openStep)
        lastMessageID = 0
        log("listening for jobs as \(target.name)")
    }

    private func readSession(_ body: Data, step: String) throws -> (UUID, URL, String) {
        let s = try decodeGitHub(Session.self, body, step: step)
        guard let id = UUID(uuidString: s.sessionId), let queue = URL(string: s.messageQueueUrl) else {
            throw GitHubError(step: "\(step): unusable answer", status: nil)
        }
        guard target.hosts.allowsService(queue) else { throw GitHubHosts.refused(queue, step: step) }
        return (id, queue, s.messageQueueAccessToken)
    }

    private func findOrCreateScaleSet() async throws -> Int {
        let path = "_apis/runtime/runnerscalesets"
        let found = try await service(
            "GET", path, query: [.init(name: "runnerGroupId", value: "1"), .init(name: "name", value: target.name)],
            step: "find the scale set")
        guard found.status == 200 else { throw GitHubError(step: "find the scale set", status: found.status) }
        let list = try decodeGitHub(ScaleSetList.self, found.body, step: "find the scale set")
        if list.count == 1, let set = list.value.first { return set.id }
        guard list.count == 0 else { throw GitHubError(step: "find the scale set: more than one", status: nil) }

        let created = try await service(
            "POST", path, body: try JSONEncoder().encode(NewScaleSet(name: target.name)),
            step: "create the scale set")
        guard created.status == 200 else { throw GitHubError(step: "create the scale set", status: created.status) }
        log("created the scale set \(target.name)")
        return try decodeGitHub(ScaleSet.self, created.body, step: "create the scale set").id
    }

    private func refreshSession() async throws {
        guard let set = scaleSetID, let s = session else { return }
        let step = "refresh the session"
        let answer = try await service(
            "PATCH", "_apis/runtime/runnerscalesets/\(set)/sessions/\(s.id.uuidString.lowercased())", step: step)
        guard answer.status == 200 else { throw GitHubError(step: step, status: answer.status) }
        session = try readSession(answer.body, step: step)
    }

    private func closeSession() async {
        guard let set = scaleSetID, let s = session else { return }
        session = nil
        do {
            let answer = try await service(
                "DELETE", "_apis/runtime/runnerscalesets/\(set)/sessions/\(s.id.uuidString.lowercased())",
                // A session left open blocks the next start until GitHub drops it.
                pastFloor: true, step: "close the session")
            if answer.status != 204 { log("\(GitHubError(step: "close the session", status: answer.status))") }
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
                            "X-ScaleSetMaxCapacity": "\(cap)",
                        ], timeout: 120, step: "read messages")
                }
            } catch let e as GitHubError where e.status == nil {
                // A dropped connection: the same session, after a pause.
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
            await acquireIfWanted()
        }
    }

    /// False when the envelope cannot be read.
    private func handleBatch(_ body: Data) async throws -> Bool {
        guard let envelope = try? decodeGitHub(MessageEnvelope.self, body, step: "read messages") else { return false }
        if envelope.messageType == "RunnerScaleSetJobMessages", let text = envelope.body {
            if let list = try? JSONDecoder().decode([Lenient<JobMessage>].self, from: Data(text.utf8)) {
                for item in list {
                    if let m = item.value { await handle(m) } else { log("a job message could not be read; skipped") }
                }
            } else {
                log("a message could not be read; skipped")
            }
        }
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

    private func generateConfig(_ name: String) async throws -> String {
        guard let set = scaleSetID else { throw GitHubError(step: "no scale set", status: nil) }
        let step = "get a one-job runner config"
        let answer = try await service(
            "POST", "_apis/runtime/runnerscalesets/\(set)/generatejitconfig",
            body: try JSONEncoder().encode(["name": name, "workFolder": ""]), step: step)
        guard answer.status == 200 else { throw GitHubError(step: step, status: answer.status) }
        let config = try decodeGitHub(JITConfig.self, answer.body, step: step).encodedJITConfig
        // Base64 only, so the VM's script reads exactly what GitHub meant.
        guard !config.isEmpty, config.utf8.count <= Offer.maxConfig,
            config.wholeMatch(of: /[A-Za-z0-9+\/=]+/) != nil
        else { throw GitHubError(step: "\(step): unusable answer", status: nil) }
        return config
    }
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
