# Check

How [invariant 6](../../INVARIANTS.md) is meant to hold. Code: `Check.swift`, `guest/probe.sh`.

Today `catflap check` is a command the owner runs. Planned: the app runs it at start, and no job runs if it fails.

### The check fails closed
**Chose:** it passes only if the probe VM exits 0, every local probe is refused, at least two public probes connect, nothing is left on the Mac, and the probes cover the Mac's real listeners. No listener found is a failure. A name that does not resolve is a failure.
**Over:** passing when nothing answered.
**Because:** a check that probes nothing passes for any relay. The probes against the Mac's addresses and its listening ports show the relay refuses what is really there. Two public hosts show the VM is online, so a refusal is the relay and not a dead network.
**Given up:** the check needs `localtest.me` and `<address>.nip.io` to resolve, since those probe a public name that leads to a local address. If they do not, it fails with `unresolved`.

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
