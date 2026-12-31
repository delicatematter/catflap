# Distribution

Code: `scripts/`, `.github/release.sh`, `.github/version.sh`, `.github/workflows/release.yml`. How to cut a release: [release.md](../release.md).

### One Catflap.app on GitHub releases, signed ad hoc
**Chose:** one `Catflap.app` as `Catflap.zip` on the repo's GitHub releases, signed ad hoc, with the relay and the VM host's XPC service inside the bundle. `.github/release.sh` builds and zips it.
**Over:** a Developer ID signature and notarization.
**Because:** the project has no Apple developer account, which costs about $100 a year. An ad hoc signature needs no secret, so CI can make it.

### CI cuts a release each day
**Chose:** `release.yml` releases main's newest commit each day, if `ci.yml` passed on it and it is not released yet. Nobody writes a version: `VERSION` holds `X.Y.0`, and the commits since are counted.
**Over:** a script that a person runs on a Mac with a version they pick.
**Because:** a build in a fresh guest holds nothing of anyone's machine, and GitHub can sign where it came from. A merged fix reaches people within a day. Only the newest commit counts, so the workflow, the scripts and GitHub's record of the build are always of the commit that is released.
**Given up:** while main's newest commit is red, nothing is released, not even an older green one.
**Watch for:** the schedule publishes nothing while the repository is private. Making it public starts the releases.

### The build has no token that can write
**Chose:** one job builds in a macOS guest with read-only permissions, and hands over the files and their SHA-256. Only the `release` job can write. It runs nothing from the repo, installs nothing, refuses other files, and runs in the `release` environment, which only main can use. It takes the tag and the commit from `plan`, not from the build.
**Over:** one job that builds and publishes.
**Because:** the build runs what it downloads. With a token, one bad download could publish anything. The publishing steps stand in `release.yml` itself, and `release-test.sh` runs them from there. `check-runs-on.sh` refuses any other job that can write.

### A release is a draft until its files are up
**Chose:** the workflow uploads the files to a draft, then publishes it. If an upload fails, it deletes the draft.
**Over:** publishing at once.
**Because:** immutable releases are on in this repo. After publishing, no file can change, so a mistake costs a new version. If publishing itself fails, the draft stays: the release may already be public, and deleting it would use up its tag.

### No release names the account that built it
**Chose:** `build.sh` strips the debug symbols, and `source.sh` stores root as every file's owner. `artifact-check.sh` stops a release if the zip, the initrd or the source archive still holds the account name in a path or as an owner.
**Over:** trusting the build flags alone.
**Because:** `release.sh pack` also runs on a developer's Mac, and in CI the check shows that no build path got in. Swift's debug symbols hold the build folder's path, and tar stores the owner. A new tool can bring either back, and a published file cannot be taken back.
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
**Chose:** `source.sh` writes `licenses/` from the source it downloads, and the result is committed. `build.sh` stops if `NOTICE.txt` does not match the pins and the minirootfs's package list. `.github/release.sh` stops if the texts changed. The relay's licenses come from its Go modules at each build. OpenSSL uses the relay's copy of the Apache text; `source.sh` checks that the terms are the same.
**Over:** a list kept by hand.
**Because:** a version bump would leave a hand-kept list wrong, and nobody would see it.
**Given up:** a Kata version that does not build the pinned kernel stops `source.sh`, and so a release, but not a plain build.

### The kernel comes out of Kata's release
**Chose:** the first build in a clone downloads Kata's release, about 680 MB, and keeps only the kernel, in `build/cache`. macOS cannot unpack zstd, so the build also compiles `zstd` from its source.
**Over:** the copy that Apple's `container` installs on a developer's Mac.
**Because:** CI's guest has no `container`, and one way for both means a release is built as a developer builds.
**Given up:** a slow first build in each clone. Kata publishes no smaller file with this kernel.

### A downloaded input is checked where a checksum exists
**Chose:** each input is checked before it is used, against a SHA-256 or SHA-512 where one exists, and a mismatch stops with one line.

| Input | Checked against | Updates |
|---|---|---|
| Alpine minirootfs, in `build.sh` | its SHA-256 in `inputs.sh` | by hand: version and SHA-256 |
| Linux kernel, in `build.sh` | its SHA-256 in `inputs.sh` | by hand: the five kernel values |
| Kata's release, which holds the kernel, in `build.sh` | the kernel's SHA-256, once unpacked | with the kernel |
| Go and `zstd`, in `build.sh` | their SHA-256 in `inputs.sh` | by hand: version and SHA-256 |
| Linux source, in `source.sh` | its SHA-256 in `inputs.sh` | with the kernel |
| Alpine packages' source, in `source.sh` | the SHA-512 in each package's recipe | with the minirootfs |
| Alpine recipes and Kata's source, in `source.sh` | HTTPS only; Kata's versions must match `inputs.sh` | with the minirootfs and the kernel |
| Apple's restore image and Command Line Tools, for a macOS base | HTTPS from Apple | by themselves: the newest at each base build |
| GitHub runner for macOS, in the bake | the SHA-256 in its release notes | by itself: the newest at each base build, and a base is at most about 30 days old |
| shellcheck, in CI | its SHA-256 per architecture in `ci.yml` | by hand: version and SHA-256 |
| `buildpack-deps:scm` in `release.yml` | its digest | by hand |
| `golang:1` and `buildpack-deps:scm` in `ci.yml`; `ghcr.io/actions/actions-runner:latest` by default | the registry's digests, by the puller | by tag |

**Over:** a pin with a SHA-256 for everything.
**Because:** a pin freezes what should update. GitHub stops sending jobs to a runner 63 days after a newer release, so the runner and its image follow the newest. The kernel already changes only by hand, and Kata publishes no checksum for it, so a pin costs one line per update. shellcheck's releases publish no checksum, and Debian's older shellcheck flagged a line the newest passes. The CI images run checks with read-only permissions and no secret. A setting may name an image by digest (`image@sha256:…`) to pin it.
The release runs its image by digest because a job there can write.
**Given up:** Go's security fixes reach the relay only when someone raises the pin. The runner's checksum comes from the same release as the file. It catches a swapped download, not a replaced release.
