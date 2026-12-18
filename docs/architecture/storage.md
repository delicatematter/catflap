# Storage

How [invariant 4](../../INVARIANTS.md) holds. Code: `Supervisor.swift`.


### The disk is unlinked once the VM has it
**Chose:** a fresh sparse file in a run folder per VM, unlinked as soon as the VM is running.
**Over:** deleting the file when the VM ends.
**Because:** the VM keeps the file open, so it is gone from the Mac's folders even after a `kill -9`. Decided while building.

### A crash leaves nothing a job wrote
**Chose:** each run folder is locked while its run lives. At process start the sweep removes unlocked folders and relays whose parent is gone. Ctrl-C, SIGTERM and SIGHUP stop the VM like a time limit.
**Over:** a cleanup that trusts the last run ended well.
**Because:** a crash can leave a folder and a relay until the next start. The disk is already unlinked once the VM runs. Decided while building.

### The console is never a file
**Chose:** console output streams to the caller and is not kept. Planned: the last lines per VM, in memory, for a log window.
**Over:** a log file.
**Because:** a log is a job's output outliving the job.

### Catflap keeps only its own read-only assets
**Chose:** the kernel and the initrd inside the app, and nothing else.
**Over:** a cache of images or layers.
**Because:** the guest pulls images through the relay each time. A job can use GitHub's cache over the internet.
**Given up:** the time to download an image again.
