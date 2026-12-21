# Engine

Code: `Sources/CatflapHost/`, `Supervisor.swift`, `guest/`. VMs run in the VM host process ([isolation.md](isolation.md)).

### Virtualization.framework directly, one way
**Chose:** `VZEngine` builds the VM from Virtualization.framework. The device list is `BootSpec` and nothing else: disks (`vda`, `vdb`, `vdc`), one network card, a console (`hvc0`, output only), entropy. Not configured: shared folders, virtiofs, Rosetta, vsock, USB, audio, clipboard, graphics, keyboard, pointer, memory balloon. The Mac gives a VM its disks and reads nothing back but the console. A macOS guest gets a graphics device only in the base's first start and on the GPU runner ([macos.md](macos.md)).
**Over:** Apple's Containerization package, and any engine with a guest agent.
**Because:** Containerization drives its guest through an agent over vsock, so `VZVirtualMachineInstance.toVZ` always adds a virtio socket device. [Invariant 1](../../INVARIANTS.md) allows no such device. An agent also means the Mac acts on the guest's replies. A one-way VM needs no agent: the guest init reads its orders from a disk, and its one reply is the exit line.
**Revisit if:** a job needs something from the Mac at run time that a disk given at boot cannot carry.

### A prep VM builds each image's base disk
**Chose:** a prep VM runs our fixed init. It pulls the image through the relay with `crane export` onto a new disk and writes the image's environment beside it. It also copies in the few Alpine tools that job and check VMs need, so they download nothing at boot.
**Over:** the Mac pulling or unpacking images, or every job VM pulling its own image.
**Because:** the Mac never parses image layers, and a second run of an image starts its command with no download. A reference may hold only `A-Z a-z 0-9 . _ : / @ + -`, may not start with `-`, and is at most 512 bytes. Anything else is refused before a VM starts, since crane takes it as an argument and errors print it. Measured with `rust:1-slim`: the command started 8.1 s after the first `catflap run`, and 0.3 s after the second. Decided while building.
**Given up:** the first run of an image waits for the prep VM.

### A setup script finishes a base
**Chose:** settings can name a setup script of ours, shipped in the app. The prep VM runs it once as root in the image's root, with the network, before the base is stored. The base is named by a hash of the image reference and the script's content. `setup/actions-runner.sh` adds `iptables` to the Actions runner image, and a `catflap-with-docker` command that starts `dockerd`, then runs its arguments as `runner` with the offer as the runner's config ([github.md](github.md)).
**Over:** a runner image of our own in a registry, or setup at every job's boot.
**Because:** nothing of ours is hosted, and a job downloads nothing before its command. The script is ours, so it is trusted like the guest init; no scheduler or job can supply one. Decided while building (issue 6).

### A job VM layers a scratch disk over the base
**Chose:** the base is `vda`, attached read-only. A fresh scratch disk, `vdb`, is formatted in the guest and laid over the base with overlayfs. The overlay is the job's root.
**Over:** a copy of the base per job, or one writable disk per image.
**Because:** a job sees a whole writable image but cannot change the base. Decided while building.

### The overlay is the root of the job's mount namespace
**Chose:** the job gets a mount namespace of its own. There the init moves the overlay onto `/` and chroots into it, as `switch_root` does. PID 1 keeps its own namespace.
**Over:** a plain chroot of the overlay; and `switch_root` or `pivot_root` in PID 1, which would replace the init that watches for the stop and reports the exit code, and `pivot_root` does not work on an initramfs root.
**Because:** a process that joins a mount namespace starts at its root. In a plain chroot that root is the initramfs. So `docker exec` started there, and a job with `container:` failed at its first step with `chdir to cwd … no such file or directory`; `docker run` passed. Measured with the move: `docker exec` runs in its working folder under the runner's `/__w` bind mount. The move needs the namespace's mounts to be private, which an initramfs with no systemd leaves them; were they shared, the move would fail and no job would run. Decided while building.

### A job root gets what a container runtime gives
**Chose:** before the job starts, the init writes `/etc/hosts` with `localhost`, links `/dev/fd`, `/dev/stdin`, `/dev/stdout` and `/dev/stderr` into `/proc/self/fd`, and mounts a tmpfs on `/dev/shm`. `/tmp` is a fresh folder on the scratch disk's ext4, mode 1777. The job's own script goes in `/dev/shm`, readable by root only, so the config stays in VM memory.
**Over:** a tmpfs `/tmp`, or leaving these to each image or setup script.
**Because:** Docker gives every container these, so images and workflows count on them. A real job's tests failed on a missing `localhost` and `/dev/stderr`. A tmpfs `/tmp` takes half the VM's memory and filled up when tests copied large files. Done in the init, so every image gets them and no base is rebuilt. Decided while building.

### Some paths sit on the scratch disk's ext4
**Chose:** each path in the base's `/etc/catflap/scratch-paths` gets a fresh folder on the scratch disk, bound over that path. So does `/tmp`. Job VMs also mount cgroup2.
**Over:** everything on the overlay.
**Because:** overlayfs cannot use an overlay as its upper layer. Docker's own overlays failed with "invalid argument" until `/var/lib/docker` sat on ext4. Measured on the Actions runner image: `docker build` and `docker run` pass as `runner`, and a container reaches the internet through the relay. Decided while building (issue 6).

### A failed job that filled its disk says so
**Chose:** the VM host holds the scratch disk open. When the VM stops, it reads the disk's allocated blocks through that descriptor. At 90% of the disk size or more, the job filled the disk. A job that did not succeed then gets `disk full` after its ending: in the log line (`ended app: build: failed: runner lost, disk full`), the menu note (`Runner lost, disk full`) and the notification. A job that succeeded gets no note.
**Over:** a line the guest prints, which the job controls (#50).
**Because:** the guest never discards, so a block a job wrote stays allocated, and the count is the Mac's own. Measured in real VMs on a 1 GiB disk: `dd` until the disk was full left 93.6% allocated, as root and as a user. The rest is ext4's own blocks that are never written. An empty job left 0.1%. Disk per VM under Caps stays the fix.
**Given up:** the reading says the disk was full at some point, not that this caused the failure. `fallocate` allocates nothing on the Mac, so a job that fills its disk only that way gets no note. Data deleted before ext4 wrote it out is not counted.

### The command travels on a config disk
**Chose:** a read-only `vdc` of raw bytes: a `catflap-config` line, a byte count, then shell lines the Mac quoted, an `export` per variable and an `exec` of the command. The kernel command line carries only the mode.
**Over:** the kernel command line.
**Because:** the arm64 kernel cuts its command line at 2048 bytes, and any guest process can read it. The config disk can hold a secret later: it is never logged and never on argv, and no named file ever holds its bytes ([storage.md](storage.md)). The VM host writes them after the VM has started, so the guest init waits up to 10 s for them. `catflap run --env NAME` takes the value from its own environment, not argv. Decided while building.

### The console is the only way back
**Chose:** output and the result come back on the console. The result is the last line, `catflap-exit <code>`, with a code from 0 to 255. It counts only if nothing follows it. The init prints a newline before it, and the parser drops that newline, so the output is the job's bytes exactly.
**Over:** a second channel such as vsock.
**Because:** the console is a device we already allow. The job controls the console, so the line is the job's own word, and Catflap trusts it for no more than the exit code. The empty line ends a job line that had no newline, which would otherwise swallow the exit line. Decided while building.

### The system line names the image
**Chose:** before the job starts, the Linux init prints `catflap-system`, then the image's `NAME` and `VERSION_ID` from os-release, for the menu's `machine`. It reads the file with the image's own `cat` in a chroot of the image, so links resolve inside the image, at most 4096 bytes and 5 seconds; the line is cut at 200 bytes. It prints the line even when empty, so the first is always the init's: the Mac takes only that one out of a Linux job's output. The Mac cleans it and cuts it like a job label, and never acts on it.
**Over:** the Mac reading the base disk, which means parsing a filesystem the image wrote; links followed by hand in the init, which let a link climb out of the image.
**Because:** the console is the only way back, and the image is not trusted ([invariant 5](../../INVARIANTS.md)). Decided while building.
**Given up:** an image with no `cat`, like a distroless one, shows only the kernel.
**Measured:** `ghcr.io/actions/actions-runner:latest` gives `Ubuntu 24.04` through its link to `../usr/lib/os-release`, and `alpine:3` gives `Alpine Linux 3.25.1`. In `alpine:3` with a link to `/../../../usr/lib/<file>`, the file inside the image was read; a link to `/dev/zero` gave an empty line at once, and a FIFO an empty line after 5 seconds. Each job then ran.

### A terminal gets no control bytes from a job
**Chose:** when its stdout is a terminal, `catflap run` removes C0 and C1 control bytes except tab and newline, in UTF-8 and overlong forms too. Output on a terminal is plain text, with no colors. A pipe gets the bytes unchanged.
**Over:** passing the job's bytes to the terminal.
**Because:** escape sequences can drive the terminal, and the job writes them. Decided while building.
