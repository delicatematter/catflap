import CatflapShared
import Foundation
import Virtualization

/// What one macOS VM boots with.
public struct MacBootSpec: Sendable {
    public var files: MacFiles
    /// A clone's config disk, read-only.
    public var config: Disk?
    /// The base's first start: Apple's guest setup makes this user. It runs
    /// only with a graphics device, so this boot gets one, with no window.
    public var setup: (user: String, password: String)?
    public var cpus: Int
    public var memoryBytes: UInt64
    public var network: FileHandle
    public var console: FileHandle
}

public protocol MacEngine: Sendable {
    /// Makes the VM's files and installs the restore image onto its disk.
    /// Cancelling stops the install.
    func install(_ image: URL, into files: MacFiles, progress: @escaping @Sendable (Double) -> Void) async throws
    /// Boots the VM and returns once it runs.
    func boot(_ spec: MacBootSpec) async throws -> any Machine
}

/// macOS guests from Virtualization.framework. Each has the devices of a
/// Linux VM, and a graphics device only for its first start.
public struct VZMacEngine: MacEngine {
    public init() {}

    public func install(_ image: URL, into files: MacFiles, progress: @escaping @Sendable (Double) -> Void) async throws {
        let restore = try await VZMacOSRestoreImage.image(from: image)
        guard let needs = restore.mostFeaturefulSupportedConfiguration, needs.hardwareModel.isSupported else {
            throw CatflapError("this Mac cannot run macOS \(restore.buildVersion)")
        }
        try needs.hardwareModel.dataRepresentation.write(to: files.hardwareModel)
        try VZMacMachineIdentifier().dataRepresentation.write(to: files.machineIdentifier)
        _ = try VZMacAuxiliaryStorage(creatingStorageAt: files.auxiliary, hardwareModel: needs.hardwareModel)
        let fd = open(files.disk.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CatflapError.errno("creating the macOS disk") }
        defer { close(fd) }
        guard ftruncate(fd, off_t(MacStore.diskBytes)) == 0 else { throw CatflapError.errno("sizing the macOS disk") }

        let config = try Self.configuration(files, cpus: 4, memoryBytes: 8 << 30, disks: [Disk(url: files.disk, readOnly: false)])
        try config.validate()
        let queue = DispatchQueue(label: "catflap.macinstall")
        let installer = queue.sync {
            VZMacOSInstaller(virtualMachine: VZVirtualMachine(configuration: config, queue: queue), restoringFromImageAt: image)
        }
        let watch = installer.progress.observe(\.fractionCompleted) { p, _ in progress(p.fractionCompleted) }
        defer { watch.invalidate() }
        nonisolated(unsafe) let unsafeInstaller = installer
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                queue.async { unsafeInstaller.install { c.resume(with: $0) } }
            }
        } onCancel: {
            queue.async { unsafeInstaller.progress.cancel() }
        }
    }

    public func boot(_ spec: MacBootSpec) async throws -> any Machine {
        var disks = [Disk(url: spec.files.disk, readOnly: false)]
        if let config = spec.config { disks.append(config) }
        let config = try Self.configuration(spec.files, cpus: spec.cpus, memoryBytes: spec.memoryBytes, disks: disks)

        let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
        serial.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: nil, fileHandleForWriting: spec.console)
        config.serialPorts = [serial]
        let nic = VZVirtioNetworkDeviceConfiguration()
        nic.macAddress = .randomLocallyAdministered()
        nic.attachment = VZFileHandleNetworkDeviceAttachment(fileHandle: spec.network)
        config.networkDevices = [nic]

        let options = VZMacOSVirtualMachineStartOptions()
        if let setup = spec.setup {
            let display = VZMacGraphicsDeviceConfiguration()
            display.displays = [VZMacGraphicsDisplayConfiguration(widthInPixels: 1280, heightInPixels: 800, pixelsPerInch: 80)]
            config.graphicsDevices = [display]
            // Apple's guest setup needs macOS 27 on the Mac and in the guest.
            guard #available(macOS 27, *) else { throw CatflapError("macOS guests need macOS 27 on this Mac") }
            let provisioning = VZMacGuestProvisioningOptions()
            provisioning.fullName = setup.user
            provisioning.username = setup.user
            provisioning.password = setup.password
            provisioning.logsInAutomatically = false
            provisioning.enablesRemoteLogin = true
            try options.setGuestProvisioning(provisioning)
        }
        try config.validate()
        let before = VMProcess.all()
        let machine = VZMachine(config)
        try await machine.start(options)
        machine.process.withLock { $0 = VMProcess.new(since: before) }
        return machine
    }

    /// The platform from `files`, a fresh machine identifier if it has none,
    /// the disks and entropy.
    static func configuration(_ files: MacFiles, cpus: Int, memoryBytes: UInt64, disks: [Disk]) throws -> VZVirtualMachineConfiguration {
        guard let model = VZMacHardwareModel(dataRepresentation: try Data(contentsOf: files.hardwareModel)) else {
            throw CatflapError("bad macOS hardware model")
        }
        let platform = VZMacPlatformConfiguration()
        platform.hardwareModel = model
        if let data = try? Data(contentsOf: files.machineIdentifier) {
            guard let id = VZMacMachineIdentifier(dataRepresentation: data) else { throw CatflapError("bad machine identifier") }
            platform.machineIdentifier = id
        }
        platform.auxiliaryStorage = VZMacAuxiliaryStorage(url: files.auxiliary)
        let config = VZVirtualMachineConfiguration()
        config.platform = platform
        config.bootLoader = VZMacOSBootLoader()
        config.cpuCount = cpus
        config.memorySize = memoryBytes
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        config.storageDevices = try disks.map { disk in
            let attachment = try VZDiskImageStorageDeviceAttachment(
                url: disk.url, readOnly: disk.readOnly, cachingMode: .automatic, synchronizationMode: .full)
            return VZVirtioBlockDeviceConfiguration(attachment: attachment)
        }
        return config
    }
}

extension VZMacOSRestoreImage {
    /// Read once, on the task that loaded it.
    private struct Loaded: @unchecked Sendable { let image: VZMacOSRestoreImage }

    static func image(from url: URL) async throws -> VZMacOSRestoreImage {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Loaded, Error>) in
            load(from: url) { c.resume(with: $0.map(Loaded.init)) }
        }.image
    }
}
