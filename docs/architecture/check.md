# Check

How [invariant 6](../../INVARIANTS.md) is meant to hold. Code: `Check.swift`, `VMHost.swift`, `guest/probe.sh`.

`catflap check` runs it on demand. `catflap serve` runs it at start: if it fails, serve prints the failing lines, starts no scheduler and exits 1. The menu bar app runs it at start and from the menu: until it passes no scheduler starts, and a failure later stops every VM ([menubar.md](menubar.md)).

### The check fails closed
**Chose:** it passes only if the probe VM exits 0, every guest probe passes, every local probe is refused, at least two public probes connect, no run folder or relay is left, and the probes cover the Mac's real listeners. No listener found is a failure. A name that does not resolve is a failure.
**Over:** passing when nothing answered.
**Because:** a check that probes nothing passes for any relay. The probes against the Mac's addresses and its listening ports show the relay refuses what is really there. Two public hosts show the VM is online, so a refusal is the relay and not a dead network.
**Given up:** a fresh VM host sweeps its container when it starts, before the check asks. So `leftovers: none` after a host was killed shows that the sweep worked, not that nothing was ever left. The check needs `localtest.me` and `<address>.nip.io` to resolve, since those probe a public name that leads to a local address. If they do not, it fails with `unresolved`.

### The VM host shows its own sandbox
**Chose:** the app reads the VM host's signed entitlements, which must be `app-sandbox` and `virtualization` and nothing else. The VM host itself tries a TCP connection to a public address, which the sandbox must deny. These two probes prove the split. The VM host also tries to read the owner's token. Its `denied` comes from the keychain's own access list, which refuses a program that did not store the item, with or without the sandbox. With no token stored, it shows `none`.
**Over:** trusting the entitlements file in the build.
**Because:** [invariant 7](../../INVARIANTS.md). A try from the app would show nothing about the VM host. A guest's console never gives a host probe, so a job cannot print one. Measured: with `network.client` added to the VM host by hand, the entitlements probe and the network probe both fail, and `serve` starts nothing. Decided while building (issue 7).
**Given up:** the keychain probe proves nothing about the sandbox.

### The guest checks its own devices
**Chose:** the probe VM has the same devices as a job VM, with a base of `alpine:3`. It checks that its virtio devices are exactly one network card, three disks, a console and an entropy device. It also tries to write a sector of the base and of the config disk after `blockdev --setrw`. Each guest probe must give its own expected result: `devices ok`, and `refused` for each write. A probe that could not try reports `unreadable`, which fails.
**Over:** trusting the `BootSpec`.
**Because:** these are a job's devices. With the base attached writable, or one device more, the check fails. Decided while building.

### Listeners are found by connecting from the Mac
**Chose:** connect to every port on each of the Mac's IPv4 addresses and on loopback, and probe each open port from the VM.
**Over:** reading the listener list with `netstat`.
**Because:** `netstat` shows nothing inside the App Sandbox.

### UDP answers or does not
**Chose:** the one UDP probe, the gateway's DNS, passes on `no-answer`.
**Over:** a refusal check for UDP.
**Because:** UDP gives no refusal. The probe answers when the relay's check is off, which is what it can show.

### Output names probes, never addresses
**Chose:** targets are labels from the Mac, like `mac-<interface>` and `gateway`.
**Over:** printing addresses.
**Because:** the output can be pasted into an issue without the Mac's addresses. Decided while building.
