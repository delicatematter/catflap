import Foundation
import Testing

@testable import CatflapCore

/// Issue 59: the totals line shows what the running VMs use, not what they were given.
@Suite struct MenuTotalsTests {
    typealias Dispatch = Dispatcher<ContinuousClock>

    /// Six VMs of 4 cores and 8 GB, reading as a real menu once did.
    func model(
        cores: [Double?], gib: [Double], hostCores: Int, maxVMs: Int = 6, readings: Bool = true
    ) -> MenuModel {
        let vms = cores.map { _ in Dispatch.VM(id: UUID(), label: "a", startedAt: Date(), cpus: 4, memoryGiB: 8) }
        var used: [UUID: MenuModel.Used] = [:]
        if readings {
            for (i, vm) in vms.enumerated() {
                used[vm.id] = .init(cores: cores[i], memoryBytes: UInt64(gib[i] * Double(1 << 30)))
            }
        }
        return MenuModel(
            state: Dispatch.State(vms: vms), running: true, check: .passed, checkLines: [],
            settings: Settings(image: "a", command: ["b"], cpus: 4, memoryGiB: 8, maxVMs: maxVMs), startsAtLogin: false,
            used: used, hostCores: hostCores, now: Date())
    }

    @Test func theTotalsAddUpUseAgainstWhatCatflapCanGive() {
        let m = model(cores: [2.2, 0.1, 3.7, 3.8, 3.8, 0.1], gib: [6, 1, 7, 7, 7.9, 8], hostCores: 16)
        #expect(m.totals?.cpu.text == "13.7 of 16 cores")
        #expect(m.totals?.memory.text == "36.9 of 48 GB")
        #expect(abs((m.totals?.cpu.fraction ?? 0) - 13.7 / 16) < 1e-9)
        #expect(abs((m.totals?.memory.fraction ?? 0) - 36.9 / 48) < 1e-9)
    }

    @Test func aHostWithMoreCoresThanTheCapsUsesTheCapTotal() {
        let m = model(cores: [2, 2], gib: [1, 1], hostCores: 64, maxVMs: 2)
        #expect(m.totals?.cpu.text == "4.0 of 8 cores")
        #expect(m.totals?.cpu.fraction == 0.5)
    }

    @Test func aHostWithFewerCoresThanTheCapsUsesItsOwn() {
        let m = model(cores: [4, 4, 4, 4], gib: [1, 1, 1, 1], hostCores: 8, maxVMs: 6)
        #expect(m.totals?.cpu.text == "8.0 of 8 cores", "use is never shown past what the Mac has")
        #expect(m.totals?.cpu.fraction == 1)
    }

    @Test func untilAReadingArrivesTheTotalsReadZeroUsedWithAnEmptyMeter() {
        let m = model(cores: [nil, nil], gib: [0, 0], hostCores: 16, maxVMs: 2, readings: false)
        #expect(m.totals?.cpu == .init(text: "0.0 of 8 cores", fraction: 0))
        #expect(m.totals?.memory == .init(text: "0.0 of 16 GB", fraction: 0))
    }

    @Test func memoryReadsBeforeCoresDo() {
        let m = model(cores: [nil, nil], gib: [2, 3], hostCores: 16, maxVMs: 2)
        #expect(m.totals?.cpu == .init(text: "0.0 of 8 cores", fraction: 0))
        #expect(m.totals?.memory.text == "5.0 of 16 GB")
    }
}
