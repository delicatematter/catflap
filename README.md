<img src="design/icon.png" width="128" alt="Catflap icon">

# Catflap

Mac GitHub Actions runner.

The project came from me being tired of waiting for my old and slow server to execute GitHub Actions. I figured I have a bunch of free cores and memory right on my desk: my Mac Studio. The only catch is, I don't want my Mac to be an extension of my server.

The aim is to isolate those workloads completely from the Mac itself and its local network. Think of them as cores and RAM floating in the air that we can hook into.

<img src="docs/screenshot.png" alt="Catflap's menu and its Settings. The menu: three running jobs, one in a macOS VM and two in Linux VMs, each with its repository, task, CPU and memory, then recent jobs and Check Isolation: Passed. Settings: the GitHub organization, the limits of a VM, the labels it accepts, and the isolation results.">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/architecture-dark.svg">
  <img src="docs/architecture-light.svg" alt="Architecture: Catflap.app on the Mac, with catflap, the VM host, the base store and one relay per VM. A Linux VM and a macOS VM each run one job. The relay reaches only the internet. Red edges mark what is blocked: from each guest the Mac's files, keychain, clipboard, USB, audio and camera; from the relay the Mac's services, the local network, VPN routes, other guests and IPv6; from the VM host the network.">
</picture>

- **One VM per job**, Linux or macOS, deleted when the job ends.
- **No way into the Mac:** no shared folders, clipboard, USB, audio or camera.
- **Internet only:** the Mac, the local network and other VMs are blocked.
- **Your GitHub token stays in the keychain.** Jobs never see it.
- **Checked at every start.** If the isolation test fails, no job runs.

More: [how the isolation works and what it does not cover](docs/architecture/isolation.md), [what each VM is made of](docs/architecture/guests.md).

## Install

You need a Mac with Apple silicon and macOS 26 or later, and a GitHub organization. A personal account does not work.

1. Download `Catflap.zip` from [Releases](https://github.com/delicatematter/catflap/releases/latest), unzip it, and move `Catflap.app` to Applications.
2. Open it. macOS blocks the first try, because the app is not notarized. In System Settings, Privacy & Security, click **Open Anyway**.
3. [Make a GitHub token](docs/github.md#1-make-a-token-on-github).
4. In Catflap's Settings, fill in your organization, a name for this Mac and the token. Save.
5. In a workflow, write `runs-on: catflap-linux`.

**macOS jobs** need macOS 27. Turn on `macOS guests` in Settings and wait for the base to build. Then use `runs-on: catflap-macos`, or `catflap-macos-gpu` with `GPU runner` on.

**Public repositories** need [a few more settings](docs/github.md#5-take-jobs-from-a-public-repository) first.

## Uninstall

macOS keeps an app's files when you delete the app, and the macOS base takes 30 GB or more.

1. In Settings, turn off `macOS guests`. This deletes the macOS base. Do it first: its files are read-only, so they are hard to delete by hand.
2. Remove the token: `/Applications/Catflap.app/Contents/MacOS/catflap credential remove github`.
3. Quit Catflap and move it to the Trash.
4. Delete the rest: `rm -rf ~/Library/Containers/com.delicatematter.catflap ~/Library/Containers/com.delicatematter.catflap.vmhost`

## Build from source

You need:

- macOS 26 or later on Apple silicon.
- Xcode 27 or later, for its Swift toolchain and the macOS 27 SDK.

Then run `scripts/build.sh`. It writes `build/Catflap.app`, signed ad hoc. The first run downloads about 750 MB.

## Contributing

Open an issue for a bug or an idea. Pull requests are open to collaborators only, because CI runs on the maintainer's own machines.

## Docs

[INVARIANTS.md](INVARIANTS.md), [docs/architecture/](docs/architecture/README.md), [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE). The app also ships a Linux kernel, Alpine packages and Go modules under their own licenses: [licenses/NOTICE.txt](licenses/NOTICE.txt) lists them, and their texts are in the app. The source of the kernel and the Alpine packages is `Catflap-source.tar`, next to `Catflap.zip` on each release.
