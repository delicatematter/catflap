# Isolation

How [invariants 1, 2 and 7](../../INVARIANTS.md) and the three layers fit.

A job is a box in a basement with no way into the Mac. It reaches the internet and nothing else: no files, no devices, no local network.

### Three layers
**Chose:** the VM, the relay and the App Sandbox.
**Over:** one strong layer.
**Because:** each guards against a different failure.

| Layer | Guards against | Note |
|---|---|---|
| VM | the job reaching the Mac's files or devices | [engine.md](engine.md) |
| Relay | the job reaching the Mac or a local network | [relay.md](relay.md) |
| App Sandbox | a bug in Catflap's own code | below |

Catflap is a small airlock, not a security product.

### Each process holds only what its work needs
**Chose:** three processes, each under the App Sandbox with entitlements of its own.

| Process | Entitlements | Holds | Can reach |
|---|---|---|---|
| `catflap`, the app | `app-sandbox`, `network.client` | the owner's token, the schedulers, the clock, each VM's relay and console | the internet and its own container |
| `catflap-relay`, one per VM | `app-sandbox`, `inherit`: the app's | one VM's network | the public internet only, by its own check ([relay.md](relay.md)). Its sandbox is the app's and does not hold it to that |
| `catflap-vmhost`, the VM host | `app-sandbox`, `virtualization` | the VMs, the base disks and the run folders | its own container: no network, no keychain item |

**Over:** one process with all three entitlements.
The VM host can also list this user's processes with `sysctl` and read their name and start time. Its sandbox allows that, and it does so only to find the VM's process ([menubar.md](menubar.md)). Only that process's CPU time and memory leave the host; no other process's name reaches the app.
**Because:** [invariant 7](../../INVARIANTS.md): the process that hosts a VM holds no network permission and none of the owner's credentials. The app starts no VM and opens no disk. `catflap check` proves the VM host's half each run ([check.md](check.md)). Ad hoc signing is enough, as long as each binary sits in the app bundle. No process has a listening socket or the user's folders.

### Each binary links only its side
**Chose:** three libraries. The app and the VM host each link the shared one and never each other.

- `catflap` links `CatflapMenuUI`, `CatflapMenu`, `CatflapCore` and `CatflapShared`.
- `catflap-vmhost` links `CatflapHost` and `CatflapShared`.

`CatflapCore` holds the token, the schedulers, GitHub and the clock. `CatflapHost` holds the engine, the base store and the host's end of XPC. `CatflapShared` holds what crosses between them: the request, the errors and the XPC message format.
**Over:** one library, with the entitlements as the only split.
**Because:** [invariant 7](../../INVARIANTS.md). A binary that does not hold the code cannot run it, whatever its entitlements. `catflap check` reads both binaries. The VM host's binary must have no load command for Security, Network or CFNetwork, and must not hold `CatflapCore` or `URLSession`. The app's must have none for Virtualization, and must not hold `CatflapHost`. A load command is not the whole picture: CryptoKit, which the host uses for SHA-256, brings Security in at run time. The lines also miss a framework opened with `dlopen` and a class reached by name at run time. The entitlements and the host's network probe stop those. Measured: with `CatflapHost` depending on `CatflapCore` and calling it, the host's line fails; with `CatflapCore` depending on `CatflapHost` and calling it, the app's line fails. The VM host's keychain probe went with its own Security code.

### The VM host is an XPC service in the bundle
**Chose:** `Contents/XPCServices/com.delicatematter.catflap.vmhost.xpc`. launchd starts one for each app process, and it ends with that process.
**Over:** a helper the app starts as a child, or VMs in the app beside a network service.
**Because:** a child inherits the app's sandbox whole, network entitlement included, so it cannot be narrower than the app. An XPC service gets a sandbox and a container of its own. The app passes it two descriptors per VM, the VM socket end and the console write end. Measured with an ad hoc signature: `run`, `serve` and `check` reach it from the bare executable; its `connect` fails with "Operation not permitted"; it cannot read the app's `Resources`, so the kernel and initrd sit in its own bundle. The app keeps the network, since a relay it starts inherits it.

### The app keeps the clock, and the VM host ends with the app
**Chose:** the app times every VM and asks the VM host to stop it. Every ask gets 10 s to answer, on a clock that stops while the Mac sleeps; a finish that keeps a base gets 60 s, since it prunes old bases. A wait answers within 5 s, running or stopped, so a hung host shows while a VM runs. A boot gets the start limit, then 10 s to answer its cancel. If the VM host dies, its VMs' jobs fail. When the app's connection ends, the VM host stops every VM and exits, at most 5 s later.
**Over:** limits kept inside the VM host.
**Because:** [invariant 5](../../INVARIANTS.md): Catflap acts on its own clock, and the clock belongs with the dispatcher. No VM may run on with nobody timing it. Measured: 3 s after a `kill -9` of `catflap run`, the VM host, Apple's VM process and the relay were all gone.

### A lost VM host ends Catflap
**Chose:** a VM host that does not answer in time is lost. Every job on it fails with "the VM host stopped answering", no offer is taken, and `serve` and `run` exit with that line. The menu bar app starts a fresh copy of itself and exits ([menubar.md](menubar.md)). A boot may wait minutes for the store, so meanwhile the app pings the host every 5 seconds; the VM host's XPC service answers a ping before its actor. A host stopped during a boot, a check's or a job's, is lost within about 15 seconds. That rests on a test with a fake host and the injected clock, and on one stop by hand: a whole-process SIGSTOP of the host as the check's VM appeared was found in 10.5 s, and the host and its VM were gone 15.5 s after the stop. A host that is busy but alive and misses a ping is not measured.
**Over:** dropping the host and starting another.
**Because:** the app cannot kill the host: the sandbox refuses the signal with "Operation not permitted". A dropped connection does not end a host that hangs, and its VMs run on. The app's own exit is what makes the system end the host and its VMs. Measured with the host stopped by SIGSTOP during `serve`'s check: `serve` exited 10.5 s later, and the host and Apple's VM process were gone 15.8 s after the stop.

### The VM host leaves when a VM outlives its deadline
**Chose:** the app gives each VM a deadline at boot: its own bounds plus 60 s. A stop request moves it to 10 s from then. The deadline ends when the VM stops, before any prune. A thread of the host's own checks each second, apart from Virtualization.framework's queue and from XPC. A VM past its deadline makes the host exit at once, which ends every VM it holds.
**Over:** trusting the app's clock alone.
**Because:** [invariant 3](../../INVARIANTS.md): a VM is destroyed when its time limit passes. A host whose VM queue is stuck never stops a VM, even when asked. The app's clock still acts first; this is the backstop. It cannot help a host that is stopped whole, like the SIGSTOP above.

### No second Seatbelt profile
**Chose:** the relay inherits the App Sandbox instead of running under a profile of its own.
**Over:** a profile for the relay, as the design first said.
**Because:** measured: a sandboxed process cannot apply a second profile: `sandbox-exec` fails with "Operation not permitted". A Seatbelt profile also cannot express address ranges, so the relay's check does the network filtering either way.
**Revisit if:** the relay can be launched outside the app's sandbox with its own profile.

### The base disk is read-only at the device
**Chose:** job and check VMs get the base and config disks through a read-only Virtualization.framework attachment, not only a read-only mount.
**Over:** trusting the guest's mount options.
**Because:** the job is root in its VM and can remount or write the raw device. The device tells the guest kernel it is read-only, and the kernel refuses writes to it even after `blockdev --setrw`: a job that tried got "Operation not permitted". On the Mac, Virtualization.framework opens the base file read-only, so a write that got past the guest kernel would still not reach it. The next job and the Mac saw the original bytes. `catflap check` proves the refusal each run ([check.md](check.md)).

### A base is trusted no more than its image
**Chose:** a base counts as built when the prep VM prints `catflap-exit 0`, which is the prep VM's own word.
**Over:** checking the base on the Mac.
**Because:** the Mac would have to read inside the disk to check it. The prep VM runs our init but the image's bytes, so a hostile image can shape its base, and the job runs that image anyway.

### What is not covered
- Bugs in the VM's isolation itself: Virtualization.framework, the hypervisor, the virtio devices. The guest runs in Apple's `com.apple.Virtualization.VirtualMachine` process, which Virtualization.framework starts for the VM host. It runs as the Mac's user, in a sandbox that Apple wrote, not Catflap's. A bug there reaches what Apple's sandbox allows.
- The graphics device of the GPU runner. Its guest sends work to the Mac's own GPU, through Apple's graphics code and the GPU's driver, so more of the Mac is open to a bug than with any other guest. Leave `GPU runner` off if no job needs it.
- A program already running as the Mac's user. It can act as Catflap and read its token.
- The owner's keychain file. The VM host can open it read-only, and its contents are encrypted. The host holds no keychain code, and an item trusts only the app that stored it. Measured and accepted.
- What a job sends to the internet. It can reach anything public.
- The router's public address, and any port there that forwards back to the Mac. The router sees a job's connection come from the Mac, inside the network, so it may trust it more than one from outside. Turn UPnP and NAT-PMP off on the router: they let a program inside the network open ports to it.
- A VPN that carries all of the Mac's traffic. A job goes out through it too, and reaches every public address the VPN reaches, also one that only its members can ([relay.md](relay.md#one-way-out)).
- Denial of service: a job can use all the CPU, memory and disk it was given, and the relay's bandwidth. The relay's own CPU time and memory come on top of the VM's, within its caps ([limits.md](limits.md#the-relay-caps-a-vms-flows)). When the Mac's disk is almost full, every VM stops ([limits.md](limits.md#every-vm-stops-when-the-macs-disk-is-almost-full)).
- What the Mac's resolver knows. A job can look up any name as the Mac can, so it can learn that a company's internal name exists. Local addresses are left out of the answers ([relay.md](relay.md#the-macs-resolver-answers-the-guests-lookups)).
