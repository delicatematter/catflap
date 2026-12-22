# Limits

Code: `Supervisor.swift`, `Dispatcher.swift`, `Settings.swift`, `main.swift`, and the relay's `forwarder/`.

### CPU, memory and disk are VM properties
Defaults and ranges: 4 CPUs (1-64), 8 GiB memory (1-512), 32 GiB disk (1-2048), 1 VM at once (1-16), job limit 30 min (1-1440), start limit 5 min (1-1440). A prep VM gets 2 CPUs, 2 GiB, a 15 min limit. Each VM of the macOS base gets 4 CPUs and 8 GiB: the install 60 min, the first start 90 min, the clone check 10 min. Its disk is a sparse 96 GiB.

**Chose:** settings, or `catflap run`'s flags, set a VM's CPU count, memory and disk size. The VM cannot take more.
**Over:** limits enforced from outside the VM.
**Because:** the VM is the box. Its size is the most it can use of the Mac's CPU and memory ([isolation.md](isolation.md)).

### The time limit destroys the VM
**Chose:** when a limit passes, the VM is stopped and the run ends as timed out. `catflap run` needs `--timeout` in seconds. Its boot, with any wait for the base store, gets the same time; past it the run fails.
**Over:** asking the job to stop.
**Because:** nothing a VM says is trusted ([invariant 5](../../INVARIANTS.md)).

### A job gets 30 minutes from VM start
**Chose:** under `catflap serve`, a VM is destroyed 30 minutes after it starts, on Catflap's own clock. `jobLimitMinutes` in settings changes it.
**Over:** counting from when the scheduler says the job started.
**Because:** a scheduler is not trusted, so its word cannot move the limit later. VM start and job start are seconds apart, but a counted runner's job may start up to the start limit later and loses that time. Decided while building.

### A job that never starts goes at 5 minutes
**Chose:** a job whose scheduler has not said it started is ended 5 minutes after its offer was taken. The time covers the wait for the base store and the boot: a VM not running by then fails, and its slot frees. A base built for the job has its own limit, and the 5 minutes start again once it is built. `startLimitMinutes` in settings changes it.
**Over:** waiting out the full 30 minutes.
**Because:** a runner that failed to register holds a slot for nothing. Decided while building (issue 6).

### No VM is destroyed for low CPU
**Chose:** only the time limits destroy a running job's VM.
**Over:** a watchdog on CPU.
**Because:** the time limit already ends a stuck job.

### The relay caps a VM's flows
**Chose:** a relay carries at most 1,024 TCP connections and 1,024 UDP flows at once, and refuses a new one past that. A UDP flow ends after 30 s with nothing either way. Each TCP connection buffers at most 256 KiB each way, and each UDP flow 64 KiB. The relay holds its open-file limit to what the caps need, and fails at start if its hard limit is lower.
**Over:** upstream's flows without a limit, a 90 s UDP idle time, and gvisor's TCP buffers, which grow to 4 MiB each way. gvisor has no cap on established flows, so the forwarders keep their own count. The app's `posix_spawn` has no attribute for a child's limits, so the relay sets its own.
**Because:** each flow holds a socket on the Mac and memory in the relay, so one job could use up the Mac's ports, descriptors or memory. 1,024 is a guess at far more than a CI job opens at once. With 16 VMs, 16 relays take 16,384 TCP ports at most, the whole of macOS's ephemeral range. With every flow's buffers full, one relay holds about 0.75 GiB, against 8.4 GiB with gvisor's. A 256 KiB buffer gives a 128 KiB window to the guest; at a guessed 0.5 ms round trip, that is 2 Gbit/s per connection. Their effect on a job's download and upload speed is not measured yet: measure it in a real VM before the next release. The guest opens a UDP flow for each name lookup, so at 30 s the 1,024 places allow 34 new lookups a second, sustained, and 30 s still outlasts a lookup's few seconds. A TCP connection has no idle limit: it ends with the job's time limit, and a runner's connection may sit quiet for minutes. Decided while building.
**Revisit if:** a job needs more flows at once, a download in a VM is slower than on the Mac, or more VMs run at once than the ephemeral ports allow.
