import Testing

@testable import CatflapShared

@Suite struct ConcurrencyTests {
    @Test func aResultBeforeTheCancelReachesTheCallerAndIsNotDropped() async throws {
        let lost = Logged()
        let value = try await untrusted { 7 } dropped: { lost.add("\($0)") }
        #expect(value == 7)
        #expect(lost.lines.isEmpty)
    }

    @Test func aResultAfterTheCancelIsDroppedOnce() async throws {
        let gate = Latch(), lost = Logged()
        let call = Task {
            try await untrusted {
                await gate.wait()
                return 7
            } dropped: { lost.add("\($0)") }
        }
        call.cancel()
        await #expect(throws: CancellationError.self) { try await call.value }
        gate.open()
        try await waitFor { !lost.lines.isEmpty }
        #expect(lost.lines == ["7"])
    }
}
