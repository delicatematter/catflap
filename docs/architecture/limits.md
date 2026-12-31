# Limits

Code: `Supervisor.swift`, `Dispatcher.swift`, `MacBase.swift`, `Settings.swift`, `main.swift`, and the relay's `forwarder/`.

### CPU, memory and disk are VM properties
Defaults and ranges: 4 CPUs (1-64), 8 GiB memory (1-512), 32 GiB disk (1-2048), 1 VM at once (1-16), job limit 30 min (1-1440), start limit 5 min (1-1440). A prep VM gets 2 CPUs, 2 GiB, a 15 min limit. Each VM of the macOS base gets 4 CPUs and 8 GiB: the install 60 min, the first start 90 min, the clone check 10 min. Its disk is a sparse 96 GiB.

**Chose:** settings, or `catflap run`'s flags, set a VM's CPU count, memory and disk size. The guest cannot take more. Its relay's CPU time and memory come on top ([below](#the-relay-caps-a-vms-flows)), and so does a little of the app's, for the log.
**Over:** limits enforced from outside the VM.
**Because:** the VM is the box. Its size is the most the guest can use of the Mac's CPU and memory ([isolation.md](isolation.md)).

### A job starts only with room for what it can write
**Chose:** a job's VM starts only while the Mac's free disk holds 20 GiB, plus what every running VM and a macOS base build can still write, plus what the new one can. A Linux job can write its whole scratch disk. A macOS job can write 96 GiB less what the base it is cloned from takes on the Mac. A macOS base is built only with room for 96 GiB and the restore image it downloads, on top of what the running jobs can still write.
The 20 GiB must be free now. The rest may count space macOS can purge when it is needed, its figure for important use. The VM host reads both for its own volume. Catflap reads them again when a VM starts or ends, and once a minute. A kind of job without room is held, also at its cap: no offer is taken, an ask in flight is dropped as a pause drops it, and its free slots read none. A hold is released only with 1 GiB to spare. The header reads `Low on disk` while a held kind has a free slot. The log gets one line when a kind is held and one when it is freed. An offer taken while another VM started ends as stopped, with a log line that names the disk, and its slot goes back. If the free disk cannot be read, every job is held, and the log line names the error. A base build held for disk starts once there is room.
**Over:** a macOS clone's whole 96 GiB.
**Because:** a disk file is sparse, so a job can write all of it, and macOS stalls on a full startup disk. A clone shares the base's blocks, which are on the Mac already, and the guest has only the rest of its disk free. A Linux scratch disk starts empty: the image's base is a separate read-only disk. The whole 96 GiB was measured too much: on a Mac with 282 GiB free and 32 GiB Linux disks, two macOS jobs left room for two Linux VMs of six. 20 GiB is a guess at the room macOS needs for swap and updates. A VM can write faster than macOS purges, so the floor counts only what is free now. Holding at the cap means a slot that frees is never offered on an old read. Without the 1 GiB, other files on the Mac could flip the hold each minute.
**Given up:** what a running VM wrote counts twice, so a long job may hold the next one longer than needed. A clone that rewrites the base's blocks takes new ones on the Mac, past its count: a guest that deletes base files and fills the space again can go over by up to the base's size. A prep VM building a Linux base is not counted. Space that anything else on the Mac takes is not foreseen. The stop at 8 GiB below covers all three. On a small disk a base build holds jobs, and jobs hold a base build, until the other ends.
**Revisit if:** jobs are held while the disk has room.

### Every VM stops when the Mac's disk is almost full
**Chose:** each running VM looks at the Mac's free disk every 2 seconds. With under 8 GiB free, it is stopped: jobs, a base build and the check alike. A job stopped this way ends as stopped, and the log names the disk. A base build starts again once there is room, from the image it has. Only what is free now counts, not what macOS could purge. The app reads it with `statfs` on its own container, which is on the same volume as the VMs' disks.
**Over:** stopping only the VM that writes most; asking the VM host, which counts as lost after 10 s without an answer, most likely on a disk this busy.
**Because:** the room above is a forecast, and macOS stalls on a full disk. Which VM took the space is not known, and stopping all of them frees the most at once. 8 GiB is a guess at 2 seconds of a fast disk's writes.
**Given up:** one job that fills the disk ends the others too. A free disk that cannot be read stops nothing; no new job starts on one.

### The time limit destroys the VM
**Chose:** when a limit passes, the VM is stopped and the run ends as timed out. `catflap run` needs `--timeout` in seconds. Its boot, with any wait for the base store, gets the same time; past it the run fails.
**Over:** asking the job to stop.
**Because:** nothing a VM says is trusted ([invariant 5](../../INVARIANTS.md)).

### A job gets 30 minutes from VM start
**Chose:** under `catflap serve`, a VM is destroyed 30 minutes after it starts, on Catflap's own clock. `jobLimitMinutes` in settings changes it.
**Over:** counting from when the scheduler says the job started.
**Because:** a scheduler is not trusted, so its word cannot move the limit later. VM start and job start are seconds apart, but a counted runner's job may start up to the start limit later and loses that time.

### A job that never starts goes at 5 minutes
**Chose:** a job whose scheduler has not said it started is ended 5 minutes after its offer was taken. The time covers the wait for the base store and the boot: a VM not running by then fails, and its slot frees. A base built for the job has its own limit, and the 5 minutes start again once it is built. `startLimitMinutes` in settings changes it.
**Over:** waiting out the full 30 minutes.
**Because:** a runner that failed to register holds a slot for nothing.

### No VM is destroyed for low CPU
**Chose:** only the time limits destroy a running job's VM.
**Over:** a watchdog on CPU.
**Because:** the time limit already ends a stuck job.

### The relay caps a VM's flows
**Chose:** a relay carries at most 1,024 TCP connections and 1,024 UDP flows at once, and refuses a new one past that. A UDP flow ends after 30 s with nothing either way, but one to port 53 ends 0.5 s after its last answer, or after 5 s without one. Each TCP connection buffers at most 256 KiB each way, and each UDP flow 64 KiB. A closed TCP connection keeps its place until the guest has taken its data. The relay serves one card address, the first it sees, and drops a frame the guest does not take in about 10 ms. The relay holds its open-file limit to what the caps need, and fails at start if its hard limit is lower.
**Over:** upstream's flows without a limit, a 90 s UDP idle time, and gvisor's TCP buffers, which grow to 4 MiB each way. gvisor has no cap on established flows, so the forwarders keep their own count. Upstream's switch keeps every card address it sees and retries a full socket without a pause. The app's `posix_spawn` has no attribute for a child's limits, so the relay sets its own.
**Because:** each flow holds a socket on the Mac and memory in the relay, so one job could use up the Mac's ports, descriptors or memory. 1,024 is a guess at far more than a CI job opens at once. With 16 VMs, 16 relays take 16,384 TCP ports at most, the whole of macOS's ephemeral range. A closed connection's data still takes memory, so it counts. With every flow's buffers full, one relay holds about 0.75 GiB, against 8.4 GiB with gvisor's. A 256 KiB buffer gives a 128 KiB window to the guest; at a guessed 0.5 ms round trip, that is 2 Gbit/s per connection. Measured in a real VM: 1 GiB from a public server came at 650 and 850 Mbit/s, against 780 and 900 on the Mac itself. Upload is not measured. The guest opens one or two UDP flows for each name lookup. At 30 s each, most of 5,000 lookups in 25 s failed for want of a place. As it is now, none of 35,000 failed, and 15 had to ask twice. A TCP connection has no idle limit: it ends with the job's time limit, and a runner's connection may sit quiet for minutes.
**Revisit if:** a job needs more flows at once, a download in a VM is slower than on the Mac, or more VMs run at once than the ephemeral ports allow.
