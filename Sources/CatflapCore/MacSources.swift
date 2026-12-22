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
    /// The most bytes one range asks for: the most the app holds when the
    /// VM host reads slower than the network delivers.
    static let chunk: Int64 = 64 << 20

    let chunk: Int64
    let configuration: @Sendable () -> URLSessionConfiguration

    public init() { self.init(chunk: Self.chunk, configuration: { .ephemeral }) }

    init(chunk: Int64, configuration: @escaping @Sendable () -> URLSessionConfiguration) {
        self.chunk = chunk
        self.configuration = configuration
    }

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

    /// One range at a time: URLSession reads the network as fast as it comes
    /// and queues it for the delegate, which waits on the pipe. With one ask
    /// for the whole image, the app peaked at 10 GB.
    public func download(_ image: RestoreImage, to: FileHandle, got: @escaping @Sendable (Int64) -> Void) async throws {
        let writer = Streamer(to: to, got: got)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration(), delegate: writer, delegateQueue: queue)
        defer { session.invalidateAndCancel() }
        var at: Int64 = 0, total = Int64.max
        while at < total {
            var ask = URLRequest(url: image.url)
            ask.setValue("bytes=\(at)-\(at + min(chunk, total - at) - 1)", forHTTPHeaderField: "Range")
            let task = session.dataTask(with: ask)
            total = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Int64, Error>) in
                    writer.start(at: at, total: total == .max ? nil : total, done: c)
                    task.resume()
                }
            } onCancel: {
                task.cancel()
            }
            at = writer.written
        }
    }
}

/// Writes each chunk of a range as it arrives, so the image never lands in
/// the app's own container.
private final class Streamer: NSObject, URLSessionDataDelegate, Sendable {
    struct Range {
        var at: Int64 = 0
        /// Past the range's last byte, from its `Content-Range`.
        var end: Int64 = 0
        /// The image's length, from the first `Content-Range`.
        var total: Int64?
        var error: Error?
        var done: CheckedContinuation<Int64, Error>?
    }

    let to: FileHandle
    let got: @Sendable (Int64) -> Void
    private let state = OSAllocatedUnfairLock(initialState: Range())

    init(to: FileHandle, got: @escaping @Sendable (Int64) -> Void) {
        self.to = to
        self.got = got
    }

    var written: Int64 { state.withLock { $0.at } }

    func start(at: Int64, total: Int64?, done: CheckedContinuation<Int64, Error>) {
        state.withLock { $0 = Range(at: at, end: at, total: total, done: done) }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse
    ) async -> URLSession.ResponseDisposition {
        let http = response as? HTTPURLResponse
        let range = http?.value(forHTTPHeaderField: "Content-Range")?.wholeMatch(of: /bytes ([0-9]{1,18})-([0-9]{1,18})\/([0-9]{1,18})/)
        let first = range.flatMap { Int64($0.1) }, last = range.flatMap { Int64($0.2) }, length = range.flatMap { Int64($0.3) }
        return state.withLock { s in
            // A 200 is the whole image in one go: what this asks in ranges to avoid.
            guard http?.statusCode == 206, let first, let last, let total = length, first == s.at, last >= first, last < total,
                s.total ?? total == total
            else {
                s.error = CatflapError("the restore image did not load")
                return .cancel
            }
            s.end = last + 1
            s.total = total
            return .allow
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard state.withLock({ $0.at + Int64(data.count) <= $0.end }) else {
            state.withLock { $0.error = CatflapError("the restore image came longer than asked") }
            return dataTask.cancel()
        }
        do {
            try to.write(contentsOf: data)
            got(state.withLock { s in
                s.at += Int64(data.count)
                return s.at
            })
        } catch {
            state.withLock { $0.error = CatflapError("the VM host stopped taking the restore image") }
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (c, result) = state.withLock { s -> (CheckedContinuation<Int64, Error>?, Result<Int64, Error>) in
            defer { s.done = nil }
            if let error = s.error ?? error { return (s.done, .failure(error)) }
            guard s.at == s.end, let total = s.total else {
                return (s.done, .failure(CatflapError("the restore image came short")))
            }
            return (s.done, .success(total))
        }
        c?.resume(with: result)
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
