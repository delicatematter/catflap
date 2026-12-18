# Scheduler

**Planned.** Nothing here is built. Today the only source of a Job is `catflap run`.

### A scheduler is a swappable source of jobs
**Chose:** a Scheduler hands Catflap jobs and hears how each ended. Catflap runs a configured list of them. GitHub Actions is the first. The VM, the relay, the limits and the check know nothing about any one scheduler.
**Over:** building Catflap around GitHub Actions.
**Because:** the Mac's spare cores can serve other work, such as re-encoding sent by a server.

### A scheduler is not trusted
**Chose:** a scheduler chooses the job. It cannot widen what a job shares or lift a limit ([invariant 5](../../INVARIANTS.md)).
**Over:** trusting the service that sends the work.
