# Limits

Code: `Supervisor.swift`, `Dispatcher.swift`, `Settings.swift`, `main.swift`.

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
