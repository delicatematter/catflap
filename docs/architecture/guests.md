# Guests

A job runs in a Linux guest or a macOS guest. Code: `Supervisor.swift`, `Sources/CatflapHost/`, `guest/`.

## Life of a Linux guest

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

- A prep VM pulls the image through the relay and writes its base disk ([engine.md](engine.md)).
- A base is kept for at most 24 hours ([storage.md](storage.md)).
- A job boots the base read-only, a fresh scratch disk and a config disk.
- The scratch disk is gone when the VM stops.

## Life of a macOS guest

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

- The base is Apple's newest restore image, the Command Line Tools and the GitHub runner. No Xcode ([macos.md](macos.md)).
- A newer macOS gets a new base. The old one goes once the new one passed its check.
- A job boots an APFS clone of the base with a fresh machine identifier.
- The clone is deleted when the VM stops.
- At most two macOS guests run at once, counted apart from Linux guests.

## Inside the macOS guest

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

- `catflap-job` is a LaunchDaemon. It reads the config disk at boot and runs its script as the user `runner`.
- The script starts `catflap-runner`, which hands the one-job config in `CATFLAP_OFFER` to GitHub's runner.
- On the GPU runner, `catflap-job` logs `runner` in, or ends the job with 125. The LaunchAgent `catflap-session` runs the script in that desktop session.
- `catflap-job` prints `catflap-exit N` on the console and shuts the guest down.

## Runners

| Runner | Labels by default | Guest | Needs |
|---|---|---|---|
| `<name>` | `catflap-linux` | Linux | |
| `<name>-macos` | `catflap-macos` | macOS, no graphics device | `macOS guests` on and a base that passed its checks |
| `<name>-macos-gpu` | `catflap-macos-gpu` | macOS, a graphics device, `runner` logged in | `GPU runner` on as well |

`<name>` is this Mac's own name on GitHub, from Settings. `runs-on` with the name reaches this Mac; with a label, any Mac that accepts it ([github.md](github.md)).

## Security compared with a Linux guest

| Property | Linux guest | macOS guest | Compared |
|---|---|---|---|
| Hypervisor | Virtualization.framework, in Apple's VM process | Virtualization.framework, in Apple's VM process | same |
| Network path | One network card, on its own relay | One network card, on its own relay | same |
| Filesystem access | No shared folder | No shared folder | same |
| Graphics device | None | None, except on the GPU runner, with no window | different |
| Platform parts | None | A hardware model, auxiliary storage and a machine identifier | different |
| What the guest knows about its host | A generic virtual machine | Its model is `VirtualMac2,1`, so it runs on a Mac | different |
| Keychain | No path to the Mac's keychain | No path to the Mac's keychain | same |
| The disk a job writes | A fresh scratch disk over the read-only base | An APFS clone of the read-only base | different |
| A job's cache | None: the scratch disk goes with the VM | None: the clone goes with the VM | same |
| Image source | Any OCI image the settings name, pulled by a prep VM | Apple's newest restore image, downloaded by the app | different |
| Files from the Mac | None | With `Xcode` on, a copy of the Mac's Xcode bundle, only while the base is built | different |
| What is kept between jobs | Up to 8 base disks, each at most 24 hours old | One base until a newer macOS; it stores the guest user's password for automatic login | different |
| Guests at once | Up to the VM limit in Settings | At most 2, apart from Linux guests | different |
