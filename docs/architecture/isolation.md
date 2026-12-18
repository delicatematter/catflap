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

### What is not covered
- Bugs in the VM's isolation itself: Virtualization.framework, the hypervisor, the virtio devices.
- What a job sends to the internet. It can reach anything public, including the router's public address and any port that forwards back to the Mac. That is the way out and back in that the design allows.
- Denial of service: a job can use all the CPU, memory and disk it was given, and the relay's bandwidth.
- The Mac's IPv6 addresses are not probed, since the VM has no IPv6.
- GitHub credentials. There is no GitHub client yet.
