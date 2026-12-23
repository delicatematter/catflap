# Distribution

Code: `scripts/build.sh`, `scripts/release.sh`, `scripts/release-test.sh`.

### One Catflap.app on GitHub releases, signed ad hoc
**Chose:** one `Catflap.app` as `Catflap.zip` on the repo's GitHub releases, signed ad hoc, with the relay and the VM host's XPC service inside the bundle. `scripts/release.sh` builds and zips it.
**Over:** a Developer ID signature and notarization.
**Because:** the project has no Apple developer account, which costs about $100 a year. Releases are built and signed ad hoc on the maintainer's Mac.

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

### Every downloaded input is checked before use
**Chose:** each input is checked against a SHA-256 before it is used, and a mismatch stops with one line.

| Input | Checked against | Updates |
|---|---|---|
| Alpine minirootfs, in `build.sh` | its SHA-256 in `build.sh` | by hand: version and SHA-256 |
| Linux kernel, in `build.sh` | its SHA-256 in `build.sh` | by hand, after a `container` update brings a new kernel |
| GitHub runner for macOS, in the bake | the SHA-256 in its release notes | by itself: always the newest |
| shellcheck, in CI | its SHA-256 per architecture in `ci.yml` | by hand: version and SHA-256 |
| `golang:1` and `buildpack-deps:scm` in CI; `ghcr.io/actions/actions-runner:latest` by default | the registry's digests, by the puller | by tag |

**Over:** a pin with a SHA-256 for everything.
**Because:** a pin freezes what should update. GitHub stops sending jobs to a runner 63 days after a newer release, so the runner and its image follow the newest. The kernel already changes only by hand, and Kata publishes no checksum for it, so a pin costs one line per update. shellcheck's releases publish no checksum, and Debian's older shellcheck flagged a line the newest passes. The CI images run checks with read-only permissions and no secret. A setting may name an image by digest (`image@sha256:…`) to pin it.
**Given up:** the runner's checksum comes from the same release as the file. It catches a swapped download, not a replaced release.
