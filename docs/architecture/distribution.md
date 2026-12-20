# Distribution

Code: `scripts/build.sh`, `scripts/release.sh`, `scripts/release-test.sh`.

### One Catflap.app on GitHub releases, signed ad hoc
**Chose:** one `Catflap.app` as `Catflap.zip` on the repo's GitHub releases, signed ad hoc, with the relay and the VM host's XPC service inside the bundle. `scripts/release.sh` builds and zips it.
**Over:** a Developer ID signature and notarization.
**Because:** no Apple developer account.

### Cut by hand from a clean main
**Chose:** `scripts/release.sh 0.1.0` on a Mac, from a clean checkout of a commit on `origin/main`. It builds with that version in `Info.plist`, zips `Catflap.app`, and creates the release `v0.1.0` with `Catflap.zip`, its SHA-256 file and the commit subjects since the previous tag. It refuses a dirty tree or any other commit. `scripts/release-test.sh` tests those checks in CI.
**Over:** a CI release job.
**Because:** CI has no Mac runner that can build the app.

### Installed from the Releases page
**Chose:** download `Catflap.zip` from the repo's Releases page, move `Catflap.app` to Applications, open it. No install script.
**Over:** a script that downloads and installs (`curl | sh`).
**Because:** a pipe-to-shell install runs whatever the server sends, unseen, so it is not offered.
**Given up:** the app is not notarized, so macOS blocks a downloaded copy at first open. Open Anyway in System Settings, Privacy & Security allows it once.

### Menu bar only
**Chose:** a menu bar item and no Dock icon or main window ([menubar.md](menubar.md)).
**Over:** a windowed app.
**Because:** the app should stay minimal: one `.app` that starts from a download, can start at login, and lives in the menu bar.
