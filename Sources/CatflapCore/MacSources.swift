import CatflapShared
import Darwin
import Foundation
import os

extension MacBase.Parts {
    /// The signed app's: Apple's images, `/usr/bin/ssh`, and the bake script in its bundle.
    public static func bundled(_ supervisor: Supervisor) -> MacBase.Parts? {
        let resources = Bundle.main.bundleURL.appending(path: "Contents/Resources")
        guard let bake = try? String(contentsOf: resources.appending(path: "macos-bake.sh"), encoding: .utf8),
            let job = try? String(contentsOf: resources.appending(path: "macos-job.sh"), encoding: .utf8),
            let me = Bundle.main.executableURL
        else { return nil }
        return MacBase.Parts(
            supervisor: supervisor, source: AppleRestoreImages(), baker: SSHBaker(askpass: me),
            script: bakeScript(bake, job: job), sleep: { try await ContinuousClock().sleep(for: $0) })
    }

    /// The bake is one `sh -c` over SSH and the guest cannot read the bundle,
    /// so the job script rides along in `CATFLAP_JOB`.
    static func bakeScript(_ bake: String, job: String) -> String { "CATFLAP_JOB=\(shellQuote(job))\n" + bake }
}

/// Apple's catalog of macOS restore images, the one Virtualization.framework
/// reads. The app reads it itself: the VM host has no network.
public struct AppleRestoreImages: ImageSource {
    static let catalog = URL(string: "https://mesu.apple.com/assets/macos/com_apple_macOSIPSW/com_apple_macOSIPSW.xml")!

    public init() {}

    public func newest() async throws -> RestoreImage {
        let (data, response) = try await URLSession.shared.data(from: Self.catalog)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw CatflapError("the macOS catalog did not load") }
        return try newestRestoreImage(data, hostMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
    }

    public func length(_ image: RestoreImage) async throws -> Int64 {
        var head = URLRequest(url: image.url)
        head.httpMethod = "HEAD"
        let (_, response) = try await URLSession.shared.data(for: head)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.expectedContentLength > 0 else {
            throw CatflapError("the restore image has no length")
        }
        return response.expectedContentLength
    }

    public func download(_ image: RestoreImage, to: FileHandle, got: @escaping @Sendable (Int64) -> Void) async throws {
        let writer = Streamer(to: to, got: got)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: .ephemeral, delegate: writer, delegateQueue: queue)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: image.url)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                writer.done.withLock { $0 = c }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }
}

/// Writes each chunk as it arrives, so the image never lands in the app's
/// own container.
private final class Streamer: NSObject, URLSessionDataDelegate, Sendable {
    let to: FileHandle
    let got: @Sendable (Int64) -> Void
    let done = OSAllocatedUnfairLock<CheckedContinuation<Void, Error>?>(initialState: nil)
    private let state = OSAllocatedUnfairLock<(total: Int64, error: Error?)>(initialState: (0, nil))

    init(to: FileHandle, got: @escaping @Sendable (Int64) -> Void) {
        self.to = to
        self.got = got
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse
    ) async -> URLSession.ResponseDisposition {
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            state.withLock { $0.error = CatflapError("the restore image did not load") }
            return .cancel
        }
        return .allow
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do {
            try to.write(contentsOf: data)
            got(state.withLock { s in
                s.total += Int64(data.count)
                return s.total
            })
        } catch {
            state.withLock { $0.error = CatflapError("the VM host stopped taking the restore image") }
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let mine = state.withLock { $0.error }
        let c = done.withLock { c in defer { c = nil }; return c }
        if let error = mine ?? error { c?.resume(throwing: error) } else { c?.resume() }
    }
}

/// The newest `VirtualMac2,1` image whose major version is at most the
/// Mac's: Virtualization.framework runs no newer guest.
func newestRestoreImage(_ catalog: Data, hostMajor: Int) throws -> RestoreImage {
    let plist = try? PropertyListSerialization.propertyList(from: catalog, format: nil)
    let byVersion = (plist as? [String: Any])?["MobileDeviceSoftwareVersionsByVersion"] as? [String: Any]
    var found: [(version: [Int], image: RestoreImage)] = []
    for case let group as [String: Any] in byVersion?.values.map({ $0 }) ?? [] {
        let builds = (group["MobileDeviceSoftwareVersions"] as? [String: Any])?["VirtualMac2,1"] as? [String: Any]
        for case let entry as [String: Any] in builds?.values.map({ $0 }) ?? [] {
            guard let restore = entry["Restore"] as? [String: Any], let build = restore["BuildVersion"] as? String,
                let version = restore["ProductVersion"] as? String, let link = restore["FirmwareURL"] as? String,
                let url = URL(string: link), url.scheme == "https", (try? validateBuild(build)) != nil
            else { continue }
            let parts = version.split(separator: ".").map { Int($0) ?? 0 }
            guard let major = parts.first, major <= hostMajor else { continue }
            found.append((parts, RestoreImage(build: build, version: version, url: url)))
        }
    }
    guard let newest = found.max(by: { $0.version.lexicographicallyPrecedes($1.version) }) else {
        throw CatflapError("Apple offers no macOS this Mac can run")
    }
    return newest.image
}

/// `/usr/bin/ssh` with the stream as its connection (`ProxyCommand=-`), so it
/// opens no socket. The password stays out of every argument list, which any
/// process of this user can read: ssh gets it through `SSH_ASKPASS` (this
/// executable prints `CATFLAP_ASKPASS`), and sudo in the guest through
/// `LC_CATFLAP`, a name the guest's sshd accepts.
public struct SSHBaker: Baker {
    var askpass: URL

    public init(askpass: URL) { self.askpass = askpass }

    /// Every way the guest could reach back through the session is off.
    static let options = [
        "-F", "/dev/null", "-n", "-T", "-q", "-o", "ProxyCommand=-", "-o", "StrictHostKeyChecking=no",
        "-o", "UserKnownHostsFile=/dev/null", "-o", "GlobalKnownHostsFile=/dev/null", "-o", "PubkeyAuthentication=no",
        "-o", "PreferredAuthentications=password", "-o", "NumberOfPasswordPrompts=1", "-o", "IdentityAgent=none",
        "-o", "ClearAllForwardings=yes", "-o", "ForwardAgent=no", "-o", "ForwardX11=no", "-o", "ServerAliveInterval=15",
        "-o", "ServerAliveCountMax=8", "-o", "SendEnv=LC_CATFLAP",
    ]

    public func bake(
        over stream: FileHandle, user: String, password: String, script: String,
        line: @escaping @Sendable (String) -> Void
    ) async throws -> Int32 {
        // The session's stdout is the connection, so the script prints to stderr only.
        let command = "exec 1>&2; printf '%s\\n' \"$LC_CATFLAP\" | sudo -S -p '' /bin/sh -c \(shellQuote(script))"
        var out: [Int32] = [-1, -1]
        guard pipe(&out) == 0 else { throw CatflapError.errno("pipe") }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, stream.fileDescriptor, 0)
        posix_spawn_file_actions_adddup2(&actions, stream.fileDescriptor, 1)
        posix_spawn_file_actions_adddup2(&actions, out[1], 2)
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        let args = ["ssh"] + Self.options + ["-l", user, "guest", command]
        let env = [
            "SSH_ASKPASS=\(askpass.path)", "SSH_ASKPASS_REQUIRE=force", "CATFLAP_ASKPASS=\(password)", "LC_CATFLAP=\(password)",
        ]
        let argv = args.map { strdup($0) } + [nil], envp = env.map { strdup($0) } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, "/usr/bin/ssh", &actions, &attr, argv, envp)
        close(out[1])
        guard rc == 0 else {
            close(out[0])
            throw CatflapError("starting ssh: \(String(cString: strerror(rc)))")
        }
        let reading = FileHandle(fileDescriptor: out[0], closeOnDealloc: true)
        let ssh = pid
        let status = OneShot<Int32>()
        Thread.detachNewThread {
            var rest = Data()
            while let chunk = try? reading.read(upToCount: 65536), !chunk.isEmpty {
                rest.append(chunk)
                while let nl = rest.firstIndex(of: 10) {
                    line(String(decoding: rest[..<nl], as: UTF8.self))
                    rest = rest[(nl + 1)...]
                }
            }
            if !rest.isEmpty { line(String(decoding: rest, as: UTF8.self)) }
            var st: Int32 = 0
            while waitpid(ssh, &st, 0) < 0 && errno == EINTR {}
            status.set(.success((st & 0x7f) == 0 ? (st >> 8) & 0xff : 128 + (st & 0x7f)))
        }
        return try await withTaskCancellationHandler {
            try await status.value()
        } onCancel: {
            kill(ssh, SIGKILL)
        }
    }
}
