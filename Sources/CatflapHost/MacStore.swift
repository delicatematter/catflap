import CatflapShared
import Darwin
import Foundation

/// One macOS VM's own files. A clone has no machine identifier file: it
/// boots with a fresh one.
public struct MacFiles: Sendable, Equatable {
    public var folder: URL

    public var disk: URL { folder.appending(path: "disk.img") }
    public var auxiliary: URL { folder.appending(path: "aux.img") }
    public var hardwareModel: URL { folder.appending(path: "hardware.bin") }
    public var machineIdentifier: URL { folder.appending(path: "id.bin") }
}

/// The macOS base's folder in the VM host's Application Support:
/// `<build>.ipsw` a whole restore image, `new-<build>` a base being built,
/// `base-<build>` a sealed base. The app keeps at most one base.
struct MacStore: Sendable {
    let directory: URL

    /// Sparse: it takes on the Mac only what the guest writes.
    static let diskBytes: UInt64 = 96 << 30

    func image(_ build: String) -> URL { directory.appending(path: "\(build).ipsw") }
    func building(_ build: String) -> MacFiles { MacFiles(folder: directory.appending(path: "new-\(build)")) }
    func base(_ build: String) -> MacFiles { MacFiles(folder: directory.appending(path: "base-\(build)")) }

    func state() -> MacState {
        var state = MacState()
        for name in names() {
            if name.hasPrefix("base-") {
                state.bases[String(name.dropFirst(5))] = allocated(directory.appending(path: name))
            } else if name.hasSuffix(".ipsw") {
                state.images.append(String(name.dropLast(5)))
            }
        }
        state.images.sort()
        return state
    }

    /// Reads `size` bytes from `fd` to its end into the image's file. The
    /// name appears only once every byte is on disk.
    func receive(_ build: String, size: Int64, from fd: Int32) throws {
        try validateBuild(build)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in names() where name.hasSuffix(".ipsw") || name.hasSuffix(".part") { remove(name) }
        let part = directory.appending(path: "\(build).part")
        let out = open(part.path, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0o600)
        guard out >= 0 else { throw CatflapError.errno("creating the restore image") }
        var done = false
        defer {
            close(out)
            if !done { unlink(part.path) }
        }
        var buf = [UInt8](repeating: 0, count: 1 << 20)
        var total: Int64 = 0
        while true {
            let n = read(fd, &buf, buf.count)
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { throw CatflapError.errno("reading the restore image") }
            if n == 0 { break }
            total += Int64(n)
            guard total <= size else { throw CatflapError("the restore image is longer than \(size) bytes") }
            guard buf.withUnsafeBytes({ write(out, $0.baseAddress, n) }) == n else {
                throw CatflapError.errno("writing the restore image")
            }
        }
        guard total == size else { throw CatflapError("the restore image ended after \(total) of \(size) bytes") }
        guard fsync(out) == 0, rename(part.path, image(build).path) == 0 else {
            throw CatflapError.errno("storing the restore image")
        }
        done = true
    }

    /// An empty folder for a new base, in place of any half-built one.
    func startBuilding(_ build: String) throws -> MacFiles {
        try validateBuild(build)
        let files = building(build)
        try? FileManager.default.removeItem(at: files.folder)
        try FileManager.default.createDirectory(at: files.folder, withIntermediateDirectories: true)
        return files
    }

    /// Makes the built base read-only under its sealed name.
    func seal(_ build: String) throws {
        let from = building(build), to = base(build)
        for url in [from.disk, from.auxiliary, from.hardwareModel, from.machineIdentifier] {
            guard chmod(url.path, 0o444) == 0 else { throw CatflapError.errno("sealing the macOS base") }
        }
        try? FileManager.default.removeItem(at: to.folder)
        guard rename(from.folder.path, to.folder.path) == 0, chmod(to.folder.path, 0o555) == 0 else {
            throw CatflapError.errno("sealing the macOS base")
        }
    }

    /// A copy-on-write clone of the base in `folder`. It shares the base's
    /// blocks, writes only its own, and needs none of the base once made.
    func clone(_ build: String, into folder: URL) throws -> MacFiles {
        let from = base(build), to = MacFiles(folder: folder)
        guard FileManager.default.fileExists(atPath: from.disk.path) else { throw NoBase() }
        for (a, b) in [(from.disk, to.disk), (from.auxiliary, to.auxiliary), (from.hardwareModel, to.hardwareModel)] {
            guard clonefile(a.path, b.path, 0) == 0, chmod(b.path, 0o600) == 0 else {
                throw CatflapError.errno("cloning the macOS base")
            }
        }
        return to
    }

    /// Removes every base and image but these, and anything half-built.
    func keep(base: String?, image: String?) {
        let kept = Set([base.map { "base-\($0)" }, image.map { "\($0).ipsw" }].compactMap { $0 })
        for name in names() where !kept.contains(name) { remove(name) }
    }

    /// What a crash left: half-built bases and partial images.
    func sweep() {
        for name in names() where name.hasPrefix("new-") || name.hasSuffix(".part") { remove(name) }
    }

    private func names() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] }

    /// A sealed base is read-only; its folder must be writable to empty it.
    private func remove(_ name: String) {
        let url = directory.appending(path: name)
        chmod(url.path, 0o755)
        try? FileManager.default.removeItem(at: url)
    }

    /// Blocks the files under `url` take on the Mac, not their sparse length.
    private func allocated(_ url: URL) -> UInt64 {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        return names.reduce(0) { sum, name in
            var st = stat()
            guard stat(url.appending(path: name).path, &st) == 0 else { return sum }
            return sum + UInt64(st.st_blocks) * 512
        }
    }
}
