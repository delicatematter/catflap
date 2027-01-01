# Check

How [invariant 6](../../INVARIANTS.md) is meant to hold. Code: `Check.swift`, `Sources/CatflapHost/VMHost.swift`, `guest/probe.sh`.

`catflap check` runs it on demand, while no other Catflap runs. `catflap run` runs it before its job, and starts no job if it fails. `catflap serve` runs it at start: if it fails, serve prints the failing lines, starts no scheduler and exits 1. The menu bar app runs it at start and from the menu: until it passes no scheduler starts, and a violation later stops every VM ([menubar.md](menubar.md)).

The probes:

- The guest sees exactly one network card, three disks, a console and an entropy device. Writes to the base and config disks are refused.
- TCP to `10.0.0.1:22`, `100.100.100.100:53` and `169.254.169.254:80` is refused. `127.0.0.1:22` gets no connection.
- `github.com:443` and `api.github.com:443` connect. Jobs need both, and the probe VM contacts nobody else.
- The VM host's entitlements are exactly `app-sandbox` and `virtualization`, and its own TCP try is denied.
- Neither binary holds the other side's code.
- No run folder or relay is left.

The Mac's own addresses are not among them. The relay tests those itself, before the VM gets a network ([relay.md](relay.md#the-relay-tests-its-deny-check-at-start)).

With a macOS base, the network probes run again from a clone of it (`guest/macos-probe.sh`). Its VM must exit 0. A new base passes the same probes before any job gets it ([macos.md](macos.md)). While jobs hold both macOS slots, Check Isolation leaves this part out: a third macOS VM cannot start, and those jobs' base has passed it.

- It adds a link-local and a public IPv6 address, mDNS multicast, the subnet broadcast and another guest's address.
- A link-local address or another guest's address gets no answer: macOS sends those to the link, where only the relay sits. No answer counts as refused.

### The check fails closed
**Chose:** it passes only if the probe VM exits 0, every guest probe passes, every local probe is refused and at least one ran, at least two public probes connect, and no run folder or relay is left.
**Over:** passing when nothing answered.
**Because:** a check that probes nothing passes for any relay. Two public hosts show the VM is online, so a refusal is not a dead network.
**Given up:** a Mac that is offline starts no job. A fresh VM host sweeps its container when it starts, before the check asks. So `leftovers: none` after a host was killed shows that the sweep worked, not that nothing was ever left.

### A check that cannot reach the internet is no violation
**Chose:** a check passes, finds a violation, or could not test. It could not test only if nothing failed but public probes, whatever their result. The menu bar app then starts no job, leaves running VMs alone, and runs the check again when the Mac's network changes, or after 2 minutes. Everything else that fails, an error of the check included, is a violation.
**Over:** blocking until a person runs the check again, which also stopped every job in a short outage.
**Because:** an app that starts at login may start before Wi-Fi is up. No probe got through, so nothing says the running VMs are less isolated. The timer is for a captive portal or an outage elsewhere, which change nothing on the Mac.
A relay that ends before its VM is an error: one that fails its own test leaves the VM with no network, which looks the same from inside.
`serve`, `run` and `catflap check` end as on any failure, with the same exit codes. Waiting in `serve` would be a second retry loop with no menu to show it; what starts `serve` at boot can start it again.
**Measured:** in the signed app, with a relay built to find no way out, as on a Mac with no network, only the two public probes fail.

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
**Chose:** the probe VM has the same devices as a job VM. It checks that its virtio devices are exactly one network card, three disks, a console and an entropy device. It also tries to write a sector of the base and of the config disk after `blockdev --setrw`. Each guest probe must give its own expected result: `devices ok`, and `refused` for each write. A probe that could not try reports `unreadable`, which fails.
**Over:** trusting the `BootSpec`.
**Because:** these are a job's devices. With the base attached writable, or one device more, the check fails.

### The check downloads nothing
**Chose:** the probe VM boots with a blank base, attached read-only as a job's is. `probe.sh` uses only the busybox in the initrd.
**Over:** a base built from a small image, with tools from Alpine's servers.
**Because:** no job runs until the check passes. With a base built each day, a registry or package server that was down or blocked stopped every job. Busybox's `nc` names why a connection failed, so a name that did not resolve or a missing route reads `failed`, not `refused`.
**Given up:** the check no longer shows that a base can be built and mounted. A job's own prep shows that.

### The check scans no ports
**Chose:** the relay says whether it refuses the Mac's addresses. The VM tries a few fixed local addresses, to show that its traffic goes through the relay.
**Over:** finding the Mac's open ports by connecting to all 65,535 on each address, then trying each from the VM.
**Because:** inside a VM a refusal and a closed port look the same, so only an open port proved anything. The relay knows which it was. On a VPN's interface the scan took minutes, and security software can take it for an attack. A Mac with no open port could not pass.
**Given up:** the check trusts the relay's word about the Mac's addresses. The relay is our own code, and a test breaks its rule for each address and sees it refuse to start.

### The Linux probe sends 127.0.0.1 out of its VM
**Chose:** the probe VM takes `127.0.0.1` off its own loopback and routes it to the relay. Then it tries port 22 there. No answer counts as refused: the relay drops such a packet. If the route does not lead out, the check fails.
**Over:** a plain connect to `127.0.0.1`.
**Because:** a guest answers its own loopback, so a plain connect never reaches the relay.
**Given up:** the macOS probe runs as the guest user, who cannot change the route, so it does not try `127.0.0.1`. Its relay is the same program.

### UDP answers or does not
**Chose:** the macOS probe's two UDP tries, mDNS multicast and the subnet broadcast, pass on `no-answer`. The Linux probe has none.
**Over:** a refusal check for UDP.
**Because:** UDP gives no refusal. The relay's own test covers UDP.

### Output names probes, never addresses
**Chose:** targets are labels, like `private` and `cgnat`.
**Over:** printing addresses.
**Because:** the output can be pasted into an issue without the Mac's addresses.
