# Vocabulary

One name per concept. Use these spellings in types, files, flags and docs. A new concept gets a row in the PR that introduces it; an existing concept never gets a second name. A row names the concept; what code does is in the code.

Columns: the term as prose uses it, where it lives in the code, and what it means. **Planned** marks a concept with no code yet.

## Model

| Term | In code | Meaning |
|---|---|---|
| Job | `Job`, `catflap run` | One command to run in a fresh VM from one OCI image, with its CPU, memory, disk and time limit. Planned: a GitHub Actions job. |
| VM | `Machine`, `BootSpec` | A Linux virtual machine that runs one Job and is then destroyed. It has its own kernel, a disk, one network card, a console and an entropy device, and nothing else. |
| Engine | `Engine`, `VZEngine` | What boots a VM from a `BootSpec`. Today Virtualization.framework directly. Which engine stays is open ([engine.md](engine.md)). |
| Supervisor | `Supervisor` | Runs one VM at a time: makes the run folder, starts the relay and the VM, enforces the time limit, and leaves nothing behind. |
| Relay | `relay/`, `catflap-relay`, `Relay` | The process that is a VM's only network: a small user-space network that opens each outbound connection itself. One per VM. |
| Deny list | `relay/deny`, `deny.Refused` | The address ranges the relay refuses. With the Mac's own addresses it makes the whole deny check, `deny.Allowed`. |
| Mac's own addresses | `deny.mac` | Every address on one of the Mac's interfaces, read at each dial. Refused whatever its range. |
| Gateway | `gatewayIP` | The relay's own address inside the VM's network. It serves no service. |
| Check | `catflap check`, `Supervisor.check`, `CheckReport` | The isolation check: a probe VM tries to reach the Mac and local targets, and the check passes only if all are refused ([check.md](check.md)). |
| Probe | `CheckReport.Probe`, `guest/probe.sh` | One try inside the check, to one target. A local probe must be refused; a public probe must connect. |
| Run folder | `RunFolder`, `catflap-<uuid>` | A folder in the sandbox's temporary folder that holds one VM's disk. Locked while its run is alive. |
| Disk | `BootSpec.disk` | A sparse file the guest formats and fills. Unlinked once the VM has it open. |
| Sweep | `Supervisor.sweep` | At process start, removes run folders no live process holds and relays whose parent is gone. |
| Leftovers | `Supervisor.leftovers` | What a run left on the Mac. Empty after every run; a check with leftovers fails. |
| Guest init | `guest/init` | PID 1 of every VM. Sets up the network, then runs the Job or the probes, and prints the exit line. |
| Initrd | `Resources/initrd` | An Alpine minirootfs with the guest init and `probe.sh`, built by `scripts/build.sh`. |
| Kernel | `Resources/kernel` | The Linux kernel from Apple's `container` tool, copied into the app by `scripts/build.sh`. |
| Console | `ConsoleReader`, `ConsoleParser` | The VM's one channel back to the Mac. Streamed to the caller, never written to a file. |
| Exit line | `ConsoleParser.marker` | The last console line, `catflap-exit <code>`. It is the Job's result and nothing more. |
| Outcome | `Outcome` | How a run ended: exited with a code, timed out, or stopped with no exit code. |
| Time limit | `Job.timeout`, `--timeout` | How long a VM may run before it is destroyed. |
| App Sandbox | `scripts/catflap.entitlements` | The macOS sandbox the app runs in, with three entitlements: sandbox, virtualization, outgoing network. The relay inherits it. |
| Entitlement | `scripts/*.entitlements` | A permission signed into a binary. |
| Catflap.app | `build/Catflap.app` | The built bundle: the tool, the relay, the kernel and the initrd, signed ad hoc. |
| Scheduler | | **Planned.** A source of jobs. Catflap runs a configured list of them; GitHub Actions is the first ([scheduler.md](scheduler.md)). |
| One-job token | | **Planned.** In the GitHub scheduler, a runner configuration that accepts one job. |
| Pool | | **Planned.** A fixed number of idle VMs, each holding one registered one-job runner. |
| Idle VM | | **Planned.** A pool VM waiting for its job. Replaced after 12 hours. |
| Menu bar app | | **Planned.** The app's whole surface: a menu bar item with no Dock icon and no main window. |
