# Limits

Code: `Supervisor.swift`, `Dispatcher.swift`, `Settings.swift`, `main.swift`.

### CPU, memory and disk are VM properties
**Chose:** settings, or `catflap run`'s flags, set a VM's CPU count, memory and disk size. The VM cannot take more.
**Over:** limits enforced from outside the VM.
**Because:** the VM is the box. Its size is the most it can use of the Mac's CPU and memory ([isolation.md](isolation.md)).

### The time limit destroys the VM
**Chose:** when a limit passes, the VM is stopped and the run ends as timed out. `catflap run` needs `--timeout` in seconds.
**Over:** asking the job to stop.
**Because:** nothing a VM says is trusted ([invariant 5](../../INVARIANTS.md)).

### A job gets 30 minutes from VM start
**Chose:** under `catflap serve`, a VM is destroyed 30 minutes after it starts, on Catflap's own clock. `jobLimitMinutes` in settings changes it.
**Over:** counting from when the scheduler says the job started.
**Because:** a scheduler is not trusted, so its word cannot move the limit later. Without warm VMs, VM start and job start are seconds apart. Decided while building.

### A job that never starts goes at 5 minutes
**Chose:** a VM whose scheduler has not said its job started is destroyed 5 minutes after the VM started. `startLimitMinutes` in settings changes it.
**Over:** waiting out the full 30 minutes.
**Because:** a runner that failed to register holds a slot for nothing. Decided while building (issue 6).

### No VM is destroyed for low CPU
**Chose:** only the time limits destroy a running job's VM.
**Over:** a watchdog on CPU.
**Because:** the time limit already ends a stuck job.
