import Foundation
import XPC

/// What the guest init does, given on the kernel command line. The `mac`
/// modes boot no kernel: the VM host installs the restore image, starts the
/// macOS base for the first time, or boots a clone of it.
package enum GuestMode: String {
    case prep, run, check
    case macInstall, macSetup, mac
    /// A clone of the macOS base with a graphics device, for the GPU runner.
    case macGPU
    /// A clone of a new macOS base that has not passed its checks.
    case macCheck

    /// The VM's disk is kept when it exits 0.
    package var keepsDisk: Bool { [.prep, .macInstall, .macSetup].contains(self) }
}

/// A macOS build, like `26C62`: what names a restore image and its base.
package func validateBuild(_ build: String) throws {
    guard build.wholeMatch(of: /[A-Za-z0-9]{1,32}/) != nil else { throw CatflapError("bad macOS build") }
}

/// The macOS bases and restore images the VM host keeps.
package struct MacState: Sendable, Equatable {
    /// Bases that passed their checks, by build, with the bytes each takes on the Mac.
    package var bases: [String: UInt64]
    /// Whole restore images by build, with the bytes each takes on the Mac.
    package var images: [String: UInt64]
    /// The Xcode a sealed base holds, by build; none for a base without one.
    package var xcode: [String: String]
    /// The digest of the bake script a sealed base was baked with, by build.
    package var bake: [String: String]
    /// When a base was baked, by build.
    package var built: [String: Date] = [:]

    package init(
        bases: [String: UInt64] = [:], images: [String: UInt64] = [:], xcode: [String: String] = [:], bake: [String: String] = [:]
    ) {
        self.bases = bases
        self.images = images
        self.xcode = xcode
        self.bake = bake
    }
}

/// A bake script's digest: SHA-256 in hex.
package func validateDigest(_ digest: String) throws {
    guard digest.wholeMatch(of: /[0-9a-f]{64}/) != nil else { throw CatflapError("bad bake script digest") }
}

/// An Xcode version as the base records it, like `27.3 (27C47)`.
package func validateXcode(_ version: String) throws {
    guard version.wholeMatch(of: /[A-Za-z0-9. ()]{1,64}/) != nil else { throw CatflapError("bad Xcode version") }
}

/// The gate for image references, which a scheduler will supply. The guest
/// passes one to crane, and errors print it.
package func validateImage(_ image: String) throws {
    guard image.utf8.count <= 512, !image.hasPrefix("-"), image.wholeMatch(of: /[A-Za-z0-9._:\/@+\-]+/) != nil
    else { throw CatflapError("bad image reference") }
}

/// Bytes free on the volume of the VMs' disks.
package struct FreeDisk: Sendable, Equatable {
    /// Free now.
    package var now: UInt64
    /// Also counting what macOS can purge when space is needed.
    package var purging: UInt64

    package init(now: UInt64, purging: UInt64) {
        self.now = now
        self.purging = purging
    }
}

/// One VM the app asks the VM host for.
package struct VMRequest: Sendable, Equatable {
    package var mode: GuestMode
    /// In the `mac` modes, the macOS build. Unused in `check`, whose base is blank.
    package var image: String
    /// The setup script's content: with the image, it names the base. For
    /// `macSetup`, the bake script's digest, which the sealed base records.
    package var setup: String?
    /// The config disk's payload. For `macSetup`, the guest user's password,
    /// which goes to Apple's guest setup and onto no disk.
    package var config: Data
    package var cpus: Int
    package var memoryGiB: Int
    /// The scratch disk. A prep VM's disk is always `prepDiskGiB`.
    package var diskGiB: Int
    /// The most this VM may live from the boot ask. Past it the VM host
    /// leaves, whatever the app says ([isolation.md](isolation.md)).
    package var lifetime: Duration

    /// Sparse, so it takes only the image's size on the Mac.
    package static let prepDiskGiB = 16
    /// The macOS base's disk. A clone shares its blocks, but a job may write all of it.
    package static let macDiskGiB = 96

    package init(
        mode: GuestMode, image: String, setup: String?, config: Data, cpus: Int, memoryGiB: Int, diskGiB: Int,
        lifetime: Duration
    ) {
        self.mode = mode
        self.image = image
        self.setup = setup
        self.config = config
        self.cpus = cpus
        self.memoryGiB = memoryGiB
        self.diskGiB = diskGiB
        self.lifetime = lifetime
    }
}

/// The VM host's XPC service, in the app bundle, named after the app.
package let vmHostService = (Bundle.main.bundleIdentifier ?? "com.delicatematter.catflap") + ".vmhost"

package enum Booted: Sendable, Equatable {
    case running
    /// A prep found its base fresh, so no VM started.
    case fresh
}

/// What the Mac's own accounting of a VM's process says. Nothing comes from the guest.
package struct VMUsage: Sendable, Equatable {
    /// CPU time the process has used since it started.
    package var cpuTime: Duration
    package var memoryBytes: UInt64
    /// When it was read, on the VM host's clock.
    package var at: Duration

    package init(cpuTime: Duration, memoryBytes: UInt64, at: Duration) {
        self.cpuTime = cpuTime
        self.memoryBytes = memoryBytes
        self.at = at
    }
}

extension Duration {
    /// Whole nanoseconds, for XPC's integers.
    package var nanoseconds: Int64 {
        let (s, atto) = components
        return s * 1_000_000_000 + atto / 1_000_000_000
    }
}

/// A job VM was asked for while its base is missing or stale.
package struct NoBase: Error {
    package init() {}
}

/// Where VMs run: a process with the App Sandbox and the virtualization
/// entitlement only (invariant 7). The app reaches it over XPC; it holds the
/// disks, and the app holds the relay, the console and the clock.
package protocol VMHost: Sendable {
    /// Boots VM `id` on the given network and console. A prep VM holds the
    /// base store's lock until `finish`; a job VM, until it runs.
    /// Cancelling ends the boot and leaves nothing.
    func boot(_ id: UUID, _ request: VMRequest, network: FileHandle, console: FileHandle) async throws -> Booted
    /// True once the VM has stopped; false if it still runs after
    /// `VMHostCore.waitSlice`. Throws if the host is gone.
    func wait(_ id: UUID) async throws -> Bool
    /// Asks a running job VM's guest to end its job; it may then stop by
    /// itself. False when the VM has no such ask, as a macOS VM.
    func requestStop(_ id: UUID) async throws -> Bool
    /// Stops the VM and removes its files. With `keepBase`, a prep VM's disk
    /// becomes its image's base. True when the job filled its scratch disk.
    @discardableResult func finish(_ id: UUID, keepBase: Bool) async throws -> Bool
    /// Run folders that no live run holds.
    func leftovers() async throws -> [String]
    /// The host's own try at the network.
    func probe() async throws -> [Probe]
    /// Each running VM's usage, by id. A VM whose process was not found is left out.
    func usage() async throws -> [UUID: VMUsage]
    /// Answers at once, apart from the host's work: the host still runs.
    func ping() async throws
    /// Gives up on a host that stopped answering. It stops its VMs and exits.
    func abandon()
    func macState() async throws -> MacState
    func freeDisk() async throws -> FreeDisk
    /// Stores the restore image of `build`: `size` bytes read from `from`
    /// until it ends. Anything else leaves no image.
    func macReceive(build: String, size: Int64, from: FileHandle) async throws
    /// Stores the Xcode archive read from `from` for the base of `build`
    /// being built: its first start gets it as a read-only disk.
    func macReceiveXcode(build: String, version: String, from: FileHandle) async throws
    /// Makes the unchecked base of `build` the one jobs are cloned from.
    func macAccept(build: String) async throws
    /// Removes every macOS base and restore image but these.
    func macKeep(base: String?, image: String?) async throws
}

/// One fact the isolation check found. `CheckReport` judges it.
public struct Probe: Sendable, Equatable {
    public enum Kind: String, Sendable {
        /// Must get no connection.
        case local
        /// Must connect.
        case `public`
        /// A fact inside the guest: must be `CheckReport.guestExpected` for its target.
        case guest
        /// A fact about the VM host process: must be in `CheckReport.hostExpected` for its target.
        case host
        /// A fact about the app's own binary: must be in `CheckReport.appExpected` for its target.
        case app
    }

    public var kind: Kind
    public var target: String
    /// TCP: open, refused, unreachable, no-answer where silence is right,
    /// timeout where it is not, or failed for anything else, like a name that
    /// did not resolve. UDP: answer or no-answer. Guest: ok or the
    /// devices found; refused, accepted, or unreadable if it could not try.
    /// Host: the entitlement names, then denied, open or failed. Links: what
    /// the binary holds that it must not, or none.
    public var result: String

    public init(kind: Kind, target: String, result: String) {
        self.kind = kind
        self.target = target
        self.result = result
    }
}

/// XPC objects are safe to use from any thread; this lets them cross tasks.
package struct XPCObject: @unchecked Sendable {
    package let raw: xpc_object_t

    package init(raw: xpc_object_t) { self.raw = raw }

    package static func string(_ m: xpc_object_t, _ key: String) -> String {
        xpc_dictionary_get_string(m, key).map { String(cString: $0) } ?? ""
    }
}
