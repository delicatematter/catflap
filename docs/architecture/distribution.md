# Distribution

Code: `scripts/build.sh`, `scripts/release.sh`.

### One Catflap.app on GitHub releases, signed ad hoc
**Chose:** one `Catflap.app` as `Catflap.zip` on the repo's GitHub releases, signed ad hoc, with the relay and the VM host's XPC service inside the bundle. `scripts/release.sh` builds and zips it. **Planned:** the first release, after a real job has run.
**Over:** a Developer ID signature and notarization.
**Because:** no Apple developer account.

### Installed from the Releases page
**Chose:** download `Catflap.zip` from the repo's Releases page, move `Catflap.app` to Applications, open it. No install script.
**Over:** a script that downloads and installs (`curl | sh`).
**Because:** a pipe-to-shell install runs whatever the server sends, unseen, so it is not offered.
**Given up:** the app is not notarized, so macOS blocks a downloaded copy at first open. Open Anyway in System Settings, Privacy & Security allows it once.

### Menu bar only
**Chose:** a menu bar item and no Dock icon or main window ([menubar.md](menubar.md)).
**Over:** a windowed app.
**Because:** the app should stay minimal: one `.app` that starts from a download, can start at login, and lives in the menu bar.
