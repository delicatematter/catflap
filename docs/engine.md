# Engine

Catflap boots VMs with Virtualization.framework directly (`Sources/CatflapCore/VZEngine.swift`), not with Apple's Containerization package.

## Why not Containerization

Containerization does take our own network attachment: a type that conforms to its public `Interface` and `VZInterface` protocols can return a `VZVirtioNetworkDeviceConfiguration` with a `VZFileHandleNetworkDeviceAttachment`. That part works.

It fails on the device list. `VZVirtualMachineInstance.toVZ` always adds:

- a virtio socket device, because its guest agent (vminitd) is driven over vsock;
- a virtio-fs device, created even when no folder is shared.

Neither can be turned off without forking the package. Catflap allows disk, network, console and entropy, and nothing else.

## How a VM is made

| Step | Where |
|---|---|
| Kernel | Apple's `container` kernel, copied into the app by `scripts/build.sh`. |
| Initrd | Alpine minirootfs plus `guest/init` and `guest/probe.sh`, built by `scripts/build.sh`. |
| Disk | A sparse raw file of `--disk` GiB in a `catflap-<uuid>` folder in the sandbox's temporary folder. Deleted when the VM ends. |
| Image | The guest pulls it itself: `crane export` flattens the OCI image onto the freshly formatted disk, then the command runs in a chroot with the image's environment. The Mac never parses image layers. |
| Command and result | The command goes in on the kernel command line. Output comes back on the console; the last line is the exit code. |

The guest installs `e2fsprogs`, `crane` and `jq` (or `bash` and `bind-tools` for the check) from Alpine at boot, through the relay. That costs a few seconds per VM and keeps the initrd free of anything built on the Mac.

The kernel command line holds at most 2048 bytes, so very long commands are refused. A job that needs more should run a script from its own image.
