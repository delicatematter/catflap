import CatflapShared
import Darwin
import Foundation
import os

/// The guest user Apple's guest setup makes in the macOS base.
let macUser = "runner"

extension VMHostCore {
    /// The `mac` modes. An install's result comes back on the console as a
    /// guest's would: percent lines, then the exit line.
    func startMac(_ id: UUID, _ request: VMRequest, network: FileHandle, console: FileHandle) async throws -> Booted {
        let build = request.image
        try validateBuild(build)
        let mac = mac, engine = macEngine
        let memory = UInt64(request.memoryGiB) << 30
        let machine: any Machine
        var running: () throws -> Void = {}
        switch request.mode {
        case .macInstall:
            let image = mac.image(build)
            guard FileManager.default.fileExists(atPath: image.path) else { throw CatflapError("no restore image for \(build)") }
            let files = try mac.startBuilding(build)
            sessions[id]?.ending = { keep in if !keep { try? FileManager.default.removeItem(at: files.folder) } }
            // The app reads the console; if it is gone, a write must fail, not end the host.
            _ = fcntl(console.fileDescriptor, F_SETNOSIGPIPE, 1)
            machine = Work {
                let shown = OSAllocatedUnfairLock(initialState: -1)
                do {
                    try await engine.install(image, into: files) { fraction in
                        let percent = Int(fraction * 100)
                        guard shown.withLock({ old in defer { old = percent }; return old != percent }) else { return }
                        try? console.write(contentsOf: Data("\(percent)%\n".utf8))
                    }
                    try? console.write(contentsOf: Data("catflap-exit 0\n".utf8))
                } catch {
                    try? console.write(contentsOf: Data("installing macOS \(build) failed: \(error)\ncatflap-exit 1\n".utf8))
                }
            }
        case .macSetup:
            let files = mac.building(build)
            guard FileManager.default.fileExists(atPath: files.disk.path) else { throw CatflapError("macOS \(build) is not installed") }
            if let digest = request.setup {
                try validateDigest(digest)
                try Data(digest.utf8).write(to: files.bakeDigest)
            }
            sessions[id]?.ending = { keep in
                if keep { try mac.seal(build) } else { try? FileManager.default.removeItem(at: files.folder) }
            }
            let xcode = FileManager.default.fileExists(atPath: files.xcode.path) ? Disk(url: files.xcode, readOnly: true) : nil
            machine = try await engine.boot(
                MacBootSpec(
                    files: files, config: xcode, setup: (macUser, String(decoding: request.config, as: UTF8.self)),
                    cpus: request.cpus, memoryBytes: memory, network: network, console: console))
        default:
            let folder = try RunFolder(in: stateDirectory)
            sessions[id]?.folder = folder
            let base = request.mode == .macCheck ? mac.unchecked(build) : mac.base(build)
            let files = try mac.clone(base, into: folder.url)
            let config = try folder.makeConfig(request.config)
            try Task.checkCancellation()
            machine = try await engine.boot(
                MacBootSpec(
                    files: files, config: Disk(url: config.url, readOnly: true), graphics: request.mode == .macGPU,
                    cpus: request.cpus, memoryBytes: memory, network: network, console: console))
            running = {
                // As with a Linux job's scratch disk: once the VM has them open, a crash cannot leave them.
                for url in [files.disk, files.auxiliary, config.url] { unlink(url.path) }
                try config.fill()
            }
        }
        sessions[id]?.machine = machine
        machines.withLock { $0[id] = machine }
        try running()
        try Task.checkCancellation()
        return .running
    }

    func macState() -> MacState { mac.state() }

    /// On a thread of its own: an image is gigabytes, and the actor and the
    /// task pool must not wait on it.
    nonisolated func macReceive(build: String, size: Int64, from: FileHandle) async throws {
        let mac = mac
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            Thread.detachNewThread {
                c.resume(with: Result { try mac.receive(build, size: size, from: from.fileDescriptor) })
            }
        }
    }

    nonisolated func macReceiveXcode(build: String, version: String, from: FileHandle) async throws {
        let mac = mac
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            Thread.detachNewThread {
                c.resume(with: Result { try mac.receiveXcode(build, version: version, from: from.fileDescriptor) })
            }
        }
    }

    func macAccept(build: String) throws { try mac.accept(build) }

    func macKeep(base: String?, image: String?) { mac.keep(base: base, image: image) }
}

/// Host work that stands in for a VM: an install, which runs Apple's
/// installer VM until it ends.
final class Work: Machine {
    private let task: Task<Void, Never>

    init(_ body: @escaping @Sendable () async -> Void) { task = Task { await body() } }

    func wait() async { await task.value }

    func stop() async {
        task.cancel()
        await task.value
    }

    func usage() -> (cpuTime: Duration, memoryBytes: UInt64)? { nil }
}
