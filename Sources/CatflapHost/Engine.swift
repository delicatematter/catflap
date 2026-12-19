import CatflapShared
import Foundation

/// What one VM boots with. There is deliberately no field for a shared
/// folder, Rosetta, clipboard or any device beyond these.
public struct BootSpec: Sendable {
    public var kernel: URL
    public var initrd: URL
    public var commandLine: String
    public var cpus: Int
    public var memoryBytes: UInt64
    /// In device order: the guest sees them as vda, vdb, vdc.
    public var disks: [Disk]
    /// The VM's end of the socket pair whose other end the relay serves.
    public var network: FileHandle
    /// The console's output goes here and nowhere else.
    public var console: FileHandle
}

public struct Disk: Sendable, Equatable {
    public var url: URL
    /// Read-only at the device: the guest cannot write it, whatever it mounts.
    public var readOnly: Bool
}

public protocol Machine: Sendable {
    /// Returns once the VM has stopped, for any reason.
    func wait() async
    /// Stops the VM at once. Safe to call more than once.
    func stop() async
    /// What the Mac counts for the VM's process; nil if it is not known.
    func usage() -> (cpuTime: Duration, memoryBytes: UInt64)?
}

public protocol Engine: Sendable {
    /// Boots a VM and returns once it is running.
    func boot(_ spec: BootSpec) async throws -> any Machine
}
