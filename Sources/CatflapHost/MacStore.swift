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
    /// The Xcode archive the first start reads, gone once the base is sealed.
    public var xcode: URL { folder.appending(path: "xcode.tar") }
    /// The Xcode version the base holds; no file for a base without Xcode.
    public var xcodeVersion: URL { folder.appending(path: "xcode-version") }
    /// The digest of the bake script the base was baked with.
    public var bakeDigest: URL { folder.appending(path: "bake-digest") }
}

/// The macOS base's folder in the VM host's Application Support:
/// `new-<build>` a base being built, `unchecked-<build>` a sealed base whose
/// checks have not passed, `base-<build>` the base jobs are cloned from,
/// `old-<uuid>` one being deleted. The app keeps at most one base.
struct MacStore: Sendable {
    let directory: URL
    /// `<build>.ipsw`, a whole restore image, until its base is built. In the
    /// VM host's Caches, so macOS can take back what a crash leaves.
    let images: URL

    /// Sparse: it takes on the Mac only what the guest writes.
    static let diskBytes = UInt64(VMRequest.macDiskGiB) << 30

    func image(_ build: String) -> URL { images.appending(path: "\(build).ipsw") }
    func building(_ build: String) -> MacFiles { MacFiles(folder: directory.appending(path: "new-\(build)")) }
    func unchecked(_ build: String) -> MacFiles { MacFiles(folder: directory.appending(path: "unchecked-\(build)")) }
    func base(_ build: String) -> MacFiles { MacFiles(folder: directory.appending(path: "base-\(build)")) }

    func state() -> MacState {
        var state = MacState()
        for name in names(in: directory) {
            if name.hasPrefix("base-") {
                let build = String(name.dropFirst(5))
                state.bases[build] = allocated(directory.appending(path: name))
                // Nothing writes the disk after the bake.
                state.built[build] = try? base(build).disk.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                if let v = try? String(contentsOf: base(build).xcodeVersion, encoding: .utf8) { state.xcode[build] = v }
                if let d = try? String(contentsOf: base(build).bakeDigest, encoding: .utf8) { state.bake[build] = d }
            }
        }
        for name in names(in: images) where name.hasSuffix(".ipsw") {
            state.images[String(name.dropLast(5))] = allocated(images.appending(path: name))
        }
        return state
    }

    /// Reads `size` bytes from `fd` to its end into the image's file. The
    /// name appears only once every byte is on disk.
    func receive(_ build: String, size: Int64, from fd: Int32) throws {
        try validateBuild(build)
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        for name in names(in: images) { remove(images.appending(path: name)) }
        let part = images.appending(path: "\(build).part")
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

    /// A tar archive is no larger than the Xcode it holds.
    static let xcodeBytes: Int64 = 64 << 30

    /// Reads the Xcode archive from `fd` to its end into the base being built.
    func receiveXcode(_ build: String, version: String, from fd: Int32) throws {
        try validateBuild(build)
        try validateXcode(version)
        let files = building(build)
        guard FileManager.default.fileExists(atPath: files.disk.path) else { throw CatflapError("macOS \(build) is not installed") }
        let out = open(files.xcode.path, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0o600)
        guard out >= 0 else { throw CatflapError.errno("creating the Xcode disk") }
        var done = false
        defer {
            close(out)
            if !done { unlink(files.xcode.path) }
        }
        var buf = [UInt8](repeating: 0, count: 1 << 20)
        var total: Int64 = 0
        while true {
            let n = read(fd, &buf, buf.count)
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { throw CatflapError.errno("reading the Xcode archive") }
            if n == 0 { break }
            total += Int64(n)
            guard total <= Self.xcodeBytes else { throw CatflapError("the Xcode archive is over \(Self.xcodeBytes) bytes") }
            guard buf.withUnsafeBytes({ write(out, $0.baseAddress, n) }) == n else {
                throw CatflapError.errno("writing the Xcode disk")
            }
        }
        // A disk is whole 512-byte blocks; a tar archive already is.
        guard total > 0, total % 512 == 0 else { throw CatflapError("the Xcode archive is not whole blocks") }
        try Data(version.utf8).write(to: files.xcodeVersion)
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

    /// Makes the built base read-only. No job gets it before `accept`.
    func seal(_ build: String) throws {
        let from = building(build), to = unchecked(build)
        unlink(from.xcode.path)
        for url in [from.xcodeVersion, from.bakeDigest] where FileManager.default.fileExists(atPath: url.path) {
            guard chmod(url.path, 0o444) == 0 else { throw CatflapError.errno("sealing the macOS base") }
        }
        for url in [from.disk, from.auxiliary, from.hardwareModel, from.machineIdentifier] {
            guard chmod(url.path, 0o444) == 0 else { throw CatflapError.errno("sealing the macOS base") }
        }
        remove(to.folder)
        guard rename(from.folder.path, to.folder.path) == 0, chmod(to.folder.path, 0o555) == 0 else {
            throw CatflapError.errno("sealing the macOS base")
        }
    }

    /// The unchecked base becomes the one jobs are cloned from. Returns the
    /// files to delete.
    func accept(_ build: String) throws -> [URL] {
        try validateBuild(build)
        let from = unchecked(build).folder, to = base(build).folder
        guard FileManager.default.fileExists(atPath: from.path) else { throw CatflapError("no new macOS base \(build)") }
        // A base of the same build, rebuilt for another Xcode, replaces the old one.
        let old = setAside(to)
        guard rename(from.path, to.path) == 0 else { throw CatflapError.errno("accepting the macOS base") }
        return old.map { [$0] } ?? []
    }

    /// A copy-on-write clone of `from` in `folder`. It shares the base's
    /// blocks, writes only its own, and needs none of the base once made.
    func clone(_ from: MacFiles, into folder: URL) throws -> MacFiles {
        let to = MacFiles(folder: folder)
        guard FileManager.default.fileExists(atPath: from.disk.path) else { throw NoBase() }
        for (a, b) in [(from.disk, to.disk), (from.auxiliary, to.auxiliary), (from.hardwareModel, to.hardwareModel)] {
            guard clonefile(a.path, b.path, 0) == 0, chmod(b.path, 0o600) == 0 else {
                throw CatflapError.errno("cloning the macOS base")
            }
        }
        return to
    }

    /// Takes away every base and image but these, and anything half-built.
    /// Returns the files to delete.
    func keep(base: String?, image: String?) -> [URL] {
        let kept = Set([base.map { "base-\($0)" }, image.map { "\($0).ipsw" }].compactMap { $0 })
        return [directory, images].flatMap { folder in
            names(in: folder).filter { !kept.contains($0) }.compactMap { setAside(folder.appending(path: $0)) }
        }
    }

    func delete(_ files: [URL]) { files.forEach(remove) }

    /// Renames `url` at once, so nothing uses it while it is deleted. Nil if there is none.
    private func setAside(_ url: URL) -> URL? {
        let old = url.deletingLastPathComponent().appending(path: "old-\(UUID().uuidString)")
        return rename(url.path, old.path) == 0 ? old : nil
    }

    /// Leaves only bases and whole images: a crash can leave a half-built or
    /// unchecked base or a partial image, and 0.5 kept an image beside its base.
    func sweep() {
        for name in names(in: directory) where !name.hasPrefix("base-") { remove(directory.appending(path: name)) }
        for name in names(in: images) where !name.hasSuffix(".ipsw") { remove(images.appending(path: name)) }
    }

    private func names(in folder: URL) -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] }

    /// A sealed base is read-only; its folder must be writable to empty it.
    private func remove(_ url: URL) {
        chmod(url.path, 0o755)
        try? FileManager.default.removeItem(at: url)
    }

    /// Blocks the file at `url`, or the files under it, take on the Mac, not their sparse length.
    private func allocated(_ url: URL) -> UInt64 {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return 0 }
        guard st.st_mode & S_IFMT == S_IFDIR else { return UInt64(st.st_blocks) * 512 }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        return names.reduce(0) { sum, name in
            var st = stat()
            guard stat(url.appending(path: name).path, &st) == 0 else { return sum }
            return sum + UInt64(st.st_blocks) * 512
        }
    }
}
