# Engine

Code: `Sources/CatflapCore/Engine.swift`, `VZEngine.swift`, `guest/`.

### Virtualization.framework directly
**Chose:** `VZEngine` builds the VM from Virtualization.framework. The device list is `BootSpec` and nothing else: disk, network, console, entropy.
**Over:** Apple's Containerization package.
**Because:** Containerization takes our own network attachment, but `VZVirtualMachineInstance.toVZ` always adds a virtio socket device, because its guest agent is driven over vsock, and a virtio-fs device, even with no folder shared. A spike on 2026-12-18 showed the virtio-fs device can be removed through a public hook. The vsock device cannot, since the agent needs it. [Invariant 1](../../INVARIANTS.md) allows no such device.
**Open:** which engine stays is not decided. Issue 4 tracks it. This entry is rewritten when it settles.

### The guest pulls its own image
**Chose:** the guest runs `crane export` onto the freshly formatted disk and then the command in a chroot with the image's environment. The command goes in on the kernel command line, base64 encoded.
**Over:** unpacking the image on the Mac.
**Because:** the Mac never parses image layers. Decided while building.
**Given up:** a few seconds per VM to install `e2fsprogs`, `crane` and `jq` from Alpine through the relay. The kernel command line holds under 2048 bytes, so a longer command is refused; a job that needs more runs a script from its own image.
**Revisit if:** the engine changes (issue 4).

### The console is the only way back
**Chose:** output and the result come back on the console. The result is the last line, `catflap-exit <code>`. It counts only if nothing follows it.
**Over:** a second channel such as vsock.
**Because:** the console is a device we already allow. The job controls the console, so the line is the job's own word and Catflap trusts it for no more than the exit code. Decided while building.
**Revisit if:** the engine changes (issue 4).
