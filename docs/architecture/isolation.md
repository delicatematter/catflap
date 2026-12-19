# Isolation

How [invariants 1 and 2](../../INVARIANTS.md) and the three layers fit.


### Three layers
**Chose:** the VM, the relay and the App Sandbox.
**Over:** one strong layer.
**Because:** each guards against a different failure.

| Layer | Guards against | Note |
|---|---|---|
| VM | the job reaching the Mac's files or devices | [engine.md](engine.md) |
| Relay | the job reaching the Mac or a local network | [relay.md](relay.md) |
| App Sandbox | a bug in Catflap's own code | below |


### The App Sandbox has three entitlements
**Chose:** the app runs with `app-sandbox`, `virtualization` and `network.client`. The relay has `app-sandbox` and `inherit`, so it runs in the app's sandbox: no user folders, no listening sockets.
**Over:** a broader sandbox, or none.
**Because:** they are what booting a VM and dialing out need. Ad-hoc signing is enough, as long as the tool sits in an app bundle.

### No second Seatbelt profile
**Chose:** the relay inherits the App Sandbox instead of running under a profile of its own. Decided while building.
**Over:** a profile for the relay, as the design first said.
**Because:** a sandboxed process cannot apply a second profile: `sandbox-exec` fails with "Operation not permitted". A Seatbelt profile also cannot express address ranges, so the relay's check does the network filtering either way.
**Revisit if:** the relay can be launched outside the app's sandbox with its own profile.

### The base disk is read-only at the device
**Chose:** job and check VMs get the base and config disks through a read-only Virtualization.framework attachment, not only a read-only mount.
**Over:** trusting the guest's mount options.
**Because:** the job is root in its VM and can remount or write the raw device. The device tells the guest kernel it is read-only, and the kernel refuses writes to it even after `blockdev --setrw`: a job that tried got "Operation not permitted". On the Mac, Virtualization.framework opens the base file read-only, so a write that got past the guest kernel would still not reach it. The next job and the Mac saw the original bytes. `catflap check` proves the refusal each run ([check.md](check.md)). Decided while building.

### A base is trusted no more than its image
**Chose:** a base counts as built when the prep VM prints `catflap-exit 0`, which is the prep VM's own word.
**Over:** checking the base on the Mac.
**Because:** the Mac would have to read inside the disk to check it. The prep VM runs our init but the image's bytes, so a hostile image can shape its base, and the job runs that image anyway. Decided while building.

### What is not covered
- Bugs in the VM's isolation itself: Virtualization.framework, the hypervisor, the virtio devices.
- What a job sends to the internet. It can reach anything public, including the router's public address and any port that forwards back to the Mac. That is the way out and back in that the design allows.
- Denial of service: a job can use all the CPU, memory and disk it was given, and the relay's bandwidth.
- The Mac's IPv6 addresses are not probed, since the VM has no IPv6.
- The process that holds the GitHub credential. Until #7 is built, one `catflap` process holds the credential, holds network permission and creates the VMs. That is the unbuilt half of [invariant 7](../../INVARIANTS.md).
