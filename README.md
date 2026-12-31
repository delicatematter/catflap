<img src="design/icon.png" width="128" alt="Catflap icon">

# Catflap

Mac GitHub Actions runner.

The project came from me being tired of waiting for my old and slow server to execute GitHub Actions. I figured I have a bunch of free cores and memory right on my desk: my Mac Studio. The only catch is, I don't want my Mac to be an extension of my server.

The aim is to isolate those workloads completely from the Mac itself and its local network. Think of them as cores and RAM floating in the air that we can hook into.

<img src="docs/menu.png" alt="Catflap's menu in dark and in light: three running jobs, one in a macOS VM and two in Linux VMs, each with its repository, task, CPU and memory. Below them the totals, recent jobs, and Check Isolation: Passed.">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/architecture-dark.svg">
  <img src="docs/architecture-light.svg" alt="Architecture: Catflap.app on the Mac, with catflap, the VM host, the base store and one relay per VM. A Linux VM and a macOS VM each run one job. The relay reaches only the internet. Red edges mark what is blocked: from each guest the Mac's files, keychain, clipboard, USB, audio and camera; from the relay the Mac's services, the local network, VPN routes, other guests and IPv6; from the VM host the network.">
</picture>

- Each job runs in its own VM: Linux, or macOS when turned on. The VM and its disk are deleted when the job ends.
- A VM gets its disks, one network card, a console and entropy. A macOS VM on the GPU runner also gets a graphics device. No shared folders, no USB, no clipboard, no audio, no camera.
- All VM traffic goes through a relay. It refuses the Mac, the local network, VPN routes, other guests and IPv6. Only the public internet is reachable.
- The process that runs VMs has no network access. The process that talks to GitHub runs no VMs. Both run under the App Sandbox.
- The GitHub token stays in the login keychain. A VM gets only a one-job runner config.
- `catflap check` boots a probe VM at start and tests its network, its devices and its read-only disks. When a macOS base exists, it tests the network from a clone of it too. If it fails, no job runs.

How it works, and what it does not protect against: [docs/architecture/isolation.md](docs/architecture/isolation.md). What each VM is made of: [docs/architecture/guests.md](docs/architecture/guests.md).

## Install

You need a Mac with Apple silicon and macOS 26 or later, and a GitHub organization. A personal account does not work.

1. Download `Catflap.zip` from [Releases](https://github.com/delicatematter/catflap/releases/latest), unzip it, and move `Catflap.app` to Applications.
2. Open it. macOS blocks the first try, because the app is not notarized. In System Settings, Privacy & Security, click **Open Anyway**.
3. [Make a GitHub token](docs/github.md#1-make-a-token-on-github).
4. In Catflap's Settings, fill in your organization, a name for this Mac and the token. Save.
5. In a workflow, write `runs-on: catflap-linux`.

**macOS jobs** need macOS 27. Turn on `macOS guests` in Settings and wait for the base to build. Then use `runs-on: catflap-macos`, or `catflap-macos-gpu` with `GPU runner` on.

**Public repositories** need [a few more settings](docs/github.md#5-take-jobs-from-a-public-repository) first.

## Build from source

You need:

- macOS 26 or later on Apple silicon.
- Xcode 27 or later, for its Swift toolchain and the macOS 27 SDK.
- Go, for the relay.
- Apple's [`container`](https://github.com/apple/container) tool and its recommended kernel: `container system start`, then `container system kernel set --recommended`. The VM host ships that kernel. `scripts/build.sh` checks its SHA-256 and names the mismatch if `container` installs a newer one.

Then run `scripts/build.sh`. It downloads Alpine's minimal root file system once and writes `build/Catflap.app`, signed ad hoc.

## Contributing

Open an issue for a bug or an idea. Pull requests are open to collaborators only, because CI runs on the maintainer's own machines.

## Docs

[INVARIANTS.md](INVARIANTS.md), [docs/architecture/](docs/architecture/README.md), [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE). The app also ships a Linux kernel, Alpine packages and Go modules under their own licenses: [licenses/NOTICE.txt](licenses/NOTICE.txt) lists them, and their texts are in the app. The source of the kernel and the Alpine packages is `Catflap-source.tar`, next to `Catflap.zip` on each release.
