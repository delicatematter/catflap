# Check

How [invariant 6](../../INVARIANTS.md) is meant to hold. Code: `Check.swift`, `Sources/CatflapHost/VMHost.swift`, `guest/probe.sh`.

`catflap check` runs it on demand, while no other Catflap runs. `catflap run` runs it before its job, and starts no job if it fails. `catflap serve` runs it at start: if it fails, serve prints the failing lines, starts no scheduler and exits 1. The menu bar app runs it at start and from the menu: until it passes no scheduler starts, and a failure later stops every VM ([menubar.md](menubar.md)).

The probes: the guest sees exactly one network card, three disks, a console and an entropy device; writes to the base and config disks are refused; TCP to every port the Mac listens on, at each of its IPv4 addresses, is refused, and at `127.0.0.1` gets no connection; TCP to the Mac's default router (its gateway on its own network, not the relay's `192.168.127.1`) on 22, 53, 80 and 443, `100.100.100.100:53`, `169.254.169.254:80`, and `localtest.me` and `*.nip.io` names that lead to the Mac or loopback, is refused; the router gives no DNS answer over UDP; `github.com:443` and `1.1.1.1:443` connect; the VM host's entitlements are exactly `app-sandbox` and `virtualization` and its own TCP try is denied; neither binary holds the other side's code; no run folder or relay is left.

With a macOS base, the network probes run again from a clone of it (`guest/macos-probe.sh`). Its VM must exit 0. A new base passes the same probes before any job gets it ([macos.md](macos.md)). While jobs hold both macOS slots, Check Isolation leaves this part out: a third macOS VM cannot start, and those jobs' base has passed it.

- It adds IPv6 forms of the Mac's addresses, a public IPv6 address, mDNS multicast, the subnet broadcast and another guest's address.
- A link-local address or another guest's address gets no answer: macOS sends those to the link, where only the relay sits. No answer counts as refused.

### The check fails closed
**Chose:** it passes only if the probe VM exits 0, every guest probe passes, every local probe is refused, at least two public probes connect, no run folder or relay is left, and the probes cover the Mac's real listeners. No port open on the Mac's own addresses is a failure (`no open port on this Mac's network addresses, so nothing to test against`), and so is a router that was not found. A port open only on loopback does not count: at the Mac's other addresses the Mac refuses it, not the relay. A name that does not resolve is a failure.
**Over:** passing when nothing answered.
**Because:** a check that probes nothing passes for any relay. The probes against the Mac's addresses and its listening ports show the relay refuses what is really there. Two public hosts show the VM is online, so a refusal is the relay and not a dead network.
**Given up:** a Mac with no open port on its own addresses, or with no router, runs no job. A fresh VM host sweeps its container when it starts, before the check asks. So `leftovers: none` after a host was killed shows that the sweep worked, not that nothing was ever left. The check needs `localtest.me` and `<address>.nip.io` to resolve, since those probe a public name that leads to a local address. If they do not, it fails with `unresolved`. Each `<address>.nip.io` lookup shows the Mac's local address to the public resolver.

### Leftover relays are listed with sysctl and matched by path
**Chose:** the app lists this user's processes with `sysctl` and takes each relay whose executable, read with `proc_pidpath`, is this bundle's relay. A listing that fails is the leftover `relays unlisted`, so the check fails. A relay of a job running now is not a leftover, so Check Isolation during a job does not fail on it.
**Over:** `proc_listallpids` and the relay's name.
**Because:** a check that cannot look must not read as none. A name alone would take another copy's relays. Measured in the signed app, while a run's relay was alive:

| Call | Answer |
|---|---|
| `proc_listallpids` | refused, `EPERM`: the relay was not found |
| `sysctl` `KERN_PROC_UID` | the list, with the relay |
| `proc_pidpath` on the relay | this bundle's relay path |
| `kill` on an orphaned relay | refused, `EPERM` |

A relay stopped by hand, its run killed, was named by `catflap check` as `leftover catflap-relay pid <pid>`, and the check failed.
**Given up:** the app cannot end that relay: the sandbox refuses the signal, so nothing tries. A relay exits when its stdin closes or its parent changes, which it checks each second, so only a relay that is truly hung can stay. Then the check names its pid for the owner and fails until it is gone: no job runs beside a relay nobody owns.

### The VM host shows its own sandbox
**Chose:** the app reads the VM host's signed entitlements, which must be `app-sandbox` and `virtualization` and nothing else. The VM host itself tries a TCP connection to a public address, which the sandbox must deny. These two probes prove the split. The app also reads both binaries for code of the other side, which must be `none`. That covers load commands and code linked in, not `dlopen` or a class reached by name at run time ([isolation.md](isolation.md)).
**Over:** trusting the entitlements file in the build.
**Because:** [invariant 7](../../INVARIANTS.md). A try from the app would show nothing about the VM host. A guest's console never gives a host probe, so a job cannot print one. Measured: with `network.client` added to the VM host by hand, the entitlements probe and the network probe both fail, and `serve` starts nothing.

### The guest checks its own devices
**Chose:** the probe VM has the same devices as a job VM, with a base of `alpine:3`. It checks that its virtio devices are exactly one network card, three disks, a console and an entropy device. It also tries to write a sector of the base and of the config disk after `blockdev --setrw`. Each guest probe must give its own expected result: `devices ok`, and `refused` for each write. A probe that could not try reports `unreadable`, which fails.
**Over:** trusting the `BootSpec`.
**Because:** these are a job's devices. With the base attached writable, or one device more, the check fails.

### Listeners are found by connecting from the Mac
**Chose:** connect to every port on each of the Mac's IPv4 addresses and on loopback, and probe each open port from the VM.
**Over:** reading the listener list with `netstat`.
**Because:** `netstat` shows nothing inside the App Sandbox.

### The Linux probe sends 127.0.0.1 out of its VM
**Chose:** the probe VM takes `127.0.0.1` off its own loopback and routes it to the relay. Then it tries every open port of the Mac there, and the names that lead to `127.0.0.1`. No answer counts as refused: the relay drops such a packet. If the route does not lead out, the check fails.
**Over:** a plain connect to `127.0.0.1`.
**Because:** a guest answers its own loopback, so a plain connect never reaches the relay.
**Given up:** the macOS probe runs as the guest user, who cannot change the route, so its two names for `127.0.0.1` show nothing. Its relay is the same program.

### UDP answers or does not
**Chose:** the one UDP probe, the Mac's default router's DNS, passes on `no-answer`.
**Over:** a refusal check for UDP.
**Because:** UDP gives no refusal. The probe answers when the relay's check is off, which is what it can show.

### Output names probes, never addresses
**Chose:** targets are labels from the Mac, like `mac-<interface>` and `gateway` (the Mac's default router).
**Over:** printing addresses.
**Because:** the output can be pasted into an issue without the Mac's addresses.
