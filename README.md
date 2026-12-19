# Catflap

Mini Mac container orchestrator.

The project came from me being tired of waiting for my old and slow server to execute GitHub Actions. I figured I have a bunch of free cores and memory right on my desk: my Mac Studio. The only catch is, I don't want my Mac to be an extension of my server.

The aim is to isolate those workloads completely from the Mac itself and its local network. Think of them as cores and RAM floating in the air that we can hook into.

## How it keeps the Mac out

Each job gets a fresh Linux VM, and three layers sit between it and the Mac:

- **VM.** Its own kernel and a temporary disk. No shared folder, no Rosetta, no clipboard; only disk, network, console and entropy devices.
- **Relay.** The VM's only network card is a socket into a small relay (`relay/`). The relay opens each outbound connection itself and refuses any address that is not the public internet: the Mac's own addresses, loopback, private ranges, CGNAT, link-local, multicast. To reach something on the Mac or the local network, a job has to go out and come back in like any outside client.
- **App Sandbox.** The tool runs in it with outgoing network, and the relay inherits it. VMs run in a separate VM host process, with the sandbox and virtualization only: no network and no credential. A second Seatbelt profile cannot be applied inside the App Sandbox. This is there in case our own code has a bug.

Nothing a job writes outlives it. See [docs/architecture/isolation.md](docs/architecture/isolation.md) for what this covers and what it does not, and [docs/architecture/engine.md](docs/architecture/engine.md) for how the VM is built.

What always holds is in [INVARIANTS.md](INVARIANTS.md); the architecture notes are in [docs/](docs/architecture/README.md).

Catflap is one `Catflap.app`: a menu bar app, and the same executable as a command line tool.

## Install

```sh
gh api repos/delicatematter/catflap/contents/install.sh -H 'Accept: application/vnd.github.raw' | sh
```

This downloads `Catflap.zip` from the latest GitHub release, puts `Catflap.app` in `/Applications` (or `~/Applications`), and opens it. Once the repo is public, `curl -fsSL https://raw.githubusercontent.com/delicatematter/catflap/main/install.sh | sh` does the same. No release exists yet.

## Start

Open `Catflap.app`. It lives in the menu bar: a closed flap when nothing runs, a cat and a count when VMs run, and a red dot when the isolation check has not passed. It runs the check, then the schedulers from Settings. Settings takes the GitHub address and name, the token, and the caps. Start at Login is a switch in the menu, off until you turn it on. Notifications, on by default, announces when a job starts and ends.

## Build

Needs macOS 26 or later on Apple silicon, Xcode, Go, and Apple's `container` tool for its Linux kernel (`brew install container`, then `container system kernel set --recommended`).

```sh
scripts/build.sh
```

This builds `build/Catflap.app`, signs it ad hoc, and puts the kernel and a small Alpine initrd inside it. `scripts/release.sh` also zips it as `build/Catflap.zip` for a release.

## Run

```sh
build/Catflap.app/Contents/MacOS/catflap check
build/Catflap.app/Contents/MacOS/catflap run --image rust:1-slim --cpus 4 --memory 4 --disk 8 --timeout 900 -- cargo --version
```

`check` boots a probe VM and tries to reach the Mac's own addresses on every port it listens on, the gateway, and a few other local targets. It passes only if all of them are refused, at least one listener of the Mac was probed, and two public hosts connect.

`run` runs one command in a fresh VM made from an OCI image and exits with its exit code. Memory and disk are in GiB, the timeout in seconds; when it runs out the VM is destroyed. The boot gets the same timeout. Ctrl-C, SIGTERM and SIGHUP end a run the same way. `--env NAME` passes a variable from the caller's environment. `--setup NAME` runs one of the app's setup scripts (`setup/NAME.sh`) once when the image's base disk is built: `actions-runner` readies the GitHub Actions runner image for Docker. The first run of an image first builds its base disk in a prep VM, with a limit of 15 minutes; later runs within 24 hours start at once.

`serve --config FILE` runs the isolation check, builds the base disk, then runs the schedulers its settings list until Ctrl-C, SIGTERM or SIGHUP, and then stops every VM. If the check fails, no scheduler starts. The sandbox reads only files in the app's container, so `--config -` reads the settings from stdin. Each line a VM prints starts with the VM's short id. The one scheduler kind is `github`: [docs/github.md](docs/github.md) shows how to set it up, with `catflap credential set github` for the token.

A settings file, with every key. All but `image` and `command` are optional; the values shown for those are the defaults. An unknown key is refused.

```json
{
  "image": "ghcr.io/actions/actions-runner:latest",
  "setup": "actions-runner",
  "command": ["/usr/local/bin/catflap-with-docker", "/home/runner/run.sh"],
  "cpus": 4,
  "memoryGiB": 8,
  "diskGiB": 32,
  "maxVMs": 1,
  "jobLimitMinutes": 30,
  "startLimitMinutes": 5,
  "schedulers": []
}
```

## Tests

```sh
(cd relay && go test ./...)
xcrun swift test
```
