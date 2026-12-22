# Invariants

What always holds in Catflap. Only the owner changes this file. Each is a short rule with no setting. A pull request that breaks one is wrong.

1. **A job shares the Mac's CPU and memory and nothing else.** No shared folder, no clipboard, no Rosetta, no device beyond disk, network, console and entropy.
2. **A VM's only network is the relay, and the relay connects only to the public internet.** It refuses the Mac's own addresses, loopback, private, link-local, carrier-grade NAT and multicast ranges. A job that wants a service on the Mac or the local network goes out to the internet and back in, like any outside workload.
3. **One job per VM.** A VM is never reused. It is destroyed when its job ends, when its time limit passes, or when the owner stops it.
4. **A job cannot mount a path on the Mac, and nothing a job writes outlives the job.** No build cache, no disk and no log file is kept on the Mac.
5. **Catflap trusts neither a VM nor a scheduler.** A scheduler hands over jobs. It cannot change what a job shares. Catflap acts on its own clock and its own limits.
6. **If the isolation check fails, no job runs.**
7. **Catflap changes nothing system-wide.** No root, no system extension, no firewall rule. It runs under the App Sandbox, and the process that hosts a VM holds no network permission and no credential.
8. **A macOS guest gets a graphics device with no window, for its first start and for the GPU runner.** Linux guests still get none.
9. **A macOS base may hold a copy of this Mac's Xcode.** It is copied once when the base is built; a job gets no path into the Mac.
10. **While a macOS base is built, Catflap logs into that guest once over SSH to set it up.** Jobs never get this.
11. **The base disks that jobs boot from are kept between jobs.** They are built from Apple's macOS or an image, never from anything a job wrote.
12. **Catflap holds the macOS guest user's password while the base is built, and at no other time.**
