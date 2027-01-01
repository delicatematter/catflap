# Storage

How [invariant 4](../../INVARIANTS.md) holds. Code: `VMHost.swift`, `Storage.swift`.

Nothing is stored on the Mac for the long term, build caches included.

### Every disk lives in the VM host's container
**Chose:** base disks and run folders sit in the VM host's sandbox container. The app sends one VM's config bytes over XPC and never opens a disk.
**Over:** the app making the files and passing descriptors.
**Because:** Virtualization.framework attaches a disk image only by path, and the VM host's sandbox reads only its own container. Its file-handle attachment refuses a regular file.

### Scratch and config disks are unlinked once the VM has them
**Chose:** fresh files of zeros in a run folder per VM, unlinked as soon as the VM is running. Only then does the VM host write the config bytes, through its own descriptor.
**Over:** deleting the files when the VM ends, or a file-handle attachment.
**Because:** the VM keeps them open, so they are gone from the Mac's folders even after a `kill -9`. Virtualization.framework opens a disk file during `start`: a file unlinked after the attachment is made, or after `validate`, makes `start` fail. Its file-handle attachment refuses a regular file. So the files have names for the 80 to 100 ms that `start` takes. A `kill -9` then leaves files of zeros until the next start, never config bytes.

### A crash leaves nothing a job wrote
**Chose:** each run folder is locked while its run lives. When the VM host starts, its sweep removes unlocked folders and base disks past their age. A relay ends itself when its parent is gone; one that is hung stays, and the check names it ([check.md](check.md)). Ctrl-C, SIGTERM and SIGHUP stop the VM like a time limit.
**Over:** a cleanup that trusts the last run ended well.
**Because:** a crash can leave a folder until the next start. Its disks are already unlinked once the VM runs.
**Given up:** a prep VM's disk is not unlinked, so a `kill -9` during a prep leaves a half-written base in its run folder until the next start.

### The console is never a file
**Chose:** console output streams to the caller and is not kept. The menu bar app keeps the last lines of the last few VMs in memory, for its Logs window ([menubar.md](menubar.md)).
**Over:** a log file.
**Because:** a log is a job's output outliving the job.

### Base disks are the one thing kept, for a day
**Chose:** a sparse base disk per image reference, in the VM host's Application Support folder, named by a hash of the reference. It is rebuilt when it is older than 24 hours. Each time a base is stored, and at each start, bases older than 24 hours go, and then the oldest past the eighth. Besides bases, Catflap keeps only the kernel and initrd inside the VM host's bundle.
**Over:** pulling the image for every job, or a cache of layers or of anything a job wrote.
**Because:** a base holds only the image's own files and the guest's tools, never a job's writes, so it is no build cache. Job VMs attach it read-only ([isolation.md](isolation.md)). The Mac never reads inside one. Removing a base that a running VM has open is safe: the VM keeps reading the file until it closes it.
**Given up:** a moving tag such as `latest` can be up to a day old. Each base is a sparse file of up to 16 GiB.

### The macOS base is kept until the next macOS
**Chose:** one sealed base, `macos/base-<build>`, in the VM host's Application Support. Its files are read-only. A job runs on a clone of it in a run folder, unlinked once the VM runs. A base being built is `new-<build>`, then `unchecked-<build>` until it passed its checks. Its restore image, `<build>.ipsw`, is in the VM host's Caches until then. A base to delete is first renamed `old-<uuid>`, so no job clones half of one. A start's sweep removes that, a half-built or unchecked base and a partial image ([macos.md](macos.md)).
**Over:** a day's age, as Linux bases have.
**Because:** a base takes about half an hour to build and holds only Apple's macOS, the Command Line Tools and the runner. A newer macOS replaces it.

### No base is in a backup
**Chose:** at each start the VM host marks `bases` and `macos` as excluded from Time Machine.
**Because:** they take tens of GB, and Catflap can make each again.

### A half-written base is never used
**Chose:** the prep VM writes into its run folder. The file moves into the store only when the prep VM exits 0. One lock on the store, across processes, covers the build and lasts until the job VM has the base open.
**Over:** writing in place, or a lock per image.
**Because:** a prep VM that is killed, times out or fails leaves no base, and two runs never build the same base at once. A disk that starts like Apple's sparse image format is refused, since Virtualization.framework picks the format from those bytes. A rename leaves a running VM on the inode it opened.
**Given up:** runs wait for each other while any base is built. A signal ends the wait at once.
