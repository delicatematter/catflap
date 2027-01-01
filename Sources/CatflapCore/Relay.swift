import CatflapShared
import Darwin
import Foundation
import os

/// One relay process serving one VM. It gets exactly two descriptors: the
/// relay's end of a datagram socket pair as fd 3, and a pipe as stdin whose
/// closing tells it to exit, so it never outlives this process. A macOS base
/// build's relay also gets fd 4, a stream it joins to the guest's SSH port.
final class Relay: Sendable {
    static let processName = "catflap-relay"

    let pid: pid_t
    /// The VM's end of the socket pair.
    let vmEnd: FileHandle
    /// With `bake`, this end of the stream into the guest's SSH port.
    let bakeEnd: FileHandle?
    private let lifeline: Int32
    private let stopped = OSAllocatedUnfairLock(initialState: false)

    init(executable: URL, bake: Bool = false) throws {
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
        var stream: [Int32] = [-1, -1]
        if bake, socketpair(AF_UNIX, SOCK_STREAM, 0, &stream) != 0 {
            let error = CatflapError.errno("socketpair")
            (pair + pipeFDs).forEach { close($0) }
            throw error
        }
        // Our ends must not leak into any other child.
        _ = fcntl(pair[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(pipeFDs[1], F_SETFD, FD_CLOEXEC)
        if bake { _ = fcntl(stream[0], F_SETFD, FD_CLOEXEC) }
        defer {
            close(pair[1])
            close(pipeFDs[0])
            if bake { close(stream[1]) }
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, pipeFDs[0], 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addinherit_np(&actions, 2)
        posix_spawn_file_actions_adddup2(&actions, pair[1], 3)
        if bake { posix_spawn_file_actions_adddup2(&actions, stream[1], 4) }
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // Only the descriptors named above cross into the relay.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))

        var pid: pid_t = 0
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup(Self.processName)] + (bake ? [strdup("-bake")] : []) + [nil]
        defer { argv.forEach { free($0) } }
        let rc = posix_spawn(&pid, executable.path, &actions, &attr, argv, [nil])
        guard rc == 0 else {
            close(pair[0])
            close(pipeFDs[1])
            if bake { close(stream[0]) }
            throw CatflapError("starting relay: \(String(cString: strerror(rc)))")
        }
        self.pid = pid
        vmEnd = FileHandle(fileDescriptor: pair[0], closeOnDealloc: true)
        bakeEnd = bake ? FileHandle(fileDescriptor: stream[0], closeOnDealloc: true) : nil
        lifeline = pipeFDs[1]
    }

    /// The relay ended by itself. Leaves it for `stop` to reap.
    var hasEnded: Bool {
        var info = siginfo_t()
        return waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) != 0 || info.si_pid == pid
    }

    func stop() {
        guard stopped.withLock({ was in defer { was = true }; return !was }) else { return }
        close(lifeline)
        kill(pid, SIGKILL)
        var status: Int32 = 0
        _ = waitpid(pid, &status, 0)
    }
}
