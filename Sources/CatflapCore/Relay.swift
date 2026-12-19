import Darwin
import Foundation
import os

public struct CatflapError: Error, CustomStringConvertible {
    public var description: String
    public init(_ description: String) { self.description = description }
    static func errno(_ what: String) -> CatflapError { CatflapError("\(what): \(String(cString: strerror(Darwin.errno)))") }
}

/// One relay process serving one VM. It gets exactly two descriptors: the
/// relay's end of a datagram socket pair as fd 3, and a pipe as stdin whose
/// closing tells it to exit, so it never outlives this process.
final class Relay: Sendable {
    static let processName = "catflap-relay"

    let pid: pid_t
    /// The VM's end of the socket pair.
    let vmEnd: FileHandle
    private let lifeline: Int32
    private let stopped = OSAllocatedUnfairLock(initialState: false)

    init(executable: URL) throws {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &pair) == 0 else { throw CatflapError.errno("socketpair") }
        // Ethernet frames are bursty; the default buffers drop them under load.
        for fd in pair {
            var send: Int32 = 1 << 20, recv: Int32 = 4 << 20
            setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &send, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &recv, socklen_t(MemoryLayout<Int32>.size))
        }
        var pipeFDs: [Int32] = [-1, -1]
        guard pipe(&pipeFDs) == 0 else {
            let error = CatflapError.errno("pipe")
            pair.forEach { close($0) }
            throw error
        }
        // Our ends must not leak into any other child.
        _ = fcntl(pair[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(pipeFDs[1], F_SETFD, FD_CLOEXEC)
        defer {
            close(pair[1])
            close(pipeFDs[0])
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, pipeFDs[0], 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addinherit_np(&actions, 2)
        posix_spawn_file_actions_adddup2(&actions, pair[1], 3)
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // Only the descriptors named above cross into the relay.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))

        var pid: pid_t = 0
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup(Self.processName), nil]
        defer { argv.forEach { free($0) } }
        let rc = posix_spawn(&pid, executable.path, &actions, &attr, argv, [nil])
        guard rc == 0 else {
            close(pair[0])
            close(pipeFDs[1])
            throw CatflapError("starting relay: \(String(cString: strerror(rc)))")
        }
        self.pid = pid
        vmEnd = FileHandle(fileDescriptor: pair[0], closeOnDealloc: true)
        lifeline = pipeFDs[1]
    }

    func stop() {
        guard stopped.withLock({ was in defer { was = true }; return !was }) else { return }
        close(lifeline)
        kill(pid, SIGKILL)
        var status: Int32 = 0
        _ = waitpid(pid, &status, 0)
    }
}
