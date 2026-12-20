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
    func started(_ id: Offer.ID) async throws -> String?
    /// Returns once the scheduler says the offer's job is over, with how it
    /// ended. The VM is stopped if it still runs `Dispatcher.doneGrace` later.
    func done(_ id: Offer.ID) async throws -> JobResult
    /// How the offer's VM ended.
    func ended(_ id: Offer.ID, _ ending: Ending) async
    /// Runs alongside `serve` until cancelled, for a scheduler that keeps a
    /// connection, and tells `report` each change of it. Cleans up before it returns.
    func run(_ report: @escaping @Sendable (Connection) -> Void) async
}

extension Scheduler {
    public func done(_ id: Offer.ID) async throws -> JobResult {
        while true { try await Task.sleep(for: .seconds(3600)) }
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
    /// Shown, never acted on.
    public var label: String
    /// Reaches the VM, and nowhere else, as `CATFLAP_OFFER` in base64.
    public var config: Data

    public init(id: ID, label: String, config: Data) {
        self.id = id
        self.label = label
        self.config = config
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
    /// No VM ran, or it could not finish.
    case failed(String)
    /// The scheduler said the job failed, and the VM still ran after the
    /// grace, so Catflap stopped it.
    case runnerLost

    public var description: String {
        switch self {
        case .outcome(let o): "\(o)"
        case .stopped: "stopped"
        case .failed(let why): "failed: \(why)"
        case .runnerLost: "failed: runner lost"
        }
    }
}

/// The scheduler a settings entry names. `github` needs the token.
public func makeScheduler(
    _ settings: SchedulerSettings, cap: Int, token: String?, log: @escaping @Sendable (String) -> Void
) throws -> any Scheduler {
    switch settings.kind {
    case "github":
        let target = try GitHubTarget(options: settings.options)
        guard let token else {
            throw CatflapError("no GitHub token: run 'catflap credential set github'")
        }
        return GitHubScheduler(target: target, token: token, cap: cap, clock: ContinuousClock(), log: log)
    default:
        throw CatflapError("no scheduler kind \(Offer.cleanLabel(settings.kind))")
    }
}
