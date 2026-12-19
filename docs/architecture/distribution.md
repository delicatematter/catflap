# Distribution

**Planned.** Nothing here is built. Today `scripts/build.sh` makes `build/Catflap.app` on the builder's Mac.

### One Catflap.app on GitHub releases, signed ad hoc
**Chose:** one `Catflap.app` as a zip on the repo's GitHub releases, signed ad hoc, with the relay and the VM host's XPC service inside the bundle.
**Over:** a Developer ID signature and notarization.
**Because:** no Apple developer account.

### Installed by a script that downloads
**Chose:** a one-line install script that downloads with `curl` or `gh`.
**Over:** a browser download.
**Because:** a file fetched this way has no quarantine mark, so macOS does not stop the app. A browser download needs Open Anyway once.

### Menu bar only
**Chose:** a menu bar item and no Dock icon or main window. Start at login is a switch, off until turned on. A window for the last lines of a VM's console is optional.
**Over:** a windowed app.
**Because:** the app should stay minimal: one `.app` that starts from a download, can start at login, and lives in the menu bar.
