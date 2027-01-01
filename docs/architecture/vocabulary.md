# Vocabulary

One name per concept. Use these spellings in types, files, flags and docs. A new concept gets a row in the PR that introduces it; an existing concept never gets a second name. A row names the concept; what code does is in the code.

Columns: the term as prose uses it, where it lives in the code, and what it means. **Planned** marks a concept with no code yet.

## Model

| Term | In code | Meaning |
|---|---|---|
| Job | `Job`, `catflap run` | One command to run in a fresh VM from one OCI image, with its environment and its CPU, memory, disk and time limit. Under `catflap serve`, one offer. |
| VM | `Machine`, `BootSpec` | A Linux or macOS virtual machine that runs one Job and is then destroyed. It has its disks, one network card, a console, an entropy device, and on the GPU runner a graphics device. Nothing else. |
| Prep VM | `catflap.mode=prep` | A VM that builds the base disk for one image and setup script, and is then destroyed. |
| Setup script | `SetupScript`, `setup/` | A script of ours, shipped in the app and named in settings, that the prep VM runs once as root in the image's root. |
| Scratch path | `/etc/catflap/scratch-paths` | A path a base lists to get a fresh folder on the scratch disk's ext4 instead of the overlay. |
| Engine | `Engine`, `VZEngine` | What boots a VM from a `BootSpec`: Virtualization.framework directly ([engine.md](engine.md)). |
| Supervisor | `Supervisor` | Runs VMs from the app: starts the relay and the console, asks the VM host for the VM, enforces the time limit, and leaves nothing behind. |
| VM host | `VMHost`, `VMHostCore`, `catflap-vmhost` | The XPC service in the app bundle that runs every VM and holds their disks. It has the sandbox and virtualization only: no network, no credential ([isolation.md](isolation.md)). |
| Relay | `relay/`, `catflap-relay`, `Relay` | The process that is a VM's only network: a small user-space network that opens each outbound connection itself. One per VM. |
| Deny list | `relay/deny`, `deny.Refused` | The address ranges the relay refuses. With IPv6, the Mac's networks and the way out it makes the whole deny check, `deny.Allowed`. |
| Mac's networks | `deny.onLink` | The whole prefix of each of the Mac's interfaces, read at each dial. Refused whatever its range. |
| Way out | `deny.wayOut` | The interface and gateway of the Mac's default route, or of a VPN that takes the whole internet. A relay connection leaves only through it. |
| Gateway | `gatewayIP` | The relay's own address inside the VM's network. It serves no service. |
| Check | `catflap check`, `Supervisor.check`, `CheckReport` | The isolation check: a probe VM tries to reach the Mac and local targets, and the check passes only if all are refused. One that only could not reach the internet could not test ([check.md](check.md)). |
| Probe | `CheckReport.Probe`, `guest/probe.sh` | One try inside the check. A local probe must be refused, a public probe must connect, a guest probe checks the VM's own devices, and a host probe checks the VM host's sandbox. |
| Run folder | `RunFolder`, `catflap-<uuid>` | A folder in the VM host's temporary folder that holds one VM's disk files. Locked while its run is alive. |
| Disk | `Disk`, `BootSpec.disks` | A file the VM sees as a virtio block device, writable or read-only at the device. |
| Base disk | `BaseStore` | One image's files after its setup script, and the guest's tools, written by a prep VM. Read-only to job VMs. The check's VM gets a blank one instead. At most 8 are kept, none older than 24 hours. |
| macOS base | `MacBase`, `MacStore`, `macos/` | The one sealed macOS disk every macOS job is cloned from, built from the newest restore image ([macos.md](macos.md)). Off out of the box. |
| Unchecked base | `MacStore.unchecked`, `unchecked-<build>` | A new macOS base that has not passed its checks. No job is cloned from it ([macos.md](macos.md)). |
| Restore image | `RestoreImage`, `<build>.ipsw` | Apple's macOS installer for virtual Macs, named by its build. In the VM host's Caches until its base is built ([macos.md](macos.md)). |
| First start | `GuestMode.macSetup` | The macOS base's one boot with a graphics device, in which Apple's guest setup makes the guest user and the bake runs. |
| Guest user | `macUser`, `runner` | The user Apple's guest setup makes in the macOS base. Its password is random per base and in memory only. |
| Bake script | `guest/macos-bake.sh` | What the first start runs as root over SSH: the Command Line Tools, the runner, `catflap-job`. The app passes it the job script. |
| `catflap-job` | `guest/macos-job.sh`, `/usr/local/libexec/catflap-job` | The macOS base's LaunchDaemon: runs the config disk's script as the guest user, prints the exit line and shuts down. On the GPU runner it logs the guest user in, and `catflap-session` runs the script. A failed login ends the job with 125. |
| Guest | `Guest` | What a job runs in: Linux, macOS, or macOS with a graphics device. Each is a scale set of its own: `<name>`, `<name>-macos`, `<name>-macos-gpu` ([guests.md](guests.md)). |
| Clone | `MacStore.clone` | A copy-on-write copy of the macOS base, with a fresh machine identifier, that one VM boots. |
| Base store | `BaseStore`, `bases/` | The folder of base disks in the VM host's Application Support, with one lock for building them. |
| Scratch disk | `scratch.img` | A sparse file a job VM formats and lays over the base. Unlinked once the VM has it open. |
| Config disk | `ConfigDisk`, `config.img` | The command and environment as raw bytes, read-only to the VM. Written only after it is unlinked. |
| Sweep | `VMHostCore.sweep` | When the VM host starts, removes run folders no live process holds and base disks past their age. |
| Leftovers | `Supervisor.leftovers` | What a run left on the Mac. Empty after every run; a check with leftovers fails. |
| Guest init | `guest/init` | PID 1 of every VM. Sets up the network, then builds a base, runs the Job or runs the probes, and prints the exit line. |
| Initrd | `Resources/initrd` | An Alpine minirootfs with the guest init and `probe.sh`, built by `scripts/build.sh` into the VM host's bundle. |
| Kernel | `Resources/kernel` | The Linux kernel from Kata Containers, the one Apple's `container` tool recommends, copied into the VM host's bundle by `scripts/build.sh`. Its version goes in the app's Info.plist as `CatflapKernel`. |
| Notice | `licenses/NOTICE.txt` | What Catflap.app ships from others: each version, license and link. Written by `scripts/notice.sh`. |
| Source archive | `build/Catflap-source.tar` | The source of the kernel and the Alpine packages, written by `scripts/source.sh` and attached to each release. |
| Version | `VERSION`, `.github/version.sh` | `X.Y.N`: `X.Y.0` is in the file, and N counts main's commits since it changed. |
| Console | `ConsoleReader`, `ConsoleParser` | The VM's one channel back to the Mac. Streamed to the caller, never written to a file. |
| Terminal filter | `TerminalFilter` | Removes control sequences and bytes from a job's output when `catflap run` writes to a terminal. |
| Exit line | `ConsoleParser.marker` | The last console line, `catflap-exit <code>`. It is the Job's result and nothing more. |
| System line | `ConsoleParser.systemMarker` | The Linux init's line before the job starts, `catflap-system <name> <version>` from the image's os-release. Shown as `machine`, never acted on. |
| Outcome | `Outcome` | How a run ended: exited with a code, timed out, or stopped with no exit code. |
| Time limit | `Job.timeout`, `--timeout`, `Settings.jobLimit` | How long a VM may run before it is destroyed. 30 minutes by default under `catflap serve`. |
| Start limit | `Settings.startLimit` | How long from taking an offer until its scheduler says the job started, the boot included. A base rebuilt for the job starts it again. 5 minutes by default. |
| App Sandbox | `scripts/*.entitlements` | The macOS sandbox every process of ours runs in. The app's has outgoing network, and the relay inherits it. The VM host's has virtualization. |
| Entitlement | `scripts/*.entitlements` | A permission signed into a binary. |
| Catflap.app | `build/Catflap.app` | The built bundle: the tool, the relay, and the VM host with the kernel and the initrd, signed ad hoc. |
| Scheduler | `Scheduler` | A source of jobs. `catflap serve` runs the list in its settings ([scheduler.md](scheduler.md)). One kind is built: GitHub. |
| GitHub scheduler | `GitHubScheduler`, kind `github` | Takes GitHub Actions jobs for one scale set ([github.md](github.md)). |
| Scale set | `GitHubTarget`, `ScaleSetMemory` | GitHub's name for a group of runners Catflap provides. Its name is this Mac's own name on GitHub, with the guest's suffix. Its labels are that name and its guest's labels. Catflap deletes only one it created or found with its labels; `scale-sets.json` keeps their ids ([github.md](github.md)). |
| Guest labels | `GuestLabels`, `GitHubTarget.accepts`, Accepts | The labels a guest's scale sets accept besides their name, set per guest in Settings. `catflap-linux`, `catflap-macos`, `catflap-macos-gpu` by default ([github.md](github.md)). |
| Runner group | `GitHubTarget.group`, the entry's `group`, Group | The group on GitHub an entry's scale sets live in. Default unless the entry names another ([github.md](github.md)). |
| Statistics | `Statistics` | The counts GitHub sends with the session and each message. They start counted runners. |
| Counted runner | `countedRunnersWanted`, `JobLabel.counted` | A runner started for a job the statistics count as assigned to the scale set, before any message names it. Its row reads `Waiting for a job` ([github.md](github.md)). |
| Message session | `GitHubScheduler.run` | The one long-polled queue on which GitHub sends job messages to a scale set. |
| Credential | `Keychain`, `catflap credential` | The owner's GitHub token, in the login keychain. Never reaches a VM. |
| Offer | `Offer` | One waiting job from a scheduler: an id, a label to show, and bytes for the VM's config disk. |
| Job label | `JobLabel` | What a scheduler tells of a job, to show: repository, name, job ref and run. |
| Job ref | `JobLabel.ref` | `#2903` when a job runs for a pull request, else its branch or tag. Shown after the name on a row ([menubar.md](menubar.md)). |
| Slot | `Dispatcher`, `MacSlots`, `FreeSlots` | Room for one VM: a Linux one under the settings' most VMs at once, or one of the Mac's two macOS guests, which a base build also takes. An offer is taken only while one is free. `FreeSlots` is the copy of the free counts that schedulers read. |
| Dispatcher | `Dispatcher` | Asks schedulers for offers while a slot is free, runs each in a fresh VM, and publishes the state the menu shows. |
| Settings | `Settings`, `SettingsFile`, `catflap serve --config` | What `catflap serve` and the menu bar app run: image, setup script, command, VM size, limits, most VMs at once, and the schedulers. Holds no secret. |
| Ending | `Ending` | How an offer's VM ended, as its scheduler hears it: an outcome, stopped by Catflap, failed, job failed, or runner lost. |
| Job failed | `Ending.jobFailed` | The scheduler said the job failed, or gave no known result, and its VM ended by itself. |
| Runner lost | `Ending.runnerLost` | The scheduler said a started job failed, or gave no known result, and its VM still ran 30 s later, so Catflap stopped it. |
| One-job config | `JITConfig`, `catflap-with-docker` | GitHub's runner configuration that accepts one job. It is an offer's bytes. |
| Menu bar app | `MenuBar`, `CatflapMenu` | The app's whole surface: a menu bar item with no Dock icon and no main window. `catflap` with no arguments ([menubar.md](menubar.md)). |
| Menu model | `MenuModel` | What the menu shows, as words and numbers: state word, glyph, VM rows, totals, recent jobs, check result, actions. |
| Job details | `VMRow.details` | A starting or running job's lines under its row, each a short key and a value: `repo`, `ref`, `task`, `time`, `machine` ([menubar.md](menubar.md)). |
| Job submenu | `JobMenu` | A starting or running job's submenu: Show Log and Stop Job, the only way the menu stops a job ([menubar.md](menubar.md)). |
| Usage | `VMUsage`, `UsageMeter`, `VMProcess` | A VM's CPU cores and memory in use, as the Mac counts its process. Asked only while the menu is open ([menubar.md](menubar.md)). |
| Connection | `Connection` | Whether a scheduler can hand over jobs now: connected, or not connected with its last problem ([scheduler.md](scheduler.md)). |
| Held | `Dispatcher.setHeld` | No job starts, a queued one included, because the last check could not reach the internet; running VMs go on ([check.md](check.md)). |
| Pause | `Dispatcher.setPaused` | No scheduler is asked for an offer; running VMs go on. |
| Disk reserve | `DiskReserve` | What the running jobs and a macOS base build may still write to the Mac's disk. One count for all of them ([limits.md](limits.md)). |
| Low on disk | `Dispatcher.State.lowOnDisk` | A scheduler is asked for no offer until the Mac's disk has room for one more VM ([limits.md](limits.md)). |
| Log book | `LogBook` | The last console lines of the last few VMs, in memory, for the Logs window. |
