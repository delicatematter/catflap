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
    case ended(label: String, ending: Ending, runTime: TimeInterval?)

    /// Only the job's name, the outcome word and the run time.
    public var body: String {
        switch self {
        case .started(let label):
            return "\(label) started"
        case .ended(let label, let ending, let runTime):
            let word =
                switch ending {
                case .outcome(.exited(0)): "finished"
                case .outcome(.timedOut): "timed out"
                case .stopped: "stopped"
                case .outcome, .failed: "failed"
                }
            return "\(label) \(word)" + (runTime.map { " in \(MenuModel.duration($0))" } ?? "")
        }
    }
}

/// Where a notification goes. The app's is the macOS notification center.
public protocol JobNotifier: Sendable {
    /// Posts one notification titled Catflap. Asks macOS for permission the
    /// first time; posts nothing if it is denied.
    func post(_ body: String) async
    /// macOS has notifications denied for Catflap.
    func isDenied() async -> Bool
    /// Opens the Notifications pane of System Settings.
    func openSettings()
}

/// Turns job events into notifications, in order, unless switched off.
public final class JobAnnouncer: Sendable {
    private enum Item {
        case post(String)
        case drained(CheckedContinuation<Void, Never>)
    }

    private let on: OSAllocatedUnfairLock<Bool>
    private let queue: AsyncStream<Item>.Continuation

    public init(notifier: any JobNotifier, enabled: Bool) {
        on = OSAllocatedUnfairLock(initialState: enabled)
        let (stream, queue) = AsyncStream.makeStream(of: Item.self)
        self.queue = queue
        Task {
            for await item in stream {
                switch item {
                case .post(let body): await notifier.post(body)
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

    public func announce(_ event: JobEvent) {
        if enabled { queue.yield(.post(event.body)) }
    }

    /// Returns once everything announced so far is posted. Quit waits for it,
    /// or the process can exit before the last job's end is posted.
    public func drain() async {
        await withCheckedContinuation { done in
            if case .terminated = queue.yield(.drained(done)) { done.resume() }
        }
    }
}

/// `UNUserNotificationCenter`. No sound, nothing but the title and body.
public struct SystemNotifier: JobNotifier {
    public init() {}

    private var center: UNUserNotificationCenter { .current() }

    public func post(_ body: String) async {
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            guard (try? await center.requestAuthorization(options: [.alert])) == true else { return }
        } else if settings.authorizationStatus == .denied {
            return
        }
        let content = UNMutableNotificationContent()
        content.title = "Catflap"
        content.body = body
        try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    public func isDenied() async -> Bool { await center.notificationSettings().authorizationStatus == .denied }

    public func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
}
