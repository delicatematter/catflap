import os

/// The dispatcher's free slots of each kind, for a scheduler to read outside it.
public final class FreeSlots: Sendable {
    private let counts = OSAllocatedUnfairLock(initialState: (linux: 0, mac: 0))

    public init() {}

    /// Both macOS guests read the one macOS count.
    public func free(_ guest: Guest) -> Int { counts.withLock { guest.isMac ? $0.mac : $0.linux } }

    /// None while not `taking`, as when paused or stopping. A count below zero,
    /// after a lower cap, reads as none.
    func set(linux: Int, mac: Int, taking: Bool) {
        counts.withLock { $0 = taking ? (max(0, linux), max(0, mac)) : (0, 0) }
    }
}
