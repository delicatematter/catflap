import CatflapShared
import Foundation

/// A source of jobs. The core names no scheduler; each kind sits behind this.
/// A scheduler is not trusted: it chooses the job, and settings set
/// everything else. A class, so a save can tell a kept scheduler from a new one.
public protocol Scheduler: AnyObject, Sendable {
    /// Returns once a job waits. Called only while a slot is free.
    func nextOffer() async throws -> Offer
    /// Returns once the scheduler says the offer's job started, with the job's
    /// label if the scheduler learned it only then. Cancelled when the VM ends first.
    func started(_ id: Offer.ID) async throws -> JobLabel?
    /// Returns once the scheduler says the offer's job is over, with how it
    /// ended. The VM is stopped if it still runs `Dispatcher.doneGrace` later.
    /// Throws at once if the scheduler gives no results; the VM's exit code then counts.
    func done(_ id: Offer.ID) async throws -> JobResult
    /// How the offer's VM ended.
    func ended(_ id: Offer.ID, _ ending: Ending) async
    /// Runs alongside `serve` until cancelled, for a scheduler that keeps a
    /// connection, and tells `report` each change of it. Cleans up before it returns.
    func run(_ report: @escaping @Sendable (Connection) -> Void) async
    /// The guest its jobs run in.
    var guest: Guest { get }
}

extension Scheduler {
    public var guest: Guest { .linux }

    public func done(_ id: Offer.ID) async throws -> JobResult {
        throw CatflapError("this scheduler gives no results")
    }

    /// A scheduler that keeps no connection can always offer.
    public func run(_ report: @escaping @Sendable (Connection) -> Void) async { report(.connected) }
}

/// Whether a scheduler can hand over jobs now. The reason is the entry's name
/// and what failed, like `example-org: HTTP 403`: no secret, no address.
public enum Connection: Sendable, Equatable {
    /// Nil until a try has failed.
    case notConnected(String?)
    case connected
}

/// One job a scheduler has waiting.
public struct Offer: Sendable {
    public struct ID: Hashable, Sendable {
        public var raw: String
        public init(_ raw: String) { self.raw = raw }
    }

    public static let maxLabel = 80
    public static let maxConfig = 64 * 1024

    public var id: ID
    public var label: JobLabel
    /// Reaches the VM, and nowhere else, as `CATFLAP_OFFER` in base64.
    public var config: Data

    public init(id: ID, label: JobLabel, config: Data) {
        self.id = id
        self.label = label
        self.config = config
    }

    public init(id: ID, label: String, config: Data) {
        self.init(id: id, label: JobLabel(name: label), config: config)
    }

    public static var maxSystem: Int { 40 }

    /// A system line's words made safe to show: cleaned like a label, at most
    /// `maxSystem` characters, nil if empty.
    static func cleanSystem(_ raw: String) -> String? {
        let s = cleanLabel(raw).trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? nil : String(s.prefix(maxSystem)).trimmingCharacters(in: .whitespaces)
    }

    /// A label that is safe to show: no control or format characters, at most
    /// `maxLabel` characters.
    public static func cleanLabel(_ raw: String) -> String {
        var out = ""
        var count = 0
        for scalar in raw.unicodeScalars.prefix(4 * maxLabel) {
            if count == maxLabel { break }
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned:
                continue
            default:
                out.unicodeScalars.append(scalar)
                count += 1
            }
        }
        return out
    }
}

/// What a scheduler tells of a job. Shown, never acted on.
public struct JobLabel: Sendable, Equatable {
    public var repository: String?
    /// The job's name, or `Waiting for a job` until a message names it.
    public var name: String
    /// What the job runs for: `#2903`, or a branch or tag like `main`.
    public var ref: String?

    public init(repository: String? = nil, name: String, ref: String? = nil) {
        self.repository = repository
        self.name = name
        self.ref = ref
    }

    public static let maxShortRef = 18

    /// A counted runner's, until a message names its job.
    public static let counted = JobLabel(name: "Waiting for a job")

    /// The row's words without the ref: `app: build`. The owner is left out
    /// so the name fits; the details show `acme/app`.
    public var text: String {
        Offer.cleanLabel(repository.map { "\($0.split(separator: "/").last.map(String.init) ?? $0): \(name)" } ?? name)
    }

    /// The ref as a row shows it: past 18 characters, cut in the middle, so
    /// `feature/…-cleanup` keeps both ends.
    public var shortRef: String? {
        guard let ref else { return nil }
        guard ref.count > Self.maxShortRef else { return ref }
        let keep = Self.maxShortRef - 1
        return ref.prefix(keep - keep / 2) + "…" + ref.suffix(keep / 2)
    }

    /// The name and its ref, for a notification: `app: build (#2903)`.
    public var titled: String { shortRef.map { "\(text) (\($0))" } ?? text }

    /// Each part cleaned and cut on its own, so a long name never cuts the ref.
    public var cleaned: JobLabel {
        JobLabel(
            repository: repository.map(Offer.cleanLabel), name: Offer.cleanLabel(name),
            ref: ref.map(Offer.cleanLabel))
    }
}

/// How a scheduler says a job ended. The words come from outside, so only
/// known ones count; anything else is `unknown`.
public enum JobResult: Sendable, Equatable {
    case succeeded
    case cancelled
    case failed
    case unknown

    init(word: String?) {
        switch word?.lowercased() {
        case "succeeded": self = .succeeded
        case "canceled", "cancelled": self = .cancelled
        case "failed": self = .failed
        default: self = .unknown
        }
    }
}

/// How an offer's VM ended, as the scheduler hears it.
public enum Ending: Sendable, Equatable, CustomStringConvertible {
    case outcome(Outcome)
    /// Catflap stopped it: by id, or at shutdown.
    case stopped
    /// No VM ran, it could not finish, or its runner exited 0 with no job or no result.
    case failed(String)
    /// The scheduler said the job failed, or gave no known result, and its VM ended by itself.
    case jobFailed
    /// The scheduler said the job failed, and the VM still ran after the
    /// grace, so Catflap stopped it.
    case runnerLost

    public var description: String {
        switch self {
        case .outcome(let o): "\(o)"
        case .stopped: "stopped"
        case .failed(let why): "failed: \(why)"
        case .jobFailed: "failed"
        case .runnerLost: "failed: runner lost"
        }
    }
}

/// The scheduler a settings entry names, for jobs in `guest`, accepting the
/// guest's labels. `github` needs the token.
public func makeScheduler(
    _ settings: SchedulerSettings, guest: Guest, accepts: [String], slots: FreeSlots, memory: ScaleSetMemory,
    token: String?, log: @escaping @Sendable (String) -> Void
) throws -> any Scheduler {
    switch settings.kind {
    case "github":
        let target = try GitHubTarget(options: settings.options, guest: guest, accepts: accepts)
        guard let token else {
            throw CatflapError("no GitHub token: run 'catflap credential set github'")
        }
        return GitHubScheduler(
            target: target, token: token, freeSlots: { slots.free(guest) }, paused: { slots.paused },
            lowOnDisk: { slots.lowOnDisk(guest) }, building: { slots.building(guest) }, clock: ContinuousClock(),
            memory: memory, log: log)
    default:
        throw CatflapError("no scheduler kind \(Offer.cleanLabel(settings.kind))")
    }
}

/// `inner`, whose jobs run in `guest`: a macOS runner is a scheduler of the
/// settings' kind under the name with the guest's suffix.
final class GuestScheduler: Scheduler {
    let inner: any Scheduler
    let guest: Guest

    init(_ inner: any Scheduler, guest: Guest) {
        self.inner = inner
        self.guest = guest
    }

    func nextOffer() async throws -> Offer { try await inner.nextOffer() }
    func started(_ id: Offer.ID) async throws -> JobLabel? { try await inner.started(id) }
    func done(_ id: Offer.ID) async throws -> JobResult { try await inner.done(id) }
    func ended(_ id: Offer.ID, _ ending: Ending) async { await inner.ended(id, ending) }
    func run(_ report: @escaping @Sendable (Connection) -> Void) async { await inner.run(report) }
}
