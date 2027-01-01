# macOS base

The one base every macOS job is cloned from. Code: `MacBase.swift`, `MacSources.swift`, `Sources/CatflapHost/Mac*.swift`, `guest/macos-bake.sh`, `guest/macos-job.sh`, `relay/bake/`. Its life, and a job's: [guests.md](guests.md).

Measured with macOS 27.3 on a development Mac. An install took 3 to 10 minutes, depending on what else ran.

| Step | Where | Took |
|---|---|---|
| Download, 26.0 GB | the app, streamed to the VM host | 5 min |
| Install | the VM host, no graphics device | 3 min |
| First start and bake | the VM host, a graphics device with no window; SSH from the app | 3 min |
| Clone check | the VM host, no graphics device | 15 s |
| Sealed base | | 29.6 GB on disk |

### One base, always the newest
**Chose:** at most one base. It is built from the newest `VirtualMac2,1` image in Apple's catalog whose major version is at most the Mac's. Catflap looks at start and once a day, sooner after a failure. A newer image is built into a new base first; the old base goes only once the new one passed its check. A changed bake or job script, or a base older than 30 days, builds it again from the kept restore image: GitHub sends no jobs to a runner 63 days after a newer release, and the base holds the runner.
**Over:** a version per workflow, or several bases.
**Because:** a runner does not pick its macOS version: it always gets the newest. A clone is an APFS copy-on-write file, so deleting the old base never touches a clone that runs.
The version the catalog gives the base's build is what the menu shows as `machine` ([menubar.md](menubar.md)). It is kept in memory by build, so a kept older base shows its own; a base no catalog read named since launch shows `macOS` alone.

### Off out of the box
**Chose:** Settings has a `macOS` section with two checkboxes, off by default. `macOS guests` builds the base once the isolation check has passed, and its seal starts the runner `<name>-macos`. Off, it stops a build and deletes the base and the restore image. `GPU runner`, off while `macOS guests` is off, adds `<name>-macos-gpu`.

### The app downloads, the VM host stores
**Chose:** the app reads Apple's catalog, the one Virtualization.framework reads, and streams the image through a pipe to the VM host. The host writes it in its container under a temporary name, and names it only once every byte is there.
**Over:** `VZMacOSRestoreImage.fetchLatestSupported` in the VM host, or a download into the app's container.
**Because:** the VM host has no network ([invariant 7](../../INVARIANTS.md)), and the app must not link Virtualization ([isolation.md](isolation.md)). A copy between the two containers would hold 26 GB twice.
The app asks for the image in ranges of 64 MiB, one at a time, so it holds at most one range. URLSession reads the network as fast as it comes and queues it for the delegate, which waits on the pipe. With one ask for the whole image, the app peaked at 10 GB in a base rebuild. A CDN that ignores the range fails the download.

### A failed base is tried again in minutes
**Chose:** a download that breaks goes on from its last byte, after 1 second at first and 10 minutes at most. Before it goes on, the app reads the catalog and the image's length again; if the build, the address or the length changed, it starts over. It also starts over after 20 tries in a row with no byte, about two hours. The VM host gets one stream and still counts every byte of it, and Apple's installer checks the whole image. Any other failure is tried again after 1 minute at first and an hour at most. Once a build began to install, three failures in a row make the next one wait a day. The base's row shows a failed build and its next try ([menubar.md](menubar.md)).
**Over:** one try a day; a partial image kept across starts of the app.
**Because:** a short break of the network cost a day without macOS jobs, and the 26 GB again. An install, a bake and a check take many minutes each time, and a base that fails its isolation check mostly fails it again.
**Given up:** an app that quits during the download starts it over.

### The restore image stays beside the base
**Chose:** the whole image of the base's build stays in the VM host's container. A build that fails after the install tries again with it; one whose install fails deletes it, so the next try downloads it again. A rebuild of the same build, for a changed bake script, job script or Xcode, installs from it and downloads nothing. A newer build's image replaces it when its download starts. The log line of a sealed base gives the size of both.
**Over:** deleting the image once the base is sealed.
**Because:** every change to the guest scripts rebuilds the base. Kept, the image takes 26 GB of disk. Deleted, each rebuild downloads 26 GB again, 5 minutes as measured. So the disk is spent to save the download.

### A graphics device only for the first start and the GPU runner
**Chose:** the install has no graphics device. The first start has one, with no view or window, and Apple's guest setup makes the guest user `runner`. Only a GPU runner's clone has one too.
**Because:** measured: with no graphics device the guest boots, but the guest setup never runs, so no user and no Remote Login exist. With one and no window it runs, and no window opens on the Mac.

### The bake runs over SSH, through the relay
**Chose:** the guest setup turns on Remote Login. The first start's relay gets a stream as descriptor 4. It answers the guest's DHCP with `192.168.127.2`, and joins the stream to the guest's port 22 once it accepts. The app runs `/usr/bin/ssh` with `ProxyCommand=-` on its end of the stream, so ssh opens no socket. The password is random per base and lives in memory: the VM host passes it to the guest setup, ssh gets it from `catflap` as its `SSH_ASKPASS`, and `sudo` in the guest through `LC_CATFLAP`, so no argument list holds it. Every forward is off. The script runs as root through `sudo`.
**Over:** writing a LaunchDaemon into the guest's disk from the Mac; typing into the graphics device; a NAT network for the bake.
**Because:** the least new code that keeps the limits: about 100 lines in the relay, one ssh process, no dependency. The Mac would have to mount and write inside a disk, and the spike measured that files it writes are owned by the Mac's user, which launchd refuses for a daemon. Virtualization.framework sends keys only through a view. A NAT network reaches the Mac and the local network. The relay still refuses the Mac and the local network for everything the guest dials. A job's relay gets no stream and serves no DHCP, and the bake turns Remote Login off. Measured on a real guest: DHCP, SSH, `sudo`, the internet through the relay, and the console all worked; the guest stopped by itself.
**Revisit if:** Apple's guest setup can run a script.

### What the bake adds
**Chose:** the Command Line Tools, the newest GitHub runner for macOS arm64 in `~runner/actions-runner`, `catflap-runner`, the LaunchDaemon `catflap-job` from the job script the app passes, the LaunchAgent `catflap-session`, a fixed address, and Remote Login off. `catflap-job` runs at each boot: it reads the config disk, runs its script as `runner`, prints the exit line on `/dev/cu.virtio`, the console, and shuts the guest down. It silences the console first: macOS prints shutdown lines, and an exit line with output after it does not count.
**Over:** Xcode.
**Because:** `softwareupdate` offers the Command Line Tools with no Apple Account, but only to root and only with Homebrew's flag file. A clone's relay serves no DHCP, so the address is set in the base, as a Linux guest sets its own.

### One base, two runners
**Chose:** the base logs nobody in. A job whose script starts with the line `#catflap-gpu` makes `catflap-job` set `autoLoginUser` and restart the login window, or end the job with 125 if `runner` is not logged in. The LaunchAgent `catflap-session` runs the job in that desktop session. Its output reaches the console through a pipe. Sleep, the screen saver and its password are off in the base.
**Because:** measured: a GPU job ends in under 40 s. In a slow boot the login window starts late and one restart misses it: 4 of 17 VMs. Apple's guest setup stored the password for that login in `/etc/kcpassword`, readable only by root. A second base would double 37 GB.

### Xcode is a copy of the Mac's
**Chose:** a checkbox `Xcode`, off by default, and disabled while `macOS guests` is off or the Mac has no `/Applications/Xcode.app`. On, the app checks the bundle, writes it as a tar archive to the VM host, and the first start gets that archive as a read-only disk. `catflap-job` is not involved: the bake script extracts it to `/Applications`, accepts the license and runs Xcode's first launch. The archive is deleted when the base is sealed. Turning `Xcode` on or off builds the base again at once, a newer Xcode at the next daily refresh.
Three checks each refuse the whole copy. The source is the one bundle path. The bundle must verify as Apple's `com.apple.dt.Xcode` with its seal intact, which fails if any file in it was added or changed. The archive's file list must equal the bundle's.
**Because:** Apple offers Xcode only behind an Apple Account sign-in, and the guest gets none. A job's guest never gets the disk.
- Measured with Xcode 27.3: the checks and the copy take 30 s, the bake 3½ min more, and the base grows 4.4 GB.
- `xcodebuild -version` and `xcodebuild build` work on both runners. `xcodebuild test` works only on `<name>-macos-gpu`: with nobody logged in, Xcode's test daemon `testmanagerd` cannot start.

### A new base is no job's until it passed its checks
**Chose:** the bake script's last step prints `catflap-exit 0`. Only then is the new base kept: its files and folder become read-only, as `unchecked-<build>`. A clone of it then boots with no graphics device and a config disk that runs `Runner.Listener --version` as `runner`. A second clone runs the isolation check's macOS probes ([check.md](check.md)). Only when both pass is it renamed to `base-<build>`, which jobs are cloned from. Anything else deletes it, and the old base stays, also one of the same build.
**Because:** a job never writes the base, a base whose LaunchDaemon fails is never used, and [invariant 6](../../INVARIANTS.md) holds for a base built after the start's check.
**Given up:** a build whose checks fail for want of the internet is built again. A clone is a `clonefile` of the disk and auxiliary storage with a fresh machine identifier, so two clones can run at once. Its files are unlinked once its VM runs.

### A build holds a macOS slot
**Chose:** the supervisor keeps one count of the Mac's two macOS slots, and the dispatcher takes and gives back its jobs' slots through it. A build takes one slot for its install, first start and checks, and waits for it ahead of any job. It checks for room on the disk first and holds no slot while it waits for room. A pause does not hold it. While it waits the base's row reads `Queued`. While it holds the slot a macOS job's wait line reads `waits: macOS base is being built`, or `low on disk` when that holds the job too: the owner can act on that one.
**Over:** a count in the dispatcher, or a slot per step.
**Because:** Virtualization.framework runs at most two macOS guests at once, and a rebuild runs beside the runners of the sealed base. Uncounted, the bake and a GPU job held both guests, and each third start failed at once with VZ error 6. A build can outlive a dispatcher that is stopped and started again, and a slot per step let a busy macOS set hold a build back between steps. Decided in review.
**Given up:** schedulers see a build's take one step late, so one offer taken then can wait out the start limit and end as `no free slot`.

### What the base bends
Invariants 8 to 11 allow each of these but the guest's model and its password.
- [Invariant 1](../../INVARIANTS.md): "no device beyond disk, network, console and entropy". The first start and a GPU runner's clone have a graphics device (invariant 8).
- [Invariant 1](../../INVARIANTS.md): the guest knows it runs on a Mac: its model is `VirtualMac2,1`.
- [Invariant 2](../../INVARIANTS.md): "the relay connects only to the public internet". The first start's relay connects to the guest's SSH port (invariant 10).
- The VM host holds the guest user's password while it starts the base. It is random per base and opens only that guest, so it is none of the owner's credentials ([invariant 7](../../INVARIANTS.md)).
- The base is kept until the next macOS (invariant 11), and its restore image with it. No job wrote either.
- The base stores the guest user's password for automatic login, which only a GPU runner's clone turns on. It opens nothing outside the guest.
