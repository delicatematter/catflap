# Scheduler

Code: `Scheduler.swift`, `Dispatcher.swift`, `Settings.swift`, `main.swift`. One kind is built: `github` ([github.md](github.md)).

### A scheduler is a swappable source of jobs
**Chose:** a `Scheduler` yields offers and hears how each ended. `catflap serve` runs the list of schedulers in its settings. The VM, the relay, the limits and the check know nothing about any one scheduler.
**Over:** building Catflap around GitHub Actions.
**Because:** the Mac's spare cores can serve other work, such as re-encoding sent by a server.

### A scheduler is not trusted
**Chose:** an offer is an id, a label and some bytes. The bytes reach the VM only on its config disk, as `CATFLAP_OFFER` in base64, at most 64 KB. The label is cut to 80 characters, with control and format characters removed. It is shown and never acted on. A scheduler may give the label only when the job starts; the row then takes it, cleaned the same way. Settings set the image, setup script, command, CPU, memory, disk, limits and the most VMs at once.
**Over:** letting an offer choose any of those.
**Because:** the service that sends the work can be wrong or hostile ([invariant 5](../../INVARIANTS.md)).

### No limit, stop or shutdown waits on a scheduler
**Chose:** each call into a scheduler runs in its own task. The dispatcher stops waiting when it has to, and abandons the task. `ended` is never awaited. A scheduler that hangs, ignores cancellation or throws cannot keep a VM past its limits, hold a slot, or keep `serve` from exiting.
**Over:** calling the scheduler inside the code that enforces a limit.
**Because:** a task group waits for every child, so one `started` that ignored cancellation kept both limits from firing. Found in review.
**Given up:** an `ended` that never returns keeps one small task per finished VM.

### A scheduler that misbehaves is slowed, not trusted
**Chose:** after a thrown error, a refused offer or a failed VM, the dispatcher waits 5 seconds on its clock before asking that scheduler again, and asks only if a slot is still free. The ask that went out while the failed VM booted is dropped, as a pause drops it. An offer whose id already has a VM is dropped with one log line. Whatever a scheduler sends that reaches a log is cleaned and cut like a label.
**Over:** asking again at once.
**Because:** a scheduler that fails at once forever would spin the process. Decided while building. Without the drop, a runner for a named job started at once after a failed VM, so a Mac-side cause failed them back to back (0.4.0 log, 2026-12-22).

### No VM runs until a job waits
**Chose:** `serve` first runs the isolation check and builds the base disk, so no job's limit holds a first-time build. With no scheduler in the settings, no base is built. Otherwise the build starts when the check passes, so a scheduler that cannot be made yet, like one waiting for the token, holds no build. A failed check ends `serve`. A failed build is tried again after 5 s, doubling to 2 minutes: the Mac may start Catflap before its network is up. Then each scheduler is asked for an offer only while a slot is free, and each offer gets a fresh VM. With more offers than slots, the rest wait with their scheduler. A VM also starts for each job GitHub's statistics count as assigned to the scale set ([github.md](github.md)).
**Over:** a pool of idle VMs, each holding a registered runner.
**Because:** an idle VM holds memory and a credential for nothing.
**Given up:** a job waits for its VM to boot: about 2.5 s for the runner image, until Docker answers.

### A slot is room for one VM
**Chose:** a slot is free while fewer VMs run than the settings allow. Each scheduler waits for a free slot, then for an offer, then takes a slot. An offer that arrives after another scheduler took the last slot waits for the next one, for at most the start limit. Then it ends as failed.
**Over:** a slot held by a scheduler while it waits.
**Because:** a held slot would sit empty while its scheduler has nothing. Decided while building.

### One VM's failure touches no other
**Chose:** each VM has its own task, run folder, relay, disks and limits. A failed boot ends only that offer. `Dispatcher.stop` stops one VM by id. Stopping `serve` stops every VM and returns once each has ended.
**Over:** state shared across VMs.
**Because:** a hostile job must not be able to end another's. Decided while building.

### Settings come from a file
**Chose:** `catflap serve --config FILE` reads JSON with the fields of `Settings`. The App Sandbox reads only files in the app's own container, so `--config -` reads the file from stdin. The file holds no secret.
**Over:** a flag per setting.
**Because:** settings are many and structured. An unknown key is refused, so a typo cannot silently take a default. Each number has a range. Decided while building.

### The menu reads a state stream
**Chose:** `Dispatcher.states` carries each change. Per VM it gives the label, the start time, and the CPUs and memory the VM was given. It also gives the offers waiting for a slot, whether a base disk is being built, each scheduler's connection, and the last 5 ended jobs, kept in memory only. The state also says whether the dispatcher is paused.
**Over:** use in the state.
**Because:** use is asked of the VM host only while the menu is open ([menubar.md](menubar.md)). Decided while building.

### A scheduler reports its connection as a value
**Chose:** `run` gets a callback and calls it with `Connection` on each change: `notConnected(reason)` or `connected`. A scheduler starts as not connected with no reason. A scheduler that keeps no connection reports connected at once. The reason is the entry's name, then the failing step's short form: `example-org: HTTP 403`, `example-org: no answer`. It holds no secret and no address. The dispatcher cleans and cuts it like a label and puts it in the state, one per scheduler in the settings' order. The GitHub scheduler is connected once its session opens and after each poll that works. A failed open or a dropped poll is not connected.
**Over:** the menu reading the log.
**Because:** a log line is for people and changes with its wording. Decided in issue 29.
