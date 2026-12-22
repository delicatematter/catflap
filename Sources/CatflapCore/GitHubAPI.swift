import CatflapShared
import Foundation
import os

/// Where a GitHub scheduler registers, from its settings: an organization
/// (`https://github.com/ORG`) or a repository (`https://github.com/OWNER/REPO`).
public struct GitHubTarget: Sendable, Equatable {
    /// A GitHub organization's name.
    public var organization: String
    /// This Mac's own name on GitHub: the scale set's name and one of its labels.
    public var name: String
    public var guest: Guest
    /// The guest's labels from Settings, sent with the name.
    public var accepts: [String]
    /// The runner group the scale set lives in, by name: the entry's `group`, else Default.
    public var group: String
    /// Where its tokens may go.
    var hosts: GitHubHosts
    var api: URL { hosts.api }

    /// Sent to GitHub as the scale set's registration URL.
    public var url: String { "https://github.com/\(organization)" }
    /// The path that turns the token into a registration token.
    var registrationTokenPath: String { "orgs/\(organization)/actions/runners/registration-token" }

    public static func == (a: GitHubTarget, b: GitHubTarget) -> Bool {
        a.organization == b.organization && a.name == b.name && a.guest == b.guest && a.accepts == b.accepts
            && a.group == b.group
    }

    /// Its name, then each label it accepts, each once, case aside: GitHub matches labels without case.
    public var labels: [String] {
        var seen = Set<String>()
        return ([name] + accepts).filter { seen.insert($0.lowercased()).inserted }
    }

    /// ARC's chart's limits, and nothing Settings split on or a reader cannot see (docs/architecture/github.md).
    public static func isLabel(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count < 256
            && !s.unicodeScalars.contains {
                separates($0) || [.control, .format].contains($0.properties.generalCategory)
            }
    }

    /// A field's labels: the runs between whitespace, by the test `isLabel` refuses.
    public static func labels(in field: String) -> [String] {
        field.unicodeScalars.split(whereSeparator: separates).map { String(String.UnicodeScalarView($0)) }
    }

    private static func separates(_ c: Unicode.Scalar) -> Bool { c.properties.isWhitespace }

    /// GitHub's rule for an organization's name.
    public static func isOrganization(_ s: String) -> Bool {
        s.count <= 39 && s.wholeMatch(of: /[A-Za-z0-9]+(-[A-Za-z0-9]+)*/) != nil
    }

    static let labelRule = "a github label must be 1 to 255 bytes, with no space, control or invisible character"

    /// The organization's own group.
    public static let defaultGroup = "Default"
    /// Default's id, as in GitHub's client.
    static let defaultGroupID = 1

    /// A runner group's name may hold spaces, but not at either end, and no
    /// control, invisible, line or paragraph separator character.
    public static func isGroup(_ s: String) -> Bool {
        guard let first = s.unicodeScalars.first, let last = s.unicodeScalars.last else { return false }
        return !first.properties.isWhitespace && !last.properties.isWhitespace
            && !s.unicodeScalars.contains {
                [.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
            }
    }

    static let groupRule = "a runner group must be its name, with no space at either end and no control or invisible character"

    public static func isName(_ s: String) -> Bool { s.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]{0,63}/) != nil }

    /// A Name in Settings: every scale set name made from it, up to `<name>-macos-gpu`, is a name.
    public static func isOwnName(_ s: String) -> Bool { Guest.allCases.allSatisfy { isName(s + $0.suffix) } }

    /// A computer name as a valid Name: lowercased, each run of other
    /// characters one `-`, cut so `isOwnName` holds. `catflap` if nothing is left.
    public static func machineName(_ computer: String?) -> String {
        let longest = Guest.allCases.map(\.suffix.count).max() ?? 0
        let name = (computer ?? "").lowercased()
            .replacing(/[^a-z0-9._-]+/, with: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: "-._"))
        let cut = String(name.prefix(64 - longest)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return isOwnName(cut) ? cut : SettingsForm.GitHub.defaultName
    }

    public init(options: [String: String], guest: Guest, accepts: [String]) throws {
        guard let organization = options["organization"], let name = options["name"] else {
            throw CatflapError("the github scheduler needs \"organization\" and \"name\"")
        }
        let unknown = Set(options.keys).subtracting(["organization", "name", "group"])
        guard unknown.isEmpty else {
            throw CatflapError("the github scheduler has no option \(Offer.cleanLabel(unknown.sorted()[0]))")
        }
        try self.init(
            organization: organization, name: name, guest: guest, accepts: accepts,
            group: options["group"] ?? Self.defaultGroup, hosts: try .github())
    }

    init(
        organization: String, name: String, guest: Guest, accepts: [String], group: String, hosts: GitHubHosts
    ) throws {
        guard Self.isOrganization(organization) else {
            throw CatflapError("the github organization must be its name: letters, digits and single hyphens, at most 39")
        }
        guard Self.isName(name) else {
            throw CatflapError("the github name must be 1 to 64 letters, digits, '.', '_' or '-'")
        }
        guard accepts.allSatisfy(Self.isLabel) else { throw CatflapError(Self.labelRule) }
        guard Self.isGroup(group) else { throw CatflapError(Self.groupRule) }
        self.organization = organization
        self.name = name
        self.guest = guest
        self.accepts = accepts
        self.group = group
        self.hosts = hosts
    }
}

/// Where a token may be sent: the REST API, and the Actions service and its
/// queue, which GitHub's answers name. A release build uses only `github()`.
struct GitHubHosts: Sendable {
    /// Calls 1 and 2 go here.
    var api: URL
    /// Whether an address GitHub names may get the admin or queue token.
    var service: @Sendable (URL) -> Bool

    /// The one suffix GitHub's runner docs and source give for the Actions service.
    static let actionsSuffix = ".actions.githubusercontent.com"

    static func github() throws -> GitHubHosts {
        guard let api = URL(string: "https://api.github.com") else { throw CatflapError("bad API URL") }
        return GitHubHosts(api: api) { url in
            url.scheme == "https" && (url.port == nil || url.port == 443)
                && (url.host(percentEncoded: false)?.lowercased().hasSuffix(actionsSuffix) ?? false)
        }
    }

    /// For an address GitHub's answer names.
    func allowsService(_ url: URL) -> Bool { plain(url) && service(url) }

    /// For any request.
    func allows(_ url: URL) -> Bool {
        plain(url) && (service(url) || (url.scheme == api.scheme && url.host() == api.host() && url.port == api.port))
    }

    private func plain(_ url: URL) -> Bool { url.host() != nil && url.user() == nil && url.password() == nil }

    /// Names only the host, cleaned, so a real run that meets an unlisted host says so.
    static func refused(_ url: URL, step: String) -> GitHubError {
        GitHubError(step: "\(step): refused the host \(Offer.cleanLabel(url.host(percentEncoded: false) ?? "?"))", status: nil)
    }
}

struct HTTPAnswer: Sendable {
    var status: Int
    var body: Data
}

/// An error that names the step and never a URL, a token or a body.
struct GitHubError: Error, CustomStringConvertible, Equatable {
    var step: String
    var status: Int?

    var description: String {
        status.map { "\(step): HTTP \($0)" } ?? "\(step): no answer"
    }
}

/// Every answer is cut off at `maxBody` before anything parses it. Redirects
/// are refused and every address is checked against `hosts`, so a token never
/// goes to a host we did not list. Nothing is cached or stored on disk.
final class GitHubHTTP: NSObject, URLSessionTaskDelegate, Sendable {
    /// The largest known answer is a batch of at most 50 job messages, a few KB each.
    static let maxBody = 1 << 20

    private let hosts: GitHubHosts
    private let session: URLSession
    /// A task made in an invalidated session raises an exception, so the
    /// session is invalidated only once no call is in flight.
    private let calls = OSAllocatedUnfairLock(initialState: (closed: false, inFlight: 0))

    init(hosts: GitHubHosts) {
        self.hosts = hosts
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 150
        session = URLSession(configuration: config)
        super.init()
    }

    /// `timeout` bounds the whole call, so a server that trickles bytes cannot hold it.
    func send(
        _ method: String, _ url: URL, headers: [String: String], body: Data? = nil, timeout: TimeInterval = 30,
        step: String
    ) async throws -> HTTPAnswer {
        try await withThrowingTaskGroup(of: HTTPAnswer?.self) { group in
            group.addTask {
                try await self.fetch(method, url, headers: headers, body: body, timeout: timeout, step: step)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(timeout))
                return nil
            }
            defer { group.cancelAll() }
            guard let answer = try await group.next() ?? nil else { throw GitHubError(step: step, status: nil) }
            return answer
        }
    }

    private func fetch(
        _ method: String, _ url: URL, headers: [String: String], body: Data?, timeout: TimeInterval, step: String
    ) async throws -> HTTPAnswer {
        guard hosts.allows(url) else { throw GitHubHosts.refused(url, step: step) }
        guard calls.withLock({ c in
            if c.closed { return false }
            c.inFlight += 1
            return true
        }) else { throw GitHubError(step: "\(step): closed", status: nil) }
        defer {
            let last = calls.withLock { c in
                c.inFlight -= 1
                return c.closed && c.inFlight == 0
            }
            if last { session.invalidateAndCancel() }
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        request.httpBody = body
        request.httpShouldHandleCookies = false
        request.setValue("catflap", forHTTPHeaderField: "User-Agent")
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request, delegate: self)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            throw GitHubError(step: step, status: nil)
        }
        guard let http = response as? HTTPURLResponse else { throw GitHubError(step: step, status: nil) }
        if http.expectedContentLength > Int64(Self.maxBody) {
            throw GitHubError(step: "\(step): answer over \(Self.maxBody) bytes", status: nil)
        }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count > Self.maxBody {
                    throw GitHubError(step: "\(step): answer over \(Self.maxBody) bytes", status: nil)
                }
            }
        } catch let e as GitHubError {
            throw e
        } catch {
            try Task.checkCancellation()
            throw GitHubError(step: step, status: nil)
        }
        return HTTPAnswer(status: http.statusCode, body: data)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }

    func close() {
        let idle = calls.withLock { c in
            c.closed = true
            return c.inFlight == 0
        }
        if idle { session.invalidateAndCancel() } else { session.getAllTasks { $0.forEach { $0.cancel() } } }
    }
}

/// Ignores fields we do not use, as GitHub may add them.
func decodeGitHub<T: Decodable>(_ type: T.Type, _ data: Data, step: String) throws -> T {
    var data = data
    if data.starts(with: [0xEF, 0xBB, 0xBF]) { data.removeFirst(3) }
    do {
        return try JSONDecoder().decode(T.self, from: data)
    } catch {
        throw GitHubError(step: "\(step): unreadable answer", status: nil)
    }
}

// MARK: What GitHub sends. Each field is data: shown, compared or sent back, never run.

struct RegistrationToken: Decodable { var token: String }

struct AdminConnection: Decodable {
    var url: String
    var token: String
}

struct ScaleSet: Decodable {
    struct Label: Decodable { var name: String }
    var id: Int
    var labels: [Label]?
}

/// Runner updates are off: the runner in the image starts fresh for each job.
struct NewScaleSet: Encodable {
    struct Label: Encodable {
        var name: String
        var type = "System"
    }
    struct Setting: Encodable { var disableUpdate = true }

    var name: String
    var runnerGroupId: Int
    var labels: [Label]
    var RunnerSetting = Setting()

    init(_ target: GitHubTarget, group: Int) {
        name = target.name
        runnerGroupId = group
        labels = target.labels.map { Label(name: $0) }
    }
}

struct RunnerGroupList: Decodable {
    struct Group: Decodable {
        var id: Int
        var name: String
    }
    var count: Int
    var value: [Group]
}

struct ScaleSetList: Decodable {
    var count: Int
    var value: [ScaleSet]
}

struct Session: Decodable {
    var sessionId: String
    var messageQueueUrl: String
    var messageQueueAccessToken: String
    var statistics: Statistics?
}

/// GitHub's counts for the scale set. `totalAssignedJobs` counts running jobs too.
/// Each is read into 0...`most`; one that is not a number reads as none.
struct Statistics: Decodable, Equatable {
    static let most = 1000
    var totalAvailableJobs: Int?
    var totalAssignedJobs: Int?
    var totalRunningJobs: Int?
    var totalRegisteredRunners: Int?
    var totalIdleRunners: Int?

    private enum CodingKeys: String, CodingKey {
        case totalAvailableJobs, totalAssignedJobs, totalRunningJobs, totalRegisteredRunners, totalIdleRunners
    }
}

extension Statistics {
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // As a Double, so a number past Int's range still reads. Int(_:) traps on NaN.
        func count(_ key: CodingKeys) -> Int? {
            (try? c.decodeIfPresent(Double.self, forKey: key)).flatMap { $0 }.flatMap { $0.isNaN ? nil : $0 }
                .map { Int(min(max($0, 0), Double(Self.most))) }
        }
        self.init(
            totalAvailableJobs: count(.totalAvailableJobs), totalAssignedJobs: count(.totalAssignedJobs),
            totalRunningJobs: count(.totalRunningJobs), totalRegisteredRunners: count(.totalRegisteredRunners),
            totalIdleRunners: count(.totalIdleRunners))
    }
}

struct AcquiredJobs: Decodable { var value: [Int64] }

struct JITConfig: Decodable {
    struct Runner: Decodable { var id: Int64 }
    var encodedJITConfig: String
    /// The registration to remove if the runner never takes a job.
    var runner: Runner?
}

struct MessageEnvelope: Decodable {
    var messageId: Int
    var messageType: String
    var body: String?
    var statistics: Statistics?
}

/// Every field is optional, so a message missing one is still read.
struct JobMessage: Decodable {
    var messageType: String
    var runnerRequestId: Int64?
    /// The job's identity, as GitHub's client names it. A wrong type drops the field.
    var jobId: Lenient<String>?
    var repositoryName: String?
    var jobDisplayName: String?
    /// `owner/repo/.github/workflows/ci.yml@refs/pull/2903/merge`
    var jobWorkflowRef: Lenient<String>?
    /// Read through `runner`: GitHub sends "" for none.
    var runnerName: String?
    /// Only on `JobCompleted`. Read through `JobResult`, never shown.
    var result: String?
}

extension JobMessage {
    /// The runner's name; nil when GitHub sends none or "".
    var runner: String? { runnerName.flatMap { $0.isEmpty ? nil : $0 } }
}

/// Nil for a malformed element, so one bad message does not spoil the batch.
struct Lenient<T: Decodable>: Decodable {
    var value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

/// The signature is not checked: GitHub checks its own token, and we only
/// want to know when to get a new one.
func jwtExpiry(_ token: String) -> Date? {
    let parts = token.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3 else { return nil }
    var b64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
    struct Claims: Decodable { var exp: Double }
    guard let data = Data(base64Encoded: b64), let claims = try? JSONDecoder().decode(Claims.self, from: data) else {
        return nil
    }
    return Date(timeIntervalSince1970: claims.exp)
}
