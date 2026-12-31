# Distribution

Code: `scripts/build.sh`, `scripts/inputs.sh`, `scripts/notice.sh`, `scripts/source.sh`, `scripts/artifact-check.sh`, `scripts/release.sh`, `scripts/release-test.sh`.

### One Catflap.app on GitHub releases, signed ad hoc
**Chose:** one `Catflap.app` as `Catflap.zip` on the repo's GitHub releases, signed ad hoc, with the relay and the VM host's XPC service inside the bundle. `scripts/release.sh` builds and zips it.
**Over:** a Developer ID signature and notarization.
**Because:** the project has no Apple developer account, which costs about $100 a year. Releases are built and signed ad hoc on the maintainer's Mac.

### Cut by hand from a clean main
**Chose:** `scripts/release.sh 0.1.0` on a Mac, from a clean checkout of a commit on `origin/main`. It builds with that version in `Info.plist`, zips `Catflap.app`, and creates the release `v0.1.0` with `Catflap.zip`, its SHA-256 file, `Catflap-source.tar` and the commit subjects since the previous tag. It refuses a dirty tree or any other commit. `scripts/release-test.sh` tests those checks in CI.
**Over:** a CI release job.
**Because:** CI's token can only read, and publishing a release needs one that can write.

### A release can start as a draft
**Chose:** `scripts/release.sh --draft 0.1.0` uploads the files to a draft. Look at them, then publish with `gh release edit v0.1.0 --draft=false`.
**Over:** always publishing at once.
**Because:** immutable releases are on in this repo. After publishing, no file can change, so a mistake costs a new version.

### No release names the account that built it
**Chose:** `build.sh` strips the debug symbols, and `source.sh` stores root as every file's owner. `artifact-check.sh` stops a release if the zip, the initrd or the source archive still holds the account name in a path or as an owner.
**Over:** trusting the build flags alone.
**Because:** Swift's debug symbols hold the build folder's path, and tar stores the owner. A new tool can bring either back, and a published file cannot be taken back.
**Given up:** crash reports show no file and line for Catflap's own code.

### Installed from the Releases page
**Chose:** download `Catflap.zip` from the repo's Releases page, move `Catflap.app` to Applications, open it. No install script.
**Over:** a script that downloads and installs (`curl | sh`).
**Because:** a pipe-to-shell install runs whatever the server sends, unseen, so it is not offered.
**Given up:** the app is not notarized, so macOS blocks a downloaded copy at first open. Open Anyway in System Settings, Privacy & Security allows it once.

### Menu bar only
**Chose:** a menu bar item and no Dock icon or main window ([menubar.md](menubar.md)).
**Over:** a windowed app.
**Because:** the app should stay minimal: one `.app` that starts from a download, can start at login, and lives in the menu bar.

### Each release carries the source of its GPL parts
**Chose:** `Catflap-source.tar`, about 215 MB, next to `Catflap.zip` on every release: the source of the kernel and of every Alpine package. The license texts and `NOTICE.txt` are in the app.
**Over:** links to kernel.org, Kata and Alpine; or a written offer to send the source for three years.
**Because:** GPL-2.0 asks for the source from the same place as the binary. A link counts only if the other site agrees to keep the file, and none has. An offer binds the maintainer for years. All packages go in, not only the GPL ones, so nobody has to sort them.

### The license files follow the build's own inputs
**Chose:** `source.sh` writes `licenses/` from the source it downloads, and the result is committed. `build.sh` stops if `NOTICE.txt` does not match the pins and the minirootfs's package list. `release.sh` stops if the texts changed. The relay's licenses come from its Go modules at each build. OpenSSL uses the relay's copy of the Apache text; `source.sh` checks that the terms are the same.
**Over:** a list kept by hand.
**Because:** a version bump would leave a hand-kept list wrong, and nobody would see it.
**Given up:** a Kata version that does not build the pinned kernel stops `source.sh`, and so a release, but not a plain build. Kata's release is too big to download for each build.

### A downloaded input is checked where a checksum exists
**Chose:** each input is checked before it is used, against a SHA-256 or SHA-512 where one exists, and a mismatch stops with one line.

| Input | Checked against | Updates |
|---|---|---|
| Alpine minirootfs, in `build.sh` | its SHA-256 in `inputs.sh` | by hand: version and SHA-256 |
| Linux kernel, in `build.sh` | its SHA-256 in `inputs.sh` | by hand, after a `container` update brings a new kernel |
| Linux source, in `source.sh` | its SHA-256 in `inputs.sh` | with the kernel |
| Alpine packages' source, in `source.sh` | the SHA-512 in each package's recipe | with the minirootfs |
| Alpine recipes and Kata's source, in `source.sh` | HTTPS only; Kata's versions must match `inputs.sh` | with the minirootfs and the kernel |
| Apple's restore image and Command Line Tools, for a macOS base | HTTPS from Apple | by themselves: the newest at each base build |
| GitHub runner for macOS, in the bake | the SHA-256 in its release notes | by itself: the newest at each base build, and a base is at most about 30 days old |
| shellcheck, in CI | its SHA-256 per architecture in `ci.yml` | by hand: version and SHA-256 |
| `golang:1` and `buildpack-deps:scm` in CI; `ghcr.io/actions/actions-runner:latest` by default | the registry's digests, by the puller | by tag |

**Over:** a pin with a SHA-256 for everything.
**Because:** a pin freezes what should update. GitHub stops sending jobs to a runner 63 days after a newer release, so the runner and its image follow the newest. The kernel already changes only by hand, and Kata publishes no checksum for it, so a pin costs one line per update. shellcheck's releases publish no checksum, and Debian's older shellcheck flagged a line the newest passes. The CI images run checks with read-only permissions and no secret. A setting may name an image by digest (`image@sha256:…`) to pin it.
**Given up:** the runner's checksum comes from the same release as the file. It catches a swapped download, not a replaced release.
