import os

/// The dispatcher's free slots of each kind, for a scheduler to read outside it.
public final class FreeSlots: Sendable {
    private struct Counts {
        var linux = 0, mac = 0, paused = false
        /// The kinds that wait for room on the Mac's disk, by `Guest.isMac`.
        var low: Set<Bool> = []
    }

    private let counts = OSAllocatedUnfairLock(initialState: Counts())

    public init() {}

    /// Both macOS guests read the one macOS count.
    public func free(_ guest: Guest) -> Int { counts.withLock { guest.isMac ? $0.mac : $0.linux } }

    /// So a scheduler can say a job waits for the pause, not for a slot.
    public var paused: Bool { counts.withLock { $0.paused } }

    /// So a scheduler can say a job waits for room on the disk.
    public func lowOnDisk(_ guest: Guest) -> Bool { counts.withLock { $0.low.contains(guest.isMac) } }

    /// None while paused or stopping, or for a kind low on disk. A count below
    /// zero, after a lower cap, reads as none.
    func set(linux: Int, mac: Int, paused: Bool, low: Set<Bool>, stopping: Bool) {
        let taking = !paused && !stopping
        counts.withLock {
            $0 = Counts(
                linux: taking && !low.contains(false) ? max(0, linux) : 0,
                mac: taking && !low.contains(true) ? max(0, mac) : 0, paused: paused, low: low)
        }
    }
}
