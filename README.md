<img src="design/icon.png" width="128" alt="Catflap icon">

# Catflap

Mac GitHub Actions runner.

The project came from me being tired of waiting for my old and slow server to execute GitHub Actions. I figured I have a bunch of free cores and memory right on my desk: my Mac Studio. The only catch is, I don't want my Mac to be an extension of my server.

The aim is to isolate those workloads completely from the Mac itself and its local network. Think of them as cores and RAM floating in the air that we can hook into.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/menu-dark.png">
  <img src="docs/menu-light.png" width="420" alt="Catflap's menu: three running jobs, one in a macOS VM and two in Linux VMs, each with its repository, task, CPU and memory. Below them the totals, recent jobs, and Check Isolation: Passed.">
</picture>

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

The details, and what is not covered: [docs/architecture/isolation.md](docs/architecture/isolation.md).

## Guests

### Life of a Linux guest

```mermaid
flowchart TB
  subgraph once["once per image"]
    direction LR
    image["OCI image"] --> prep["prep VM"] --> base["base disk"]
  end
  subgraph perjob["per job"]
    direction LR
    scratch["scratch disk"] --> boot --> run["job"] --> del["delete"]
  end
  once -->|read-only| perjob
```

- A Linux job boots a read-only base disk, kept up to a day, and a fresh scratch disk.

### Life of a macOS guest

```mermaid
flowchart TB
  subgraph once["once per macOS version"]
    direction LR
    image["restore image"] --> install --> first["first start"] --> bake --> check["clone check"] --> base["sealed base"]
  end
  subgraph perjob["per job"]
    direction LR
    clone --> boot --> run["job"] --> del["delete"]
  end
  once -->|clonefile| perjob
```

- A macOS job boots a clone of a base built from Apple's newest macOS, with the Command Line Tools and no Xcode.
- At most two macOS guests run at once.

### Inside the macOS guest

```mermaid
flowchart LR
  subgraph guest["macOS guest"]
    config["config disk"] -->|reads| job["catflap-job"]
    job -->|as runner| runner["catflap-runner"]
    job -.->|GPU runner| session["catflap-session"]
    session -.->|as runner| runner
    runner --> actions["GitHub runner"]
    job -->|exit line| console
    actions --> nic["net card"]
  end
  console --> app["catflap"]
  nic --> relay["catflap-relay"]
```

- `catflap-job` runs the job as the user `runner`, prints its exit code on the console and shuts the guest down.
- On the GPU runner, `runner` is logged in and the job runs in its desktop session.

How the two compare: [docs/architecture/guests.md](docs/architecture/guests.md).

## Risks

- A job reaches the internet, so it can send out anything it can read: its code, the secrets it is given, its logs.
- A job reaches the Mac's services that the internet can reach, through the router's public address, like a port forward to the Mac.
- If a VPN carries all of the Mac's traffic, a job goes out through it too, and reaches what the VPN's address reaches on the internet.

## Install

- Needs macOS 26 or later on Apple silicon. macOS guests need macOS 27.
- Works with a GitHub organization, not a personal account. For a public repository, read [docs/github.md](docs/github.md#5-take-jobs-from-a-public-repository) first.
- Download `Catflap.zip` from Releases, move `Catflap.app` to Applications, open it.
- macOS blocks the first open because the app is not notarized: System Settings, Privacy & Security, Open Anyway.
- In Settings, fill in Org, `Name` (this Mac's own name; each Mac needs its own) and a fine-grained token with "Self-hosted runners: Read and write" ([docs/github.md](docs/github.md)).
- In a workflow: `runs-on: catflap-linux` for any Mac, or the `Name` for this one.
- For macOS, turn on `macOS guests` in Settings. Once its base is built: `runs-on: catflap-macos`. With `GPU runner` on too: `runs-on: catflap-macos-gpu`.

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
