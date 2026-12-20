# Catflap

Mac GitHub Actions runner.

The project came from me being tired of waiting for my old and slow server to execute GitHub Actions. I figured I have a bunch of free cores and memory right on my desk: my Mac Studio. The only catch is, I don't want my Mac to be an extension of my server.

The aim is to isolate those workloads completely from the Mac itself and its local network. Think of them as cores and RAM floating in the air that we can hook into.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/architecture-dark.svg">
  <img src="docs/architecture-light.svg" alt="Architecture: GitHub and the Internet outside the Mac. In the Mac: login keychain, files and devices, the Mac and LAN, Catflap.app in the App Sandbox (catflap, catflap-vmhost, catflap-relay), and a Linux VM per job with job and its base, scratch and config disks.">
</picture>

- Each job runs in its own Linux VM. The VM and its disk are deleted when the job ends.
- A VM gets three disks, one network card and a console. No shared folders, no USB, no clipboard.
- All VM traffic goes through a relay that refuses the Mac, the local network and every private range. Only the public internet is reachable.
- The process that runs VMs has no network access. The process that talks to GitHub runs no VMs. Both run under the App Sandbox.
- The GitHub token stays in the login keychain. A VM gets only a one-job runner config.
- `catflap check` boots a probe VM and tests all of this at start. If it fails, no job runs.

The details, and what is not covered: [docs/architecture/isolation.md](docs/architecture/isolation.md).

## Risks

- A job reaches the internet, so it can send out anything it can read: its code, the secrets it is given, its logs.
- A job reaches the Mac's services that the internet can reach, through the router's public address, like a port forward to the Mac.

## Install

- Needs macOS 26 or later on Apple silicon.
- Download `Catflap.zip` from Releases, move `Catflap.app` to Applications, open it.
- macOS blocks the first open because the app is not notarized: System Settings, Privacy & Security, Open Anyway.
- In Settings, fill in Org, Runner and a fine-grained token with "Self-hosted runners: Read and write" ([docs/github.md](docs/github.md)).
- In a workflow: `runs-on: catflap`.

## Docs

[INVARIANTS.md](INVARIANTS.md), [docs/architecture/](docs/architecture/README.md).
