# Catflap

Mini Mac container orchestrator.

The project came from me being tired of waiting for my old and slow server to execute GitHub Actions. I figured I have a bunch of free cores and memory right on my desk: my Mac Studio. The only catch is, I don't want my Mac to be an extension of my server.

The aim is to isolate those workloads completely from the Mac itself and its local network. Think of them as cores and RAM floating in the air that we can hook into.

## How it keeps the Mac out

Each job gets a fresh Linux VM, and three layers sit between it and the Mac:

- **VM.** Its own kernel and a temporary disk. No shared folder, no Rosetta, no clipboard; only disk, network, console and entropy devices.
- **Relay.** The VM's only network card is a socket into a small relay (`relay/`). The relay opens each outbound connection itself and refuses any address that is not the public internet: the Mac's own addresses, loopback, private ranges, CGNAT, link-local, multicast. To reach something on the Mac or the local network, a job has to go out and come back in like any outside client.
- **App Sandbox.** The tool runs in it with three entitlements: sandbox, virtualization and outgoing network. The relay inherits it; a second Seatbelt profile cannot be applied inside the App Sandbox. This is there in case our own code has a bug.

Nothing a job writes outlives it. See [docs/architecture/isolation.md](docs/architecture/isolation.md) for what this covers and what it does not, and [docs/architecture/engine.md](docs/architecture/engine.md) for how the VM is built.

What always holds is in [INVARIANTS.md](INVARIANTS.md); the architecture notes are in [docs/](docs/architecture/README.md).

Right now this is the headless core: a command line tool over the `CatflapCore` library. The menu bar app and GitHub runners come next; the plan is one `Catflap.app` from the GitHub releases, with the relay inside it.

## Build

Needs macOS 26 or later on Apple silicon, Xcode, Go, and Apple's `container` tool for its Linux kernel (`brew install container`, then `container system kernel set --recommended`).

```sh
scripts/build.sh
```

This builds `build/Catflap.app`, signs it ad hoc, and puts the kernel and a small Alpine initrd inside it.

## Run

```sh
build/Catflap.app/Contents/MacOS/catflap check
build/Catflap.app/Contents/MacOS/catflap run --image rust:1-slim --cpus 4 --memory 4 --disk 8 --timeout 900 -- cargo --version
```

`check` boots a probe VM and tries to reach the Mac's own addresses on every port it listens on, the gateway, and a few other local targets. It passes only if all of them are refused, at least one listener of the Mac was probed, and two public hosts connect.

`run` runs one command in a fresh VM made from an OCI image and exits with its exit code. Memory and disk are in GiB, the timeout in seconds; when it runs out the VM is destroyed. Ctrl-C, SIGTERM and SIGHUP end a run the same way. `--env NAME` passes a variable from the caller's environment. The first run of an image first builds its base disk in a prep VM, with a limit of 15 minutes; later runs within 24 hours start at once.

## Tests

```sh
(cd relay && go test ./...)
swift test
```
