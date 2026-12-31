import CatflapShared
import CryptoKit
import Darwin
import Foundation
import os

/// `catflap-<uuid>` holding one VM's disk files, locked while its run is alive
/// so a sweep can tell it from one a crash left.
struct RunFolder {
    static let prefix = "catflap-"
    let url: URL
    private let fd: Int32

    init(in directory: URL) throws {
        url = directory.appending(path: Self.prefix + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        fd = open(url.path, O_RDONLY)
        guard fd >= 0, flock(fd, LOCK_EX) == 0 else { throw CatflapError.errno("locking \(url.lastPathComponent)") }
    }

    /// A sparse file of the given size; the guest formats it.
    func makeDisk(name: String, gib: Int) throws -> URL {
        let disk = url.appending(path: name)
        let dfd = open(disk.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard dfd >= 0 else { throw CatflapError.errno("creating \(name)") }
        defer { close(dfd) }
        guard ftruncate(dfd, off_t(gib) << 30) == 0 else { throw CatflapError.errno("sizing \(name)") }
        return disk
    }

    /// A config disk of zeros, sized for `payload`. Its bytes go in only after
    /// the VM has opened the file and the name is gone.
    func makeConfig(_ payload: Data) throws -> ConfigDisk {
        let disk = url.appending(path: "config.img")
        let dfd = open(disk.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        guard dfd >= 0 else { throw CatflapError.errno("creating config.img") }
        let config = ConfigDisk(url: disk, fd: dfd, payload: payload)
        guard ftruncate(dfd, off_t(config.bytes.count)) == 0 else { throw CatflapError.errno("sizing config.img") }
        return config
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
        close(fd)
    }
}

/// A job VM's scratch disk, held open so its allocated blocks can be read
/// after the VM stops and the name is gone. The guest never discards, so a
/// block it wrote stays allocated: the Mac's own count, not the guest's word.
final class ScratchDisk: Sendable {
    /// Allocated blocks at this share of the size mean the job filled the disk.
    /// Measured: a full 1 GiB disk is 93.6% allocated, since ext4 never writes
    /// some blocks of its own; an empty one, 0.1%.
    static let fullShare = 0.9
    private let fd: Int32

    init(url: URL) throws {
        fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw CatflapError.errno("opening the scratch disk") }
    }

    var isFull: Bool {
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size > 0 else { return false }
        return Double(st.st_blocks) * 512 >= Double(st.st_size) * Self.fullShare
    }

    deinit { close(fd) }
}

/// The config disk: a `catflap-config` line, a line with the byte count, then
/// the bytes, padded to 4 KiB, since a macOS guest sees a disk of less as
/// empty. The guest init waits for the first line. A last block of zeros is
/// where the Mac marks a stop, which a job VM's init watches for.
final class ConfigDisk: Sendable {
    static let stopMark = Data("catflap-stop\n".utf8)

    let url: URL
    let bytes: Data
    private let fd: Int32

    init(url: URL, fd: Int32, payload: Data) {
        self.url = url
        self.fd = fd
        var bytes = Data("catflap-config\n\(payload.count)\n".utf8)
        bytes.append(payload)
        bytes.append(Data(count: (4096 - bytes.count % 4096) % 4096 + 4096))
        self.bytes = bytes
    }

    /// Writes the bytes into the file the VM holds. Call once its name is gone,
    /// so no named file ever holds them.
    func fill() throws {
        let written = bytes.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) }
        guard written == bytes.count, fsync(fd) == 0 else { throw CatflapError.errno("writing the config disk") }
    }

    /// Asks the guest to end its job: the guest only reads it.
    func markStop() throws {
        let mark = Self.stopMark
        let written = mark.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, off_t(bytes.count - 4096)) }
        guard written == mark.count, fsync(fd) == 0 else { throw CatflapError.errno("marking the config disk") }
    }

    deinit { close(fd) }
}

extension URL {
    /// Virtualization.framework reads the format from a disk file's first
    /// bytes. One that starts like Apple's sparse image would not be read as
    /// the plain blocks the prep VM wrote.
    func hasDiskImageFormat() throws -> Bool {
        let file = try FileHandle(forReadingFrom: self)
        defer { try? file.close() }
        return try file.read(upToCount: 4) == Data("shdw".utf8)
    }
}

/// Base disks, one per image reference: the image's files as a prep VM wrote
/// them. The Mac never reads inside one. Job VMs attach them read-only.
public struct BaseStore: Sendable {
    public static let maxAge: TimeInterval = 24 * 60 * 60
    public static let maxCount = 8

    public var directory: URL

    public init(directory: URL) { self.directory = directory }

    /// Named by a hash of the reference and the setup script's content, so a
    /// changed script builds a new base.
    func url(for image: String, setup: String? = nil) -> URL {
        var key = Data(image.utf8)
        if let setup { key += Data([0]) + Data(setup.utf8) }
        let hash = SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: "\(hash).img")
    }

    func isFresh(_ url: URL) -> Bool {
        guard let modified = modified(url) else { return false }
        return Date().timeIntervalSince(modified) < Self.maxAge
    }

    private func modified(_ url: URL) -> Date? {
        try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    /// One lock for the whole store, across processes: building and replacing a
    /// base, and opening it for a VM, happen under it. Cancelling the task ends
    /// the wait.
    func lock() async throws -> StoreLock {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fd = open(directory.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw CatflapError.errno("opening the base store") }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            do {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                close(fd)
                throw error
            }
        }
        return StoreLock(fd: fd)
    }

    /// Removes bases past their age, then the oldest past the eighth. Skipped if
    /// another process holds the store.
    func prune() {
        let fd = open(directory.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return }
        pruneLocked()
    }

    /// As `prune`, for a caller that holds the lock. A VM that has a removed
    /// base open keeps reading it: the file goes when its last holder closes it.
    func pruneLocked() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var kept: [(url: URL, modified: Date)] = []
        for name in names {
            let url = directory.appending(path: name)
            if isFresh(url), let modified = modified(url) {
                kept.append((url, modified))
            } else {
                try? FileManager.default.removeItem(at: url)
            }
        }
        for old in kept.sorted(by: { $0.modified > $1.modified }).dropFirst(Self.maxCount) {
            try? FileManager.default.removeItem(at: old.url)
        }
    }
}

final class StoreLock: Sendable {
    private let fd: Int32
    private let held = OSAllocatedUnfairLock(initialState: true)

    init(fd: Int32) { self.fd = fd }

    func release() {
        let wasHeld = held.withLock { h in
            defer { h = false }
            return h
        }
        if wasHeld { close(fd) }
    }
}
