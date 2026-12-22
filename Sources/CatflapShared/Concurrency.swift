import Foundation
import os

/// Runs `body` in its own task and returns its result, or throws
/// CancellationError as soon as the caller is cancelled. The task is then
/// cancelled and abandoned, so a body that ignores cancellation holds nothing.
/// A result that comes after that goes to `dropped`, so the caller can release it.
/// A failure that comes after it is discarded.
package func untrusted<T: Sendable>(
    _ body: @escaping @Sendable () async throws -> T, dropped: @escaping @Sendable (T) -> Void = { _ in }
) async throws -> T {
    let result = OneShot<T>()
    let task = Task.detached {
        do {
            let value = try await body()
            if !result.set(.success(value)) { dropped(value) }
        } catch {
            result.set(.failure(error))
        }
    }
    return try await withTaskCancellationHandler {
        try await result.value()
    } onCancel: {
        task.cancel()
        result.set(.failure(CancellationError()))
    }
}

/// A result set once; later sets are ignored.
package final class OneShot<T: Sendable>: Sendable {
    private struct State {
        var result: Result<T, Error>?
        var waiter: CheckedContinuation<T, Error>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    package init() {}

    /// False if a result was set before.
    @discardableResult
    package func set(_ r: Result<T, Error>) -> Bool {
        let (first, waiter) = state.withLock { s -> (Bool, CheckedContinuation<T, Error>?) in
            guard s.result == nil else { return (false, nil) }
            s.result = r
            defer { s.waiter = nil }
            return (true, s.waiter)
        }
        waiter?.resume(with: r)
        return first
    }

    package func value() async throws -> T {
        try await withCheckedThrowingContinuation { c in
            let ready = state.withLock { s -> Result<T, Error>? in
                if s.result == nil { s.waiter = c }
                return s.result
            }
            if let ready { c.resume(with: ready) }
        }
    }
}

/// A one-shot signal that any number of tasks can wait on.
package final class Latch: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (open: false, waiters: [CheckedContinuation<Void, Never>]()))

    package init() {}

    package func open() {
        let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.open = true
            defer { s.waiters = [] }
            return s.waiters
        }
        waiters.forEach { $0.resume() }
    }

    package func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let ready = state.withLock { s -> Bool in
                if !s.open { s.waiters.append(c) }
                return s.open
            }
            if ready { c.resume() }
        }
    }
}
