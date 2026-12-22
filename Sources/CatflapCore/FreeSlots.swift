import os

/// The dispatcher's free slots of each kind, for a scheduler to read outside it.
public final class FreeSlots: Sendable {
    private let counts = OSAllocatedUnfairLock(initialState: (linux: 0, mac: 0, paused: false))

    public init() {}

    /// Both macOS guests read the one macOS count.
    public func free(_ guest: Guest) -> Int { counts.withLock { guest.isMac ? $0.mac : $0.linux } }

    /// So a scheduler can say a job waits for the pause, not for a slot.
    public var paused: Bool { counts.withLock { $0.paused } }

    /// None while paused or stopping. A count below zero, after a lower cap,
    /// reads as none.
    func set(linux: Int, mac: Int, paused: Bool, stopping: Bool) {
        let taking = !paused && !stopping
        counts.withLock { $0 = taking ? (max(0, linux), max(0, mac), paused) : (0, 0, paused) }
    }
}
