# Menu bar app

Code: `Sources/CatflapMenu/`, `Sources/CatflapMenuUI/` (the SwiftUI files), `MenuBar.swift`, `MenuModel.swift`, `LogBook.swift`. The approved mockup and glyphs are in `design/`.

Catflap is one minimal `.app`: download it from GitHub and it starts. It can start at login, lives almost wholly in the menu bar, and shows VM logs.

### One executable, two faces
**Chose:** `catflap` with no arguments, or with only the `-psn_` argument Finder may add, is the menu bar app: `LSUIElement`, no Dock icon, no main window. Any other argument goes to the tool, so `--help` prints usage. Only one Catflap runs for a user: the app and every command that starts a VM take an exclusive `flock` on `running.lock` in the container before anything else, and the kernel drops it when the process ends.
**Over:** a second app or a helper for the menu.
**Because:** one bundle, one signature, one sandbox container. Finder and login start it with no arguments. A second process has a VM host of its own, whose sweep at start would remove a base the first one is building.

### The app runs what `serve` runs
**Chose:** `MenuBar` runs the isolation check, and only after a pass makes a `Dispatcher` with the settings' schedulers. While the first check runs the state is Checking, the menu shows which part runs, like `Testing a Linux VM`, and the Logs item can be clicked. No window opens by itself. A failed check is Blocked, and the menu shows its failing lines as `catflap check` prints them. A check that finds a violation later stops every VM. One that only could not reach the internet reads Connecting, with its failing lines, and runs again by itself ([check.md](check.md)).
**Over:** starting the schedulers beside the check.
**Because:** [invariant 6](../../INVARIANTS.md). Without a dispatcher no scheduler can be asked for a job.

### The menu draws a model
**Chose:** `MenuModel` is built from the dispatcher's state stream, the check's result, the settings and the login switch. It holds only words and numbers. Tests check it; the views draw it.
**Over:** views that read the dispatcher.
**Because:** tests run against the fake engine and scheduler, with no window server.

### A row shows use over given, read from outside the VM
**Chose:** while the menu is open, the app asks the VM host for usage at most every 2 seconds. The host answers outside its actor, like a ping. An ask not answered within 2 seconds gives no reading, and never loses the host: it is only a number to show. The host reads each VM's process from the Mac's own accounting, `proc_pidinfo` with `PROC_PIDTASKINFO`: CPU time, user plus system, and resident memory. Cores in use are the CPU time between two readings over the time between them, so a job shows memory first and cores 2 seconds later. Its `usage` line reads `1.5/4 cpu & 0.2/8 GB memory`, each bounded by what was given and with a meter before it. A closed menu drops the readings. The totals line sums the same bounded readings: cores in use against the smaller of the Mac's core count and the caps' total (VM limit times cores per VM), as `13.7 of 16 cores`; memory in use against the caps' total, as `36.9 of 48 GB`. Its two meters fill by that use. A line with no reading yet shows the cap alone, `16 cores`, with no meter, as `usage` shows its given amounts, `4 cpu & 8 GB memory`.
**Over:** given amounts only, or anything read from the guest. The totals first added the given caps, so six VMs using 0.1 to 3.8 of 4 cores read `24 of 24 cores`, which is not their use.
**Because:** the menu shows what runs, what waits, and the CPU and memory in use. Nothing comes from the guest ([invariant 5](../../INVARIANTS.md)). Virtualization.framework has no call for a VM's use or its process.
**Measured:** inside the VM host's sandbox, with its present entitlements:

| Call on the VM's process | Answer |
|---|---|
| `proc_listpids`, all or by parent | refused, `EPERM` |
| `sysctl` `KERN_PROC_ALL`, `KERN_PROC_UID` | the list |
| `proc_pidinfo` `PROC_PIDTBSDINFO` | name, start time, parent 1 |
| `proc_pid_rusage` `RUSAGE_INFO_V4` and `V0` | refused, `EPERM` |
| `proc_pidinfo` `PROC_PIDTASKINFO` | CPU time and resident memory |
| `proc_pidinfo` `PROC_PIDLISTFDS` | refused, `EPERM` |

The app's sandbox gave the same answers. The VM's process is Apple's `com.apple.Virtualization.VirtualMachine`, a child of launchd. The host takes the one such process of this user that appeared while it started the VM. It finds none if two appear at once, and the row then shows the given amounts. Each reading checks the process's start time, so a reused pid reads as gone. Measured by hand, not repeatable from the repo: a temporary probe in a local build of `catflap run` sent the usage ask every 2 seconds and printed the readings. With the busybox image, two busy loops on 4 cores read 2.0 cores and an idle VM 0.0. Resident memory was about 250 MB idle, and 1.7 GB while a shell in the guest held a 700 MB string. Resident memory counts the process's own code and Virtualization.framework's buffers too. Not measured: the menu app with a busy VM.

### Values are drawn, actions are menu items
**Chose:** the header, VM rows and their details, totals, recent jobs, check lines, Check Isolation and Start at Login and Notifications are custom views. Pause, Logs, Settings and Quit are standard items.
**Over:** all standard items.
**Because:** a standard item cannot hold columns or a word flush with the key equivalents.

### Every starting or running job shows its details below it
**Chose:** under a starting or running job's row, always and with no click, a column of short keys in the secondary color and a column of values:

| Key | Value |
|---|---|
| `repo` | `acme/app`: GitHub names the repository without its owner, so the scale set's organization is put before it |
| `ref` | `#2903`, or the whole branch or tag |
| `task` | the job's name |
| `usage` | CPU and memory, each with a meter, below |
| `machine` | what the job runs on, below |

A line whose value is unknown is left out. A value is cleaned and cut like a job label, then cut in the middle to fit. Queued jobs and bases stay one line. The run time over the time limit, `1m 30s / 30m`, ends the row itself, with no meter; the run id is left out.
**Over:** a click that opens and folds them.
**Because:** an active job is always worth reading, so its details need no click. Use on one line and the time at the row's end leave room for the job's name and ref. The run id and Xcode are not needed there.
**Given up:** the time limit is the job limit only; the start limit or a scheduler's end can stop a job sooner. A menu with many jobs is long: six lines each.

### `machine` says what the job runs on
**Chose:** a Linux guest reads `<name> <version>, Linux <kernel>`, like `Ubuntu 24.04, Linux 6.18.56`. The name and version come from the image's system line ([engine.md](engine.md)); until it arrives, or if the image has none, `Linux 6.18.56`. The kernel version is read from the kernel at build time into the app's Info.plist. A macOS guest reads `macOS 27.3`, with ` +graphics` on the GPU runner; the version is the catalog's for the base's build ([macos.md](macos.md)), else `macOS`. Nothing about Xcode.
**Over:** anything the Mac would read from a guest's disk.
**Because:** the console is the only way back from a VM, and every other value is the Mac's own.

### Show Log and Stop Job are in the row's submenu
**Chose:** the row keeps a native submenu with only Show Log, off until the job has log lines, and Stop Job. Hover opens it. Stop Job is the only way the menu stops a job, with no dialog: opening the submenu is the deliberate step. It goes off once chosen, and both items go off when the row leaves the menu, so no job is stopped twice.
**Over:** a Stop button drawn into the row under the pointer.
**Because:** a click on the row gave no sign of whether it stops the job. AppKit draws no submenu arrow on an item with a view, so the row draws the system's `chevron.right` where key equivalents sit, and its values end 16 points further left.

### A row says what it is
**Chose:** a job's row reads `<repository>: <job name>` from the job's message. A counted runner reads `Waiting for a job` until a message names its job ([github.md](github.md)). GitHub may give any runner another job; the row takes that job's name when `JobStarted` names it.
**Over:** the runner's or scale set's name, which read only `catflap`.
**Because:** `catflap` alone does not say which job runs.

### A job's line shows its pull request or branch
**Chose:** a job's line reads its name, then its ref in the secondary color: `app: build  #2903` for a pull request, else the branch or tag, `app: build  main`. The name leaves out the repository's owner; the details show `acme/app`. A job whose ref is neither shows no ref. Queued, starting, running and recent rows all show it. The name is cut first. A ref past 18 characters is cut in the middle, `feature/r…-cleanup`. A ref wider than the row's whole room is cut in the middle to fit, so the line stays one line. The details list the full ref. A notification names the job as its row does, with its short ref: `app: build (#2903) started`. A VM raises no "started" notification until a message says its job started. Everything comes from the job's own messages ([github.md](github.md)), so no job costs a GitHub call.
**Over:** the run id on the line. It has 11 digits: `run 20000000078` takes 112 points, and a running row had 159 for name and ref together beside CPU and memory. A menu wider than 420 points.
**Because:** a row should say what the job is at a glance, from what the API already gives. The 420-point width and the name without the repository's owner let a row say what the job is at a glance.
**Given up:** the repository owner's name on the row. On a running row, `app: test  #2903` shows whole; a longer name is cut, never the ref, and the details show it whole.
**Not measured:** the menu on screen, since no build was launched.

### Glyphs are drawn from the SVG shapes
**Chose:** `Glyph` draws the shapes of `design/glyph-*.svg` with Core Graphics. The closed flap and the cat are template images. Blocked is not a template: its flap takes the menu bar's text color and its dot stays red.
**Over:** loading the SVG files.
**Because:** `NSImage` renders the SVG masks blurred. Measured: the drawn glyphs differ from a resvg render of the SVGs only in edge antialiasing.

### Pause stops asking, not running
**Chose:** while paused, the dispatcher asks no scheduler for an offer and drops an ask in flight. An offer that comes as the ask is dropped ends as stopped, so its scheduler removes its runner. Running VMs go on to their end.
**Over:** stopping VMs on pause.
**Because:** a pause should not throw away work.
**Given up:** the job of an offer dropped that way waits for GitHub to give it to a runner again.

### A save never changes work under way
**Chose:** a save stops, restarts and resizes no VM that runs or starts. Each keeps the caps it started with. New caps apply to the next VM. `VMs at once` set below the number running stops nothing; no VM starts until the count is under the cap. A save that changes only caps touches no scheduler. A changed GitHub entry restarts only its own scheduler, and a new token restarts all. The dispatcher tells them apart by the scheduler object: `MenuBar` hands it the ones it keeps. A replaced scheduler's VMs go on, and the start limit no longer stops them, since the old scheduler can no longer say their job started. The job limit still holds.
**Over:** restarting every scheduler on any change, which stopped a VM whose job had not yet been seen to start.
**Given up:** a replaced scheduler's VM whose job never starts runs to its job limit.

### Settings live in the container
**Chose:** the same JSON `serve` reads, at `Application Support/Catflap/settings.json` in the app's container. The window edits the GitHub schedulers and the caps; the image, setup script and command stay as the file has them. With no file, the app runs the Actions runner image with no scheduler, and builds no base.
**Over:** a second format or `UserDefaults`.
**Because:** one format, one validation.

### The Settings window is a grouped form
**Chose:** SwiftUI's grouped `Form`, Apple's style for settings, with five sections: GitHub, Caps, Linux, macOS and Isolation. Linux holds one `Accepts` field. macOS holds three checkboxes: `macOS guests` and `GPU runner`, each beside its scale set name with an `Accepts` field under it, and `Xcode` ([macos.md](macos.md)). Beside `GPU runner` stands `Weaker isolation`, since its guest uses the Mac's GPU ([isolation.md](isolation.md)). An `Accepts` field holds its guest's labels apart by spaces. It is off while its guest is off, and then keeps its labels unchecked. The system draws the headers, the row spacing and the separators. Every text field has the stock rounded border; without it a grouped form draws a field with no border, and an empty field looked like a label. Every field in GitHub has a label. Each entry is one row: `Org`, its field, `Name`, its field, across the whole row. Under it, `Group` names the entry's runner group, with `Default` shown when empty ([github.md](github.md)). The two fields share the free width, three fifths to Org. The Token row is last: its field runs up to one minus and plus control at the row's end, as Finder's search criteria and Mail's rules use. Plus adds an entry under the last one. Minus removes the last one, and is off while there is only one. Org takes only an organization's name. Name is this Mac's own name on GitHub, short enough that `<name>-macos-gpu` is at most 64 characters. With no entry it starts as the Mac's computer name, made valid, else `catflap`; a new entry starts with the first entry's name. An entry with only the default is not saved. Caps and Isolation each split into two equal halves on one middle line. A Caps half has columns of label, field and unit. Every cap field has one width. Save sits under the form at the bottom right. The window is 480 points wide, not resizable, and floats above other windows until it closes. It is as tall as its content, up to 960 points or the screen's height less 60; past that the form scrolls.
**Over:** the columns form. It has no section headers or separators, and it read as one long list.
**Because:** Apple's own settings never show a field that looks read-only but can be edited.

### The window opens in front and focuses the first Org field
**Chose:** opening Settings or Logs calls `NSApp.activate(ignoringOtherApps: true)`, then `makeKeyAndOrderFront`, then `orderFrontRegardless`. Settings floats above other windows. When it appears, the first Org field takes the cursor.
**Because:** two faults. On the first release, the window itself was the first responder, so typed keys went nowhere until a field was clicked. And the cooperative `activate()` is refused to an accessory app while another app is frontmost, so the window opened behind it. Measured with a probe copy, opened by a notification with Finder frontmost: with `activate()` the app stayed inactive and the window was not key; with this change the app was active and the window key within 0.5 s. A test cannot show activation.

### A main menu carries the Edit keys
**Chose:** the app installs a main menu with the stock Edit items: Undo, Redo, Cut, Copy, Paste and Select All, with their standard actions and keys. The menu bar never shows it.
**Because:** Cmd+V did nothing in Settings. AppKit finds those keys only in the main menu, and an accessory app has none unless it makes one.

### Save saves everything, and only when it would change something
**Chose:** Save stores the entries, the caps and a typed token together. Nothing is stored unless all of it passes. A typed value that is not a token reads `Not a token` beside the field. A label GitHub would refuse reads `Not a label` beside its field ([github.md](github.md)). An entry with the organization and name of one above it reads `Duplicate` beside its Name. Save is enabled only when the window is complete and differs from what is saved. Complete means each kept entry has a valid organization name and name, each label is valid, and each cap is in its range. Save is also disabled while a save runs. A save that worked closes the window. A failed save keeps the window open as typed and shows the problem. Opened again, the window shows what is saved, the token stand-in if a token is stored, and Save off. `MenuBar.save` asks the window to close, so tests check it.
**Because:** on the first release, Save on an untouched window saved the same settings and showed nothing, so it looked broken. `MenuBar.canSave` decides, so tests check it.

### The token is typed once and never shown
**Chose:** the Token row is always one secure field. With a token stored, it shows a fixed run of dots: never the token, nor its length. Focus clears the dots for typing; leaving the field empty brings them back. The dots are never stored and are no change, so they do not enable Save. Save sends a typed token to `GitHubCredential`, the code `catflap credential set github` uses. The window cannot remove a token; `catflap credential remove github` does. `TokenField` holds these states, so tests check them.
**Because:** reading the secret could ask for keychain approval, and nothing needs it shown.

### The token is read off the main thread
**Chose:** every keychain call of the app runs on one serial queue, `KeychainQueue`, and `MenuBar.readToken` is the one read. It runs at start, on Check Isolation and on a save that types no token, not when the check runs again by itself. A second ask while a read waits joins it, so a person sees one prompt. The check, the base disk build, the menu, Settings and Logs never wait for it. While it waits, no GitHub scheduler is made: the menu reads Connecting with `keychain: waiting for permission`, and the log gets that line once. Deny reads `keychain: access denied` and is read again only on those three. Settings open with the Token field empty and show the dots within a second of the answer.
**Over:** reading on the main thread, which sat in macOS's prompt while the app showed nothing and its menu could not open.
**Because:** each ad hoc build is a new program to the keychain, so macOS asks again after every update. Seen: four jobs stayed queued for two hours until a person answered.

### Settings show the last isolation check by category
**Chose:** the Isolation section has two halves. The left one shows Mac, and under it five categories, indented: Sandbox, Mounts, Devices, Network and Leftovers. The right one shows Local network and Internet. Each half is a grid: marks in one column, names in one, words in one. Each check line gets its category where the line is made. The binaries' links and the probe VM's exit count as Sandbox. Each line shows a mark, its name and one word when every line in it passed: `Enforced`, `None`, `Denied`, `Blocked` or `Reachable`. Otherwise the mark is red and the word is its first failed line. The word takes the rest of its half, wraps onto a second line, and is cut in the middle only past that. Mac reads `Isolated` when all five pass, and `Failed` when one fails; the failed category carries the reason. Before a check ends the section reads Checking. While a check runs, the header shows a spinner. The window reads the result every second. It has no button: Check Isolation in the menu runs the check. The full report stays in `catflap check` and the Logs window.
**Over:** one row per check line.

### The state says whether a job can reach this Mac
**Chose:** the header reads the first that holds:

| State | When |
|---|---|
| Checking | the first isolation check has not ended |
| Blocked | the check failed |
| Connecting, before the first pass | the check could not reach the internet |
| Paused | paused |
| Connecting, also while jobs run | a later check could not reach the internet: no new job starts |
| Low on disk | a scheduler waits for room on the Mac's disk ([limits.md](limits.md)) |
| Running | a job has a row |
| Pending Configuration | no GitHub entry, or no token |
| Connecting | a scheduler has not opened its job session, or is retrying |
| Connecting, `keychain: waiting for permission` | macOS waits for a person to allow the token's read |
| Connecting, `keychain: access denied` | a person pressed Deny on that prompt |
| Waiting for jobs | every scheduler is connected |

While Connecting, one line under the state shows the first scheduler's last problem as it reported it, like `example-org: HTTP 403`. It goes when that session opens. The glyph is the closed flap until a job has a row; then the cat shows the number of jobs.
**Because:** Idle hid whether a job could reach this Mac, even while connected and fetching.

### A job has a row from the moment it is handed over
**Chose:** a job's row appears when its scheduler hands the offer to the dispatcher. It reads `Queued` while it waits for a slot, `Starting` while its VM is prepared or boots, then its run time over its limit. Queued and Starting rows count as jobs. A base disk built before any scheduler is asked shows as a row `Base disk`, reading `Building`; it is not a job. While the macOS base is built, one row `macOS base` reads its step: `Downloading`, `Installing`, `Copying Xcode`, `Setting up` or `Baking`, with a percent where one exists. A failed build reads `Failed · again in 4m 10s`. So does a failed look at the catalog or a failed download while no base is ready. A queued job and a base have no details and no submenu, so they cannot be stopped.
**Because:** once work starts, the menu counts it: a job whose VM is being built is one job, not zero.

### Logs are the last lines in memory
**Chose:** `LogBook` keeps the last 500 lines of the last 20 VMs, lines cut at 1000 bytes, through the terminal filter, which drops whole control sequences (colors, cursor moves, titles), without bidi and zero-width characters. An ended VM's log goes before a running one's. Catflap's own lines are one more entry, Catflap, with the same bounds. A VM adds at most 512 KiB a second; past that, one line says that lines were left out, since shaping a line costs the app more than printing it costs a guest. Nothing is written to a file.
**Because:** [invariant 4](../../INVARIANTS.md).

Catflap's own lines also go to the unified system log through `os.Logger`, subsystem `com.delicatematter.catflap`, category `app`, `github` or `vm`, marked public so `log show` reads them. They pass the one entry point, `LogBook.note`, which hands each line to a `SystemLogSink`. A repository, ref, workflow, job or organization name goes into a line as `\(name: x)` and is private there: `log show` reads `<private>`, the Logs window reads the name. Today that is a job's row name, like `app: build`. Why: such names are often private, and the system log is kept and goes into a sysdiagnose. A VM's console output goes to the Logs window only: it is the job's data and can hold anything. Catflap's own lines hold no secret and no job output; a line that would must not be logged. No file is written.

### Start at Login is `SMAppService.mainApp`
**Chose:** the switch registers the app as a login item. It is off until turned on. A failed change shows Failed beside it; a login item waiting in System Settings shows Approve.
**Measured:** an ad hoc signed, sandboxed copy of the app, run from a temporary folder, turned it on (`enabled`) and off (`notRegistered`) with no prompt. Not measured: that it starts after a logout and login.

### Notifications announce a job's start and end
**Chose:** the dispatcher reports two events: the scheduler says the job started, and the job ends ([scheduler.md](scheduler.md#a-job-ends-as-its-scheduler-says)). `JobAnnouncer` turns each into one `UNUserNotificationCenter` notification through the `JobNotifier` protocol, so tests post nothing real. Title `Catflap`; body the row's name and its short ref, then `started`, or the name, `finished`, `failed`, `failed: runner lost`, `timed out` or `stopped`, then `, disk full` when a failed job filled its disk ([engine.md](engine.md)), and `in` the run time (left out when the job never started). Nothing else goes in: no token, path, other failure reason or console output. No sound. The menu item `Notifications` sits under Start at Login with a check mark, on by default, kept as `notifications` in the settings file; a file without it reads as on. `JobNotifier` only passes calls to macOS; `JobAnnouncer` decides, so tests cover each permission. The first post while macOS has not asked asks it; a denial is never asked again, because macOS shows no second prompt. The menu shows the item off while macOS denies notifications; turning it on then opens the Notifications pane of System Settings. The log gets one line when Catflap asks, when the owner answers, when macOS has them denied or allowed again, and when macOS refuses a post. Why: after a first prompt went unanswered and the app quit, macOS reported them denied, and nothing showed it. Nothing is in the Settings window. Quit waits until the posts are made, within its 15 seconds, so the jobs it stops are announced.
**Over:** a second source of events, or per-event and sound choices.
**Because:** a job's start and its end are the moments worth a notification. Not measured: that an ad hoc signed app is allowed to post.

### Quit waits at most 15 seconds
**Chose:** Quit stops every VM and exits when they have ended or after 15 seconds. TERM and INT take the same path; left to their default, they ended the app at once with its GitHub session open ([github.md](github.md)).
**Over:** waiting for every VM.
**Because:** a stop that hangs would keep the app open. The VM host ends with the app, and every VM with it; the next start sweeps what is left. The app answers a quit event with a cancel, stops, then quits itself: AppKit waits for a later answer in a mode where the stop cannot run. Measured: the app was gone 0.2 s after a quit event. A log out, restart or shutdown is not answered with a cancel: the quit event's reason names it, and the app ends at once. The session ending takes the VM host and its VMs with it, and the next start sweeps. Only a person's quit waits.

### An install ends the app with TERM
**Chose:** an install or update stops the running app with TERM, not a quit event such as `osascript`'s quit.
**Over:** closing the menu when a quit event comes, or handling the event while the menu is open.
**Because:** while the menu is open, AppKit hands the app no Apple event, not even to a handler the app installs. The quit is handled only when the menu closes. TERM comes through the main queue, which runs while the menu is open, and takes Quit's path. On 21 Dec a quit event waited 13 minutes with the main thread in the menu's tracking. Not known: whether the menu was open that long or its tracking was stuck.
**Measured:** with a probe app, not Catflap, which reads the keychain at start. Its status menu opened itself. A quit event went unanswered for 12 s, with or without its own handler for it, and was handled 0.01 s after the menu closed. TERM ended it 0.2 s after it was sent, with the menu still open.

### A lost VM host relaunches the app
**Chose:** when the dispatcher ends because the VM host was lost, the app starts a fresh copy of itself and exits. Its exit ends the old host and every VM on it; the dispatcher has already ended their jobs as failed. The new copy runs the isolation check. If the host is lost again within 10 minutes of a relaunch, that copy does not relaunch: it shows Blocked with `FAIL host   lost` and starts no scheduler. Check Isolation then starts a fresh copy. Quit during a loss does not relaunch; a fresh copy that opened anyway is told to quit. If the fresh copy cannot be opened, the app stays up in Blocked with the same row; the host's own dead-man then ends its VMs at their deadlines.
**Over:** staying up with no host, or a relaunch with no bound.
**Because:** the app cannot end a lost host ([isolation.md](isolation.md)). The new copy learns of the relaunch from a note in the container's temporary folder that holds only the time; it reads and deletes it at launch. Measured: macOS drops the arguments of an app a sandboxed app opens. The new copy waits up to 30 seconds for the old one's run lock.
