# Vocabulary

One name per concept. Use these spellings in types, files, flags and docs. A new concept gets a row in the PR that introduces it; an existing concept never gets a second name. A row names the concept; what code does is in the code.

Columns: the term as prose uses it, where it lives in the code, and what it means. **Planned** marks a concept with no code yet.

## Model

| Term | In code | Meaning |
|---|---|---|
| Job | `Job`, `catflap run` | One command to run in a fresh VM from one OCI image, with its environment and its CPU, memory, disk and time limit. Under `catflap serve`, one offer. |
| VM | `Machine`, `BootSpec` | A Linux virtual machine that runs one Job and is then destroyed. It has its own kernel, its disks, one network card, a console and an entropy device, and nothing else. |
| Prep VM | `catflap.mode=prep` | A VM that builds the base disk for one image and setup script, and is then destroyed. |
| Setup script | `SetupScript`, `setup/` | A script of ours, shipped in the app and named in settings, that the prep VM runs once as root in the image's root. |
| Scratch path | `/etc/catflap/scratch-paths` | A path a base lists to get a fresh folder on the scratch disk's ext4 instead of the overlay. |
| Engine | `Engine`, `VZEngine` | What boots a VM from a `BootSpec`: Virtualization.framework directly ([engine.md](engine.md)). |
| Supervisor | `Supervisor` | Runs VMs: builds a missing base, makes the run folder, starts the relay and the VM, enforces the time limit, and leaves nothing behind. |
| Relay | `relay/`, `catflap-relay`, `Relay` | The process that is a VM's only network: a small user-space network that opens each outbound connection itself. One per VM. |
| Deny list | `relay/deny`, `deny.Refused` | The address ranges the relay refuses. With the Mac's own addresses it makes the whole deny check, `deny.Allowed`. |
| Mac's own addresses | `deny.mac` | Every address on one of the Mac's interfaces, read at each dial. Refused whatever its range. |
| Gateway | `gatewayIP` | The relay's own address inside the VM's network. It serves no service. |
| Check | `catflap check`, `Supervisor.check`, `CheckReport` | The isolation check: a probe VM tries to reach the Mac and local targets, and the check passes only if all are refused ([check.md](check.md)). |
| Probe | `CheckReport.Probe`, `guest/probe.sh` | One try inside the check. A local probe must be refused, a public probe must connect, and a guest probe checks the VM's own devices. |
| Run folder | `RunFolder`, `catflap-<uuid>` | A folder in the sandbox's temporary folder that holds one VM's disk files. Locked while its run is alive. |
| Disk | `Disk`, `BootSpec.disks` | A file the VM sees as a virtio block device, writable or read-only at the device. |
| Base disk | `BaseStore` | One image's files after its setup script, and the guest's tools, written by a prep VM. Read-only to job VMs. At most 8 are kept, none older than 24 hours. |
| Base store | `BaseStore`, `bases/` | The folder of base disks in the sandbox's Application Support, with one lock for building them. |
| Scratch disk | `scratch.img` | A sparse file a job VM formats and lays over the base. Unlinked once the VM has it open. |
| Config disk | `ConfigDisk`, `config.img` | The command and environment as raw bytes, read-only to the VM. Written only after it is unlinked. |
| Sweep | `Supervisor.sweep` | At process start, removes run folders no live process holds, relays whose parent is gone, and base disks past their age. |
| Leftovers | `Supervisor.leftovers` | What a run left on the Mac. Empty after every run; a check with leftovers fails. |
| Guest init | `guest/init` | PID 1 of every VM. Sets up the network, then builds a base, runs the Job or runs the probes, and prints the exit line. |
| Initrd | `Resources/initrd` | An Alpine minirootfs with the guest init and `probe.sh`, built by `scripts/build.sh`. |
| Kernel | `Resources/kernel` | The Linux kernel from Apple's `container` tool, copied into the app by `scripts/build.sh`. |
| Console | `ConsoleReader`, `ConsoleParser` | The VM's one channel back to the Mac. Streamed to the caller, never written to a file. |
| Terminal filter | `TerminalFilter` | Removes control bytes from a job's output when `catflap run` writes to a terminal. |
| Exit line | `ConsoleParser.marker` | The last console line, `catflap-exit <code>`. It is the Job's result and nothing more. |
| Outcome | `Outcome` | How a run ended: exited with a code, timed out, or stopped with no exit code. |
| Time limit | `Job.timeout`, `--timeout`, `Settings.jobLimit` | How long a VM may run before it is destroyed. 30 minutes by default under `catflap serve`. |
| Start limit | `Settings.startLimit` | How long a VM may run before its scheduler says the job started. 5 minutes by default. |
| App Sandbox | `scripts/catflap.entitlements` | The macOS sandbox the app runs in, with three entitlements: sandbox, virtualization, outgoing network. The relay inherits it. |
| Entitlement | `scripts/*.entitlements` | A permission signed into a binary. |
| Catflap.app | `build/Catflap.app` | The built bundle: the tool, the relay, the kernel and the initrd, signed ad hoc. |
| Scheduler | `Scheduler` | A source of jobs. `catflap serve` runs the list in its settings ([scheduler.md](scheduler.md)). One kind is built: GitHub. |
| GitHub scheduler | `GitHubScheduler`, kind `github` | Takes GitHub Actions jobs for one scale set ([github.md](github.md)). |
| Scale set | `GitHubTarget.name` | GitHub's name for a group of runners Catflap provides. Its name is the `runs-on` label. |
| Message session | `GitHubScheduler.run` | The one long-polled queue on which GitHub sends job messages to a scale set. |
| Credential | `Keychain`, `catflap credential` | The owner's GitHub token, in the login keychain. Never reaches a VM. |
| Offer | `Offer` | One waiting job from a scheduler: an id, a label to show, and bytes for the VM's config disk. |
| Slot | `Dispatcher` | Room for one VM under the settings' most VMs at once. An offer is taken only while one is free. |
| Dispatcher | `Dispatcher` | Asks schedulers for offers while a slot is free, runs each in a fresh VM, and publishes the state the menu shows. |
| Settings | `Settings`, `catflap serve --config` | What `catflap serve` runs: image, setup script, command, VM size, limits, most VMs at once, and the schedulers. Holds no secret. |
| Ending | `Ending` | How an offer's VM ended, as its scheduler hears it: an outcome, stopped by Catflap, or failed. |
| One-job config | `JITConfig`, `catflap-github-runner` | GitHub's runner configuration that accepts one job. It is an offer's bytes. |
| Menu bar app | | **Planned.** The app's whole surface: a menu bar item with no Dock icon and no main window. |
