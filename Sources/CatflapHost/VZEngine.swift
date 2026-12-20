import CatflapShared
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
        let before = VMProcess.all()
        let machine = VZMachine(config)
        try await machine.start()
        machine.process.withLock { $0 = VMProcess.new(since: before) }
        return machine
    }
}

/// Every use of the VZVirtualMachine happens on `queue`, which is what makes
/// the unchecked Sendable sound.
final class VZMachine: NSObject, Machine, VZVirtualMachineDelegate, @unchecked Sendable {
    private let queue: DispatchQueue
    private let vm: VZVirtualMachine
    private let stopped = Latch()
    let process = OSAllocatedUnfairLock<VMProcess?>(initialState: nil)

    init(_ config: VZVirtualMachineConfiguration) {
        let queue = DispatchQueue(label: "catflap.vm")
        self.queue = queue
        vm = queue.sync { VZVirtualMachine(configuration: config, queue: queue) }
        super.init()
        queue.sync { vm.delegate = self }
    }

    func start(_ options: VZVirtualMachineStartOptions? = nil) async throws {
        nonisolated(unsafe) let options = options
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async {
                if let options {
                    self.vm.start(options: options) { error in
                        if let error { c.resume(throwing: error) } else { c.resume() }
                    }
                } else {
                    self.vm.start { result in c.resume(with: result) }
                }
            }
        }
    }

    func wait() async { await stopped.wait() }

    func usage() -> (cpuTime: Duration, memoryBytes: UInt64)? { process.withLock { $0 }?.read() }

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
