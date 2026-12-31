# Release

How a version of Catflap gets its number, and how a release is cut. Read it before you change `VERSION`. Why it works this way is in [distribution.md](architecture/distribution.md).

Nobody writes the full version anywhere. `VERSION` holds `X.Y.0`, and CI counts the commits on main since that value last changed.

## Cutting a release

`release.yml` cuts a release each day at about 07:00 UTC. Its schedule says 23:43, because GitHub starts our daily schedules 5 to 8 hours late. You can also run it by hand on main: that is a dry run unless you turn `dry_run` off. It has four jobs:

1. **plan** takes the newest commit on main. It stops if there is no commit since the last `v` tag, or if `ci.yml` has not passed on that commit.
2. **pack** builds the app in a macOS guest, with no token that can write. It stops if `licenses/` is out of date or a file holds the name of the account that built it.
3. **attest** has GitHub sign the SHA-256 of each file.
4. **release** refuses files with another SHA-256 than pack gave. It uploads them to a draft of `v<version>`, then publishes it. The notes are the titles of the pull requests merged since the last release. Publishing makes the tag, and after that nothing in the release can change.

A dry run runs all four jobs, but signs and publishes nothing. While the repository is private, only a dry run goes past plan. Once it is public, the next schedule publishes.

If the last call fails, publish the draft by hand on the Releases page.

To build the same files on your Mac, run `.github/release.sh pack <folder>`. The first build downloads about 750 MB, most of it Kata's release, which holds the kernel.

## The files

| File | What it is |
|---|---|
| `Catflap.zip` | `Catflap.app` |
| `Catflap.zip.sha256` | its SHA-256 |
| `Catflap-source.tar` | the source of the Linux kernel and the Alpine packages in the app |

No file has the version in its name, so `releases/latest/download/<name>` is always the newest.

## Check a download

You need the `gh` command, signed in to GitHub. For the release `v0.5.0`:

```sh
gh release verify v0.5.0 -R delicatematter/catflap
gh release verify-asset v0.5.0 Catflap.zip -R delicatematter/catflap
```

The first checks GitHub's signature on the release: its tag, its commit and its files. The second checks that your file is one of them.

To check that `release.yml` built the file, and from which commit:

```sh
gh attestation verify Catflap.zip -R delicatematter/catflap \
  --signer-workflow delicatematter/catflap/.github/workflows/release.yml
```

Releases up to 0.4 were built by hand and have no such record.

These checks catch a file that was changed after the release, or that came from somewhere else. They do not protect you from GitHub itself: it holds the code, runs the workflow and makes the signatures. If you do not trust it, build from source.

## The version

To start a new minor or major, change `VERSION` in the pull request that causes it. Nothing else is edited.

| In `VERSION` | Commit on main | Its version |
|---|---|---|
| changed to `0.5.0` | that commit | `0.5.0` |
| `0.5.0` | the next three | `0.5.1`, `0.5.2`, `0.5.3` |
| changed to `1.0.0` | that commit | `1.0.0` |

- The third number in `VERSION` is always 0. `.github/version.sh` counts, and refuses anything else.
- Release numbers can skip: a day's release takes the newest commit, not each one.
- A build with `scripts/build.sh` alone is `0.0.0`. `.github/release.sh pack` on a branch gives `X.Y.0+branch`.

Change the minor when a person can do something with Catflap that they could not do before. Do not change it for a fix or a wider existing feature. A maintainer decides when the major changes.
