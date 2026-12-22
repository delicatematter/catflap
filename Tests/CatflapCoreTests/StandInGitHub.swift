import Foundation
import Network

@testable import CatflapCore
@testable import CatflapShared

/// GitHub's side of the scale set calls, on loopback, for the tests. It acts
/// like the service where the tests need it: an acquired job is assigned
/// soon after, and an unacknowledged message comes back on the next poll.
/// GitHub's own client never relies on the JobAssigned message, so a test can
/// turn it off.
final class StandInGitHub: @unchecked Sendable {
    struct Request {
        var method: String
        var path: String
        var query: [String: String]
        var headers: [String: String]
        var body: Data
    }

    let pat = "github_pat_standin_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    let registrationToken = "reg_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    /// The newest set's id, which the session calls use; with none, the id the next one gets.
    var scaleSetID: Int { lock.withLock { sets.keys.max() ?? nextSetID } }
    /// Each set gets a new id, so a deleted set is never mistaken for the one created after it.
    private var nextSetID = 7

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "catflap-standin")
    private var listener: NWListener?
    private(set) var port: UInt16 = 0

    private var _requests: [Request] = []
    private var adminTokens: [String] = []
    private var queueTokens: [String] = []
    /// The scale sets by id: the runner group each lives in, and its labels. Nil labels are left out of the find answer.
    private var sets: [Int: (group: Int, labels: [String]?)] = [:]
    private var sessionOpen: String?
    private var messages: [(id: Int, body: Data)] = []
    private var nextMessageID = 1
    private var available: Set<Int64> = []
    private var acquiredIDs: Set<Int64> = []
    private var jobs: [Int64: (repo: String, name: String, ref: String)] = [:]
    /// Jobs assigned to the scale set and not completed: the statistics' demand.
    private var assignedIDs: Set<Int64> = []
    /// Assigned jobs named by `jobId`.
    private var assignedJobIDs: Set<String> = []
    /// Assigned jobs a runner started, by either id.
    private var runningIDs: Set<String> = []
    private var nextRunnerID: Int64 = 1

    // Set by a test before or while the scheduler runs.
    var sessionConflicts = 0
    /// As GitHub: a session can be opened only while none is open.
    var oneSession = false
    var expireQueueTokenOnce = false
    /// Polls answered with half a body and a closed connection.
    var cutPolls = 0
    var oversizedPolls = 0
    /// Seconds an admin token lives.
    var adminLifetime: TimeInterval = 3600
    var hold: TimeInterval = 0.2
    var jitConfig: (String) -> String = { Data("jit-for-\($0)".utf8).base64EncodedString() }
    /// Addresses the answers name in place of the stand-in's own.
    var serviceAddress: String?
    var queueAddress: String?
    /// Every poll gets this status.
    var pollStatus: Int?
    /// Polls answered with a redirect to `/stolen` on the stand-in.
    var redirectPolls = 0
    /// Seconds an acquire answer waits after its JobAssigned is queued.
    var acquireDelay: TimeInterval = 0
    /// Not nil: every acquire is answered with this status, after `acquireDelay`.
    var acquireStatus: Int?
    /// Registration-token asks answered with a 500.
    var failedRegistrations = 0
    /// Whether an acquire queues a JobAssigned message.
    var assignedMessages = true
    /// The statistics a new session reports, if not the stand-in's own count.
    var sessionStatistics: [String: Int]?
    /// False: `jobId` still counts in the statistics but is left out of the messages.
    var sendsJobIds = true
    /// What a scale set's delete answers; the set is gone only on 204 or 404.
    var deleteStatus = 204
    /// Scale set creates answered with a 500.
    var failedCreates = 0
    /// How long a one-job config's answer waits.
    var jitDelay: TimeInterval = 0
    /// The organization's runner groups besides Default, by name.
    var runnerGroups: [String: Int] = [:]
    /// Not nil: every runner group lookup gets this status and body.
    var runnerGroupAnswer: (status: Int, body: Any)?

    /// A scale set there before the scheduler starts, with its id. Nil labels are left out of the find answer.
    @discardableResult func existingScaleSet(labels: [String]?, group: Int = GitHubTarget.defaultGroupID) -> Int {
        lock.withLock {
            defer { nextSetID += 1 }
            sets[nextSetID] = (group, labels)
            return nextSetID
        }
    }

    /// The id of each set there now, and the group it lives in.
    var setGroups: [Int: Int] { lock.withLock { sets.mapValues(\.group) } }

    /// Its owner, or another Mac with the same name, deleted it: its id and session are gone.
    func deleteScaleSetElsewhere() {
        lock.withLock {
            sets = [:]
            sessionOpen = nil
            queueTokens = []
        }
    }

    /// The labels of each scale set created, in order.
    var createdLabels: [[String]] {
        requests.filter { $0.method == "POST" && $0.path.hasSuffix("/runnerscalesets") }.map {
            ((try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any])?["labels"] as? [[String: String]] ?? [])
                .compactMap { $0["name"] }
        }
    }

    /// The runner group id of each scale set created, in order.
    var createdGroups: [Int] {
        requests.filter { $0.method == "POST" && $0.path.hasSuffix("/runnerscalesets") }.compactMap {
            (try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any])?["runnerGroupId"] as? Int
        }
    }

    /// Jobs GitHub assigned to the scale set with no message, as before a session opens.
    func assignWithoutMessage(_ ids: [Int64]) { lock.withLock { assignedIDs.formUnion(ids) } }

    /// Every admin token given so far stops working.
    func revokeAdminTokens() { lock.withLock { adminTokens = [] } }

    var requests: [Request] { lock.withLock { _requests } }
    var api: URL { URL(string: "http://127.0.0.1:\(port)")! }
    var tokens: [String] { lock.withLock { [pat, registrationToken] + adminTokens + queueTokens } }
    var isSessionOpen: Bool { lock.withLock { sessionOpen != nil } }
    func count(_ method: String, _ suffix: String) -> Int {
        requests.filter { $0.method == method && $0.path.hasSuffix(suffix) }.count
    }
    var polls: Int { requests.filter { $0.method == "GET" && $0.path == "/queue" }.count }

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] c in self?.serve(c) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        port = listener.port?.rawValue ?? 0
        self.listener = listener
    }

    func stop() { listener?.cancel() }

    func target(
        name: String = "catflap-test", guest: Guest = .linux, accepts: [String]? = nil,
        group: String = GitHubTarget.defaultGroup
    ) throws -> GitHubTarget {
        let api = api
        return try GitHubTarget(
            organization: "acme", name: name, guest: guest, accepts: accepts ?? GuestLabels.standard[guest], group: group,
            hosts: GitHubHosts(api: api) { $0.scheme == "http" && $0.host() == "127.0.0.1" && $0.port == api.port })
    }

    // MARK: What a test sends

    /// One message holding `jobs`, as GitHub batches them. Its statistics
    /// count the assignments, starts and completions it holds, unless
    /// `statistics` gives them.
    func push(_ jobs: [[String: Any]], statistics: [String: Int]? = nil) {
        lock.withLock {
            for m in jobs {
                let type = m["messageType"] as? String
                let key: String
                if let job = m["jobId"] as? String {
                    key = "job " + job
                    if type == "JobAssigned" { assignedJobIDs.insert(job) }
                    if type == "JobCompleted" { assignedJobIDs.remove(job) }
                } else {
                    guard let id = m["runnerRequestId"] as? Int64 else { continue }
                    key = "request \(id)"
                    switch type {
                    case "JobAssigned": assignedIDs.insert(id)
                    case "JobCompleted": assignedIDs.remove(id)
                    default: break
                    }
                }
                if type == "JobStarted" { runningIDs.insert(key) }
                if type == "JobCompleted" { runningIDs.remove(key) }
            }
        }
        let sent = sendsJobIds ? jobs : jobs.map { $0.filter { $0.key != "jobId" } }
        let text = String(decoding: (try? JSONSerialization.data(withJSONObject: sent)) ?? Data(), as: UTF8.self)
        pushEnvelope(["messageType": "RunnerScaleSetJobMessages", "body": text], statistics: statistics)
    }

    func pushEnvelope(_ fields: [String: Any], statistics given: [String: Int]? = nil) {
        lock.withLock {
            var envelope = fields
            envelope["messageId"] = nextMessageID
            envelope["statistics"] = given ?? statistics
            messages.append((nextMessageID, (try? JSONSerialization.data(withJSONObject: envelope)) ?? Data()))
            nextMessageID += 1
        }
    }

    func pushRaw(_ data: Data) {
        lock.withLock {
            messages.append((nextMessageID, data))
            nextMessageID += 1
        }
    }

    /// Shaped like GitHub's: the run id is the job's id plus 20 billion, and `ref` is
    /// what the workflow ref ends in. A pull request's is `refs/pull/<n>/merge`.
    func job(
        _ type: String, _ id: Int64, runner: String? = nil, repo: String = "acme/app", name: String = "build",
        ref: String = "refs/heads/main", jobId: String? = nil
    ) -> [String: Any] {
        var m: [String: Any] = [
            "messageType": type, "runnerRequestId": id, "repositoryName": repo, "jobDisplayName": name,
            "ownerName": "acme", "workflowRunId": 20_000_000_000 + id,
            "jobWorkflowRef": "\(repo)/.github/workflows/ci.yml@\(ref)",
            "eventName": ref.hasPrefix("refs/pull/") ? "pull_request" : "push",
        ]
        if let runner { m["runnerName"] = runner }
        if let jobId { m["jobId"] = jobId }
        if type == "JobAvailable" {
            lock.withLock {
                available.insert(id)
                jobs[id] = (repo, name, ref)
            }
        }
        return m
    }

    /// Runner names given out, in order.
    var runnerNames: [String] {
        requests.filter { $0.path.hasSuffix("/generatejitconfig") }.compactMap {
            (try? JSONSerialization.jsonObject(with: $0.body) as? [String: String])?["name"]
        }
    }

    var acquired: Set<Int64> { lock.withLock { acquiredIDs } }

    /// Runner registrations removed, by id.
    var removedRunners: [Int64] {
        requests.filter { $0.method == "DELETE" && $0.path.hasPrefix("/as/_apis/distributedtask/pools/0/agents/") }
            .compactMap { Int64($0.path.split(separator: "/").last ?? "") }
    }

    /// Called with the lock held.
    private var statistics: [String: Int] {
        [
            "totalAssignedJobs": assignedIDs.count + assignedJobIDs.count, "totalAvailableJobs": available.count,
            "totalRunningJobs": runningIDs.count,
        ]
    }

    /// The capacity header of each poll, in order.
    var headers: [String] { requests.filter { $0.path == "/queue" }.compactMap { $0.headers["x-scalesetmaxcapacity"] } }

    // MARK: HTTP

    private func serve(_ c: NWConnection) {
        c.start(queue: queue)
        read(c, Data())
    }

    private func read(_ c: NWConnection, _ sofar: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            guard let self else { return }
            var buf = sofar
            if let data { buf.append(data) }
            if let request = Self.parse(buf) {
                self.handle(request, c)
            } else if done || error != nil {
                c.cancel()
            } else {
                self.read(c, buf)
            }
        }
    }

    private static func parse(_ buf: Data) -> Request? {
        guard let end = buf.firstRange(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buf[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = head[0].split(separator: " ")
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in head.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let body = buf[end.upperBound...]
        guard body.count >= length else { return nil }
        // A server reads `+` in a query as a space.
        let parts = URLComponents(string: String(first[1]).replacingOccurrences(of: "+", with: "%20"))
        var query: [String: String] = [:]
        for item in parts?.queryItems ?? [] { query[item.name] = item.value ?? "" }
        return Request(
            method: String(first[0]), path: parts?.path ?? "", query: query, headers: headers, body: Data(body.prefix(length)))
    }

    private func respond(_ c: NWConnection, _ status: Int, _ body: Any? = nil) {
        let data = body.flatMap { try? JSONSerialization.data(withJSONObject: $0) } ?? Data()
        respondRaw(c, status, data)
    }

    private func respondRaw(_ c: NWConnection, _ status: Int, _ data: Data) {
        let head = "HTTP/1.1 \(status) X\r\nContent-Type: application/json\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
        c.send(content: Data(head.utf8) + data, completion: .contentProcessed { _ in c.cancel() })
    }

    private func jwt(expiresIn: TimeInterval) -> String {
        func b64(_ s: String) -> String {
            Data(s.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
        }
        let exp = Int(Date().timeIntervalSince1970 + expiresIn)
        return "\(b64(#"{"alg":"none"}"#)).\(b64(#"{"exp":\#(exp),"n":"\#(UUID())"}"#)).sig\(UUID().uuidString.prefix(8))"
    }

    private func handle(_ r: Request, _ c: NWConnection) {
        lock.withLock { _requests.append(r) }
        let auth = r.headers["authorization"] ?? ""
        let admin = lock.withLock { adminTokens.last.map { "Bearer \($0)" } }
        let queueToken = lock.withLock { queueTokens.last.map { "Bearer \($0)" } }
        let set = "/as/_apis/runtime/runnerscalesets"

        switch (r.method, r.path) {
        case ("POST", "/orgs/acme/actions/runners/registration-token"):
            guard auth == "Bearer \(pat)" else { return respond(c, 401) }
            if lock.withLock({ () -> Bool in
                if failedRegistrations > 0 {
                    failedRegistrations -= 1
                    return true
                }
                return false
            }) { return respond(c, 500) }
            respond(c, 201, ["token": registrationToken, "expires_at": "2099-01-01T00:00:00Z"])
        case ("POST", "/actions/runner-registration"):
            guard auth == "RemoteAuth \(registrationToken)" else { return respond(c, 401) }
            let token = jwt(expiresIn: adminLifetime)
            lock.withLock { adminTokens.append(token) }
            respond(c, 200, ["url": serviceAddress ?? "\(api.absoluteString)/as/", "token": token])
        case ("GET", set):
            guard auth == admin, r.query["api-version"] == "6.0-preview" else { return respond(c, 401) }
            let inGroup = lock.withLock { sets.filter { "\($0.value.group)" == r.query["runnerGroupId"] } }
            let value: [[String: Any]] = inGroup.sorted { $0.key < $1.key }.map { id, set in
                var found: [String: Any] = ["id": id, "name": r.query["name"] ?? ""]
                if let labels = set.labels { found["labels"] = labels.map { ["name": $0, "type": "System"] } }
                return found
            }
            respond(c, 200, ["count": value.count, "value": value])
        case ("POST", set):
            guard auth == admin else { return respond(c, 401) }
            if lock.withLock({ () -> Bool in
                if failedCreates > 0 {
                    failedCreates -= 1
                    return true
                }
                return false
            }) { return respond(c, 500) }
            let body = try? JSONSerialization.jsonObject(with: r.body) as? [String: Any]
            let labels = (body?["labels"] as? [[String: String]])?.compactMap { $0["name"] }
            let id = lock.withLock {
                defer { nextSetID += 1 }
                sets[nextSetID] = (body?["runnerGroupId"] as? Int ?? 0, labels)
                return nextSetID
            }
            respond(c, 200, ["id": id, "name": "x"])
        case ("GET", "/as/_apis/runtime/runnergroups/"):
            guard auth == admin, r.query["api-version"] == "6.0-preview" else { return respond(c, 401) }
            if let answer = lock.withLock({ runnerGroupAnswer }) { return respond(c, answer.status, answer.body) }
            let id = lock.withLock { runnerGroups[r.query["groupName"] ?? ""] }
            let value: [[String: Any]] = id.map { [["id": $0, "name": r.query["groupName"] ?? "", "isDefaultGroup": false]] } ?? []
            respond(c, 200, ["count": value.count, "value": value])
        case ("DELETE", let p) where p.hasPrefix("\(set)/") && Int(p.dropFirst(set.count + 1)) != nil:
            guard auth == admin else { return respond(c, 401) }
            let id = Int(p.dropFirst(set.count + 1)) ?? 0
            let status = lock.withLock { () -> Int in
                guard sets[id] != nil else { return 404 }
                if deleteStatus == 204 || deleteStatus == 404 { sets[id] = nil }
                return deleteStatus
            }
            respond(c, status)
        case ("POST", "\(set)/\(scaleSetID)/sessions"):
            guard auth == admin else { return respond(c, 401) }
            let conflict = lock.withLock { () -> Bool in
                if sessionConflicts > 0 {
                    sessionConflicts -= 1
                    return true
                }
                return oneSession && sessionOpen != nil
            }
            if conflict { return respond(c, 409, ["typeName": "Conflict", "message": "a session is open"]) }
            respond(c, 200, newSession())
        case ("PATCH", let p) where p.hasPrefix("\(set)/\(scaleSetID)/sessions/"):
            guard auth == admin else { return respond(c, 401) }
            respond(c, 200, newSession())
        case ("DELETE", let p) where p.hasPrefix("\(set)/\(scaleSetID)/sessions/"):
            guard auth == admin else { return respond(c, 401) }
            lock.withLock { sessionOpen = nil }
            respond(c, 204)
        case ("POST", "\(set)/\(scaleSetID)/acquirejobs"):
            guard auth == queueToken else { return respond(c, 401) }
            if let status = lock.withLock({ acquireStatus }) {
                let delay = lock.withLock { acquireDelay }
                queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.respond(c, status) }
                return
            }
            let ids = (try? JSONSerialization.jsonObject(with: r.body) as? [Int64]) ?? []
            let got = lock.withLock { () -> [Int64] in
                let got = ids.filter { available.contains($0) && !acquiredIDs.contains($0) }
                acquiredIDs.formUnion(got)
                available.subtract(got)
                assignedIDs.formUnion(got)
                return got
            }
            for id in got where assignedMessages {
                let j = lock.withLock { jobs[id] } ?? ("acme/app", "build", "refs/heads/main")
                push([job("JobAssigned", id, repo: j.repo, name: j.name, ref: j.ref)])
            }
            let answer: [String: Any] = ["count": got.count, "value": got]
            if acquireDelay > 0 {
                let data = (try? JSONSerialization.data(withJSONObject: answer)) ?? Data()
                queue.asyncAfter(deadline: .now() + acquireDelay) { [weak self] in self?.respondRaw(c, 200, data) }
            } else {
                respond(c, 200, answer)
            }
        case ("POST", "\(set)/\(scaleSetID)/generatejitconfig"):
            guard auth == admin else { return respond(c, 401) }
            let name = (try? JSONSerialization.jsonObject(with: r.body) as? [String: String])?["name"] ?? ""
            let id = lock.withLock { () -> Int64 in
                defer { nextRunnerID += 1 }
                return nextRunnerID
            }
            let answer: [String: Any] = [
                "runner": ["id": id, "name": name, "runnerScaleSetId": scaleSetID], "encodedJITConfig": jitConfig(name),
            ]
            let delay = lock.withLock { jitDelay }
            guard delay > 0 else { return respond(c, 200, answer) }
            let data = (try? JSONSerialization.data(withJSONObject: answer)) ?? Data()
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.respondRaw(c, 200, data) }
        case ("DELETE", let p) where p.hasPrefix("/as/_apis/distributedtask/pools/0/agents/"):
            guard auth == admin else { return respond(c, 401) }
            respond(c, 204)
        case ("GET", "/queue"):
            if lock.withLock({ () -> Bool in
                if expireQueueTokenOnce {
                    expireQueueTokenOnce = false
                    return true
                }
                return false
            }) { return respond(c, 401) }
            guard auth == queueToken else { return respond(c, 401) }
            if let status = pollStatus { return respond(c, status) }
            if lock.withLock({ () -> Bool in
                if redirectPolls > 0 {
                    redirectPolls -= 1
                    return true
                }
                return false
            }) {
                let head = "HTTP/1.1 302 X\r\nLocation: \(api.absoluteString)/stolen\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                return c.send(content: Data(head.utf8), completion: .contentProcessed { _ in c.cancel() })
            }
            if lock.withLock({ () -> Bool in
                if cutPolls > 0 {
                    cutPolls -= 1
                    return true
                }
                return false
            }) {
                let head = "HTTP/1.1 200 X\r\nContent-Length: 100\r\nConnection: close\r\n\r\n{\"messageId\""
                return c.send(content: Data(head.utf8), completion: .contentProcessed { _ in c.cancel() })
            }
            if lock.withLock({ () -> Bool in
                if oversizedPolls > 0 {
                    oversizedPolls -= 1
                    return true
                }
                return false
            }) { return respondRaw(c, 200, Data(repeating: 0x20, count: (1 << 20) + 10)) }
            let last = Int(r.query["lastMessageId"] ?? "0") ?? 0
            poll(c, after: last, until: Date().addingTimeInterval(hold))
        case ("DELETE", let p) where p.hasPrefix("/queue/"):
            guard auth == queueToken else { return respond(c, 401) }
            let id = Int(p.dropFirst("/queue/".count)) ?? -1
            lock.withLock { messages.removeAll { $0.id == id } }
            respond(c, 204)
        default:
            respond(c, 404)
        }
    }

    private func newSession() -> [String: Any] {
        let token = "queue_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let id = UUID().uuidString
        lock.withLock {
            queueTokens.append(token)
            sessionOpen = id
        }
        return [
            "sessionId": id, "ownerName": "catflap", "messageQueueUrl": queueAddress ?? "\(api.absoluteString)/queue",
            "messageQueueAccessToken": token, "statistics": lock.withLock { sessionStatistics ?? statistics },
        ]
    }

    private func poll(_ c: NWConnection, after last: Int, until deadline: Date) {
        let next = lock.withLock { messages.first { $0.id > last } ?? messages.first }
        if let next { return respondRaw(c, 200, next.body) }
        if Date() >= deadline { return respond(c, 202) }
        queue.asyncAfter(deadline: .now() + 0.02) { [weak self] in self?.poll(c, after: last, until: deadline) }
    }
}
