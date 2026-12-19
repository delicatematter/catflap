# Menu bar app

Code: `Sources/CatflapMenu/`, `MenuBar.swift`, `MenuModel.swift`, `LogBook.swift`. The approved mockup and glyphs are in `design/`.


### One executable, two faces
**Chose:** `catflap` with no arguments, or with only the `-psn_` argument Finder may add, is the menu bar app: `LSUIElement`, no Dock icon, no main window. Any other argument goes to the tool, so `--help` prints usage. A second copy of the app exits at launch.
**Over:** a second app or a helper for the menu.
**Because:** one bundle, one signature, one sandbox container. Finder and login start it with no arguments. Decided while building.

### The app runs what `serve` runs
**Chose:** `MenuBar` runs the isolation check, and only after a pass makes a `Dispatcher` with the settings' schedulers. While the first check runs the state is Checking. A failed check is Blocked, and the menu shows its failing lines as `catflap check` prints them. A check from the menu that fails stops every VM.
**Over:** starting the schedulers beside the check.
**Because:** [invariant 6](../../INVARIANTS.md). Without a dispatcher no scheduler can be asked for a job. Decided while building.

### The menu draws a model
**Chose:** `MenuModel` is built from the dispatcher's state stream, the check's result, the settings and the login switch. It holds only words and numbers. Tests check it; the views draw it.
**Over:** views that read the dispatcher.
**Because:** tests run against the fake engine and scheduler, with no window server. Decided while building.

### CPU and memory are what a VM was given
**Chose:** a row shows the cores and GB a VM was given. Totals show what is given of the caps (`maxVMs` times a VM's size), with a meter. A row has no meter.
**Over:** the mockup's use figures.
**Because:** Virtualization.framework reports no use per VM ([scheduler.md](scheduler.md)). `MenuModel.Amount` has a text and an optional fraction, so a measured number can replace it. What to show is still open.

### Values are drawn, actions are menu items
**Chose:** the header, VM rows, totals, recent jobs, check lines, Check Isolation and Start at Login are custom views. Pause, Logs, Settings and Quit are standard items.
**Over:** all standard items.
**Because:** a standard item cannot hold columns, a Stop button that shows on hover, or a word flush with the key equivalents. Decided while building.

### Glyphs are drawn from the SVG shapes
**Chose:** `Glyph` draws the shapes of `design/glyph-*.svg` with Core Graphics. Idle and running are template images. Blocked is not a template: its flap takes the menu bar's text color and its dot stays red.
**Over:** loading the SVG files.
**Because:** `NSImage` renders the SVG masks blurred. Measured: the drawn glyphs differ from a resvg render of the SVGs only in edge antialiasing. Decided while building.

### Pause stops asking, not running
**Chose:** while paused, the dispatcher asks no scheduler for an offer and drops an ask in flight. Running VMs go on to their end.
**Over:** stopping VMs on pause.
**Because:** a pause should not throw away work. Decided while building (issue 8).

### Saving settings restarts changed schedulers, not the VMs
**Chose:** if the schedulers changed, `Dispatcher.apply` stops the old ones, builds the new base if needed, and starts the new ones. If only the caps changed, the schedulers go on and new VMs get the new caps. A running VM keeps what it was given, and its ending goes to the scheduler that offered it.
**Over:** restarting the app.
**Given up:** when the schedulers restart, an old GitHub scheduler's session closes. A VM whose job did start ends when its runner exits. Planned: measure what GitHub does with a job that had not yet been seen to start.

### Settings live in the container
**Chose:** the same JSON `serve` reads, at `Application Support/Catflap/settings.json` in the app's container. The window edits the GitHub schedulers and the caps; the image, setup script and command stay as the file has them. With no file, the app runs the Actions runner image with no scheduler, and builds no base.
**Over:** a second format or `UserDefaults`.
**Because:** one format, one validation. Decided while building.

### The token is typed once and never shown
**Chose:** the Settings window sends the token to `GitHubCredential`, the code `catflap credential set github` uses. It shows only Set or Not set, read without the secret. A typed value that is not a token stays in the field and the stored one stays. The keychain item is replaced in place. The typed text goes when the window closes.
**Because:** reading the secret could ask for keychain approval, and nothing needs it shown.

### Logs are the last lines in memory
**Chose:** `LogBook` keeps the last 500 lines of the last 20 VMs, lines cut at 1000 bytes, through the terminal filter, without bidi and zero-width characters. An ended VM's log goes before a running one's. Catflap's own lines are one more entry, Catflap, with the same bounds. Nothing is written to a file or the system log.
**Because:** [invariant 4](../../INVARIANTS.md).

### Start at Login is `SMAppService.mainApp`
**Chose:** the switch registers the app as a login item. It is off until turned on. A failed change shows Failed beside it; a login item waiting in System Settings shows Approve.
**Measured:** an ad hoc signed, sandboxed copy of the app, run from a temporary folder, turned it on (`enabled`) and off (`notRegistered`) with no prompt. Not measured: that it starts after a logout and login.

### Quit waits at most 15 seconds
**Chose:** Quit stops every VM and exits when they have ended or after 15 seconds.
**Over:** waiting for every VM.
**Because:** a stop that hangs would keep the app open. The VM host ends with the app, and every VM with it; the next start sweeps what is left. The app answers a quit event with a cancel, stops, then quits itself: AppKit waits for a later answer in a mode where the stop cannot run. Measured: the app was gone 0.2 s after a quit event. A log out, restart or shutdown is not answered with a cancel: the quit event's reason names it, and the app ends at once. The session ending takes the VM host and its VMs with it, and the next start sweeps. Only a person's quit waits.

### A lost VM host relaunches the app
**Chose:** when the dispatcher ends because the VM host was lost, the app starts a fresh copy of itself and exits. Its exit ends the old host and every VM on it; the dispatcher has already ended their jobs as failed. The new copy runs the isolation check. If the host is lost again within 10 minutes of a relaunch, that copy does not relaunch: it shows Blocked with `FAIL host   lost` and starts no scheduler. Check Isolation then starts a fresh copy. Quit during a loss does not relaunch; a fresh copy that opened anyway is told to quit. If the fresh copy cannot be opened, the app stays up in Blocked with the same row; the host's own dead-man then ends its VMs at their deadlines. Of two copies started at the same moment, the one that launched first stays, and at the same moment the one with the lower process id.
**Over:** staying up with no host, or a relaunch with no bound.
**Because:** the app cannot end a lost host ([isolation.md](isolation.md)). The new copy learns of the relaunch from a note in the container's temporary folder that holds only the time; it reads and deletes it at launch. Measured: macOS drops the arguments of an app a sandboxed app opens. The new copy waits up to 30 seconds for the old one to exit. Decided while building (issue 8).
