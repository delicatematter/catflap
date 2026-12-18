# Limits

Code: `Supervisor.swift`, `main.swift`.

### CPU, memory and disk are VM properties
**Chose:** a Job sets its VM's CPU count, memory and disk size. The VM cannot take more.
**Over:** limits enforced from outside the VM.
**Because:** the VM is the box. Its size is the most it can use of the Mac's CPU and memory ([isolation.md](isolation.md)).

### The time limit destroys the VM
**Chose:** when the time limit passes, the VM is stopped and the run ends as timed out. `catflap run` needs `--timeout` in seconds.
**Over:** asking the job to stop.
**Because:** nothing a VM says is trusted ([invariant 5](../../INVARIANTS.md)).

## Planned

### A default time limit of 30 minutes
**Chose:** 30 minutes by default, set in Settings, counted from when GitHub reports the runner busy.
**Over:** counting from VM start, and no limit.
**Because:** the limit is for a job, so a VM waiting for work does not count. Decided while building the design (issue 1).

### No VM is destroyed for low CPU
**Chose:** only the time limit destroys a running job's VM.
**Over:** a watchdog on CPU.
**Because:** the time limit already ends a stuck job.

### An idle VM is replaced after 12 hours
**Chose:** a pool VM that has had no job for 12 hours is destroyed and replaced.
**Over:** keeping it until it gets a job.
**Because:** a runner that wedged while idle would otherwise sit for days, and a fresh VM gets a fresh registration. Decided in the design (issue 1).
