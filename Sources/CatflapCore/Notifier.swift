import AppKit
import Foundation
import UserNotifications
import os

/// What the dispatcher reports about a job, for the notifier. The same two
/// moments that write the `starting` and `ended` log lines and move the menu rows.
public enum JobEvent: Sendable, Equatable {
    /// The VM runs the job.
    case started(label: String)
    /// `runTime` is nil when the job never started.
    case ended(label: String, ending: Ending, diskFull: Bool = false, runTime: TimeInterval?)

    /// Only the job's name and ref, the outcome word and the run time.
    public var body: String {
        switch self {
        case .started(let label):
            return "\(label) started"
        case .ended(let label, let ending, let diskFull, let runTime):
            let word =
                switch ending {
                case .outcome(.exited(0)): "finished"
                case .outcome(.timedOut): "timed out"
                case .stopped: "stopped"
                case .runnerLost: "failed: runner lost"
                case .outcome, .failed: "failed"
                }
            return "\(label) \(word)" + (diskFull ? ", disk full" : "") + (runTime.map { " in \(MenuModel.duration($0))" } ?? "")
        }
    }
}

/// What macOS lets Catflap do with notifications.
public enum NotificationPermission: Sendable, Equatable {
    /// macOS has not asked the owner yet.
    case notAsked
    case allowed
    case denied
}

/// Where a notification goes. The app's is the macOS notification center.
/// It only passes calls on; `JobAnnouncer` decides when to ask and post.
public protocol JobNotifier: Sendable {
    func permission() async -> NotificationPermission
    /// Shows macOS's one-time prompt. True when the owner allows.
    func ask() async throws -> Bool
    /// Posts one notification titled Catflap.
    func post(_ body: String) async throws
    /// Opens the Notifications pane of System Settings.
    func openSettings()
}

/// Turns job events into notifications, in order, unless switched off.
/// The first post with permission not asked asks macOS; once denied it never
/// asks again. Each change of permission and each refused post is logged.
public final class JobAnnouncer: Sendable {
    private enum Item {
        case post(String)
        case drained(CheckedContinuation<Void, Never>)
    }

    private let on: OSAllocatedUnfairLock<Bool>
    /// Nil until first read.
    private let known = OSAllocatedUnfairLock<NotificationPermission?>(initialState: nil)
    private let notifier: any JobNotifier
    private let log: @Sendable (String) -> Void
    private let queue: AsyncStream<Item>.Continuation

    public init(notifier: any JobNotifier, enabled: Bool, log: @escaping @Sendable (String) -> Void = { _ in }) {
        on = OSAllocatedUnfairLock(initialState: enabled)
        self.notifier = notifier
        self.log = log
        let (stream, queue) = AsyncStream.makeStream(of: Item.self)
        self.queue = queue
        Task { [known] in
            for await item in stream {
                switch item {
                case .post(let body):
                    await Self.post(body, notifier: notifier, known: known, log: log)
                case .drained(let done): done.resume()
                }
            }
        }
    }

    deinit { queue.finish() }

    public var enabled: Bool {
        get { on.withLock { $0 } }
        set { on.withLock { $0 = newValue } }
    }

    /// macOS denies notifications, as last read.
    public var denied: Bool { known.withLock { $0 } == .denied }

    public func announce(_ event: JobEvent) {
        if enabled { queue.yield(.post(event.body)) }
    }

    /// Reads the permission again, without asking.
    @discardableResult public func refresh() async -> NotificationPermission {
        await Self.read(notifier, known: known, log: log)
    }

    /// Returns once everything announced so far is posted. Quit waits for it,
    /// or the process can exit before the last job's end is posted.
    public func drain() async {
        await withCheckedContinuation { done in
            if case .terminated = queue.yield(.drained(done)) { done.resume() }
        }
    }

    private static func post(
        _ body: String, notifier: any JobNotifier, known: OSAllocatedUnfairLock<NotificationPermission?>,
        log: @Sendable (String) -> Void
    ) async {
        var permission = await read(notifier, known: known, log: log)
        if permission == .notAsked {
            log("notifications: asking macOS for permission")
            let allowed: Bool
            do { allowed = try await notifier.ask() } catch {
                log("notifications: the ask failed: \(error.localizedDescription)")
                allowed = false
            }
            let answered: NotificationPermission = allowed ? .allowed : .denied
            known.withLock { $0 = answered }
            permission = answered
            log("notifications: \(allowed ? "allowed" : "denied")")
        }
        guard permission == .allowed else { return }
        do { try await notifier.post(body) } catch {
            log("notifications: macOS refused a post: \(error.localizedDescription)")
        }
    }

    /// Logs a change made outside Catflap, like in System Settings.
    private static func read(
        _ notifier: any JobNotifier, known: OSAllocatedUnfairLock<NotificationPermission?>,
        log: (String) -> Void
    ) async -> NotificationPermission {
        let now = await notifier.permission()
        let before = known.withLock { old in
            defer { old = now }
            return old
        }
        // The first read logs only a denial: that is what explains silence.
        if now != before, now != .notAsked, before != nil || now == .denied {
            log("notifications: macOS has them \(now == .allowed ? "allowed" : "denied")")
        }
        return now
    }
}

/// `UNUserNotificationCenter`. No sound, nothing but the title and body.
public struct SystemNotifier: JobNotifier {
    public init() {}

    private var center: UNUserNotificationCenter { .current() }

    public func permission() async -> NotificationPermission {
        switch await center.notificationSettings().authorizationStatus {
        case .notDetermined: .notAsked
        case .denied: .denied
        // Provisional and ephemeral post too.
        default: .allowed
        }
    }

    public func ask() async throws -> Bool { try await center.requestAuthorization(options: [.alert]) }

    public func post(_ body: String) async throws {
        let content = UNMutableNotificationContent()
        content.title = "Catflap"
        content.body = body
        try await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    public func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
}
