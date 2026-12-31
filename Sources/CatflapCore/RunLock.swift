import CatflapShared
import Darwin
import Foundation

/// One Catflap per user, the app or a command that starts VMs: an exclusive `flock` held for the
/// life of the process. The kernel drops it when the process ends, so a crash
/// leaves nothing stale.
public final class RunLock: Sendable {
    private let fd: Int32

    private init(fd: Int32) { self.fd = fd }

    deinit { close(fd) }

    /// `Application Support/Catflap/running.lock`, in the sandbox container
    /// every copy of the app and its commands share.
    public static var inContainer: URL {
        URL.applicationSupportDirectory.appending(path: "Catflap/running.lock")
    }

    /// Nil if another process holds it.
    public static func take(_ url: URL) throws -> RunLock? {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Close-on-exec: a spawned relay must not keep the lock after the app ends.
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CatflapError.errno("cannot open \(url.lastPathComponent)") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return nil
        }
        return RunLock(fd: fd)
    }
}
