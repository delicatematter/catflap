import Foundation
import Virtualization
import os

/// Boots VMs with Virtualization.framework. docs/architecture/engine.md says why not
/// Apple's Containerization package.
public struct VZEngine: Engine {
    public init() {}

    public func boot(_ spec: BootSpec) async throws -> any Machine {
        let config = VZVirtualMachineConfiguration()
        config.cpuCount = spec.cpus
        config.memorySize = spec.memoryBytes

        let loader = VZLinuxBootLoader(kernelURL: spec.kernel)
        loader.initialRamdiskURL = spec.initrd
        loader.commandLine = spec.commandLine
        config.bootLoader = loader

        let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
        serial.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: nil, fileHandleForWriting: spec.console)
        config.serialPorts = [serial]
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        let nic = VZVirtioNetworkDeviceConfiguration()
        nic.macAddress = .randomLocallyAdministered()
        nic.attachment = VZFileHandleNetworkDeviceAttachment(fileHandle: spec.network)
        config.networkDevices = [nic]

        config.storageDevices = try spec.disks.map { disk in
            let attachment = try VZDiskImageStorageDeviceAttachment(
                url: disk.url, readOnly: disk.readOnly, cachingMode: .automatic, synchronizationMode: .none)
            return VZVirtioBlockDeviceConfiguration(attachment: attachment)
        }

        try config.validate()
        let machine = VZMachine(config)
        try await machine.start()
        return machine
    }
}

/// Every use of the VZVirtualMachine happens on `queue`, which is what makes
/// the unchecked Sendable sound.
private final class VZMachine: NSObject, Machine, VZVirtualMachineDelegate, @unchecked Sendable {
    private let queue: DispatchQueue
    private let vm: VZVirtualMachine
    private let stopped = Latch()

    init(_ config: VZVirtualMachineConfiguration) {
        let queue = DispatchQueue(label: "catflap.vm")
        self.queue = queue
        vm = queue.sync { VZVirtualMachine(configuration: config, queue: queue) }
        super.init()
        queue.sync { vm.delegate = self }
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async {
                self.vm.start { result in c.resume(with: result) }
            }
        }
    }

    func wait() async { await stopped.wait() }

    func stop() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            queue.async {
                guard self.vm.canStop else { return c.resume() }
                self.vm.stop { _ in c.resume() }
            }
        }
        stopped.open()
    }

    func guestDidStop(_ virtualMachine: VZVirtualMachine) { stopped.open() }
    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) { stopped.open() }
}

/// A one-shot signal that any number of tasks can wait on.
final class Latch: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (open: false, waiters: [CheckedContinuation<Void, Never>]()))

    func open() {
        let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.open = true
            defer { s.waiters = [] }
            return s.waiters
        }
        waiters.forEach { $0.resume() }
    }

    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let ready = state.withLock { s -> Bool in
                if !s.open { s.waiters.append(c) }
                return s.open
            }
            if ready { c.resume() }
        }
    }
}
