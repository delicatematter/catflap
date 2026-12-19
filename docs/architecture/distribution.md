# Distribution

Code: `scripts/build.sh`, `scripts/release.sh`, `install.sh`.

### One Catflap.app on GitHub releases, signed ad hoc
**Chose:** one `Catflap.app` as `Catflap.zip` on the repo's GitHub releases, signed ad hoc, with the relay and the VM host's XPC service inside the bundle. `scripts/release.sh` builds and zips it. **Planned:** the first release, after a real job has run.
**Over:** a Developer ID signature and notarization.
**Because:** no Apple developer account.

### Installed by a script that downloads
**Chose:** `install.sh` downloads the zip with `gh release download`, or with `curl` when `gh` is not signed in. It unpacks and verifies the new app in a folder beside the target first. Then it quits a running Catflap, which stops its VMs, and moves the new app into `/Applications` if it can write there, else `~/Applications`, and opens it. If Catflap is still running after 60 seconds, or the new app is not whole, it exits with an error and the installed app stays.
**Over:** a browser download.
**Because:** a file fetched this way has no quarantine mark, so macOS does not stop the app. A browser download needs Open Anyway once.
**Measured:** a zip fetched by `curl` carried only `com.apple.provenance`, no `com.apple.quarantine`. `install.sh` put it in a temporary folder and opened it with no prompt; the app ran its isolation check and passed. Not measured: a fresh Mac account.
**Given up:** while the repo is private, only the `gh` form works.

### Menu bar only
**Chose:** a menu bar item and no Dock icon or main window ([menubar.md](menubar.md)).
**Over:** a windowed app.
**Because:** the app should stay minimal: one `.app` that starts from a download, can start at login, and lives in the menu bar.
