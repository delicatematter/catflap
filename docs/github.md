# Run GitHub Actions jobs on your Mac

Catflap takes jobs from your GitHub organization, through one runner scale set for each kind of guest. Each job gets a fresh VM, which is destroyed when the job ends. No VM runs while no job waits.

The commands below run `catflap`, the tool inside the app. With the app from Releases in Applications, it is `/Applications/Catflap.app/Contents/MacOS/catflap`. A build from source ([README](../README.md#build-from-source)) puts it at `build/Catflap.app/Contents/MacOS/catflap`.

## 1. Make a token on GitHub

Open your profile picture, then **Settings**, **Developer settings**, **Personal access tokens**, **Fine-grained tokens**, **Generate new token**.

- **Resource owner:** your organization.
- **Repository access:** Public repositories (read-only). Catflap needs no repository.
- **Permissions**, **Organization permissions:** **Self-hosted runners**: Read and write. Nothing else.

- **Expiration:** short, like 90 days. Then make a new one and store it the same way.

An organization may need to approve the token before it works. Copy it once it is shown.

GitHub has no smaller permission for this. Whoever holds the token can add runners to your organization, remove them, and change its runner groups. A runner added that way can take your jobs and see their secrets. If the token may have leaked, delete it at once, on the page where you made it. Then look for runners you do not know in your organization's **Settings**, **Actions**, **Runners**.

## 2. Store it in the keychain

```sh
/Applications/Catflap.app/Contents/MacOS/catflap credential set github
```

Paste the token and press Return; it is not shown. `catflap credential remove github` removes it. After an update of Catflap, macOS may ask once whether Catflap may use it: pick **Always Allow**.

## 3. Run Catflap

Write a settings file, here `github.json`. Put your organization's name in `organization`. `name` is this Mac's own name on GitHub. Give each Mac in the organization its own. `labels` is optional: the labels this Mac accepts besides its name, `catflap-linux` if left out.

```json
{
  "image": "ghcr.io/actions/actions-runner:latest",
  "setup": "actions-runner",
  "command": ["/usr/local/bin/catflap-with-docker", "/home/runner/run.sh"],
  "schedulers": [
    {"kind": "github", "options": {"organization": "ORG", "name": "my-mac"}}
  ],
  "labels": {"linux": ["catflap-linux", "docker"]}
}
```

```sh
/Applications/Catflap.app/Contents/MacOS/catflap serve --config - < github.json
```

It runs the isolation check, builds the runner image's base disk, and registers the scale set. Ctrl-C closes the session and stops every VM.

## 4. Use it in a workflow

```yaml
runs-on: catflap-linux
```

`catflap-linux` reaches every Mac that accepts that label, and any other runner with it, even one that gives a job no VM. `runs-on: my-mac`, the `name` from the settings, reaches only this Mac. To take jobs from workflows that already exist, accept their `runs-on` labels. In the menu bar app, Accepts under Linux lists them.

A job gets 30 minutes, 4 CPUs, 8 GiB of memory and 32 GiB of disk unless the settings say otherwise. It can use Docker. Like a container, it has `localhost`, `/dev/fd` and `/dev/shm`, and `/tmp` is on its disk. It reaches the internet, and nothing on your Mac or your local network.

The menu bar app also takes macOS jobs. Turn on `macOS guests` in its Settings, and once the base is built, `runs-on: catflap-macos` works on any such Mac. `GPU runner` adds `catflap-macos-gpu`, whose guest has a graphics device. Each has its own Accepts field. A macOS guest has the Command Line Tools and no Xcode: [ci.md](architecture/ci.md) gives the `swift test` command line that works there.

### If no job starts

Look at Check Isolation in the menu, or run `catflap check` with the app closed. If the check fails, no job runs, and its lines say why:

- `no open port on this Mac's network addresses, so nothing to test against`: the check tries the Mac's own services from inside a VM, and must see them refused. This Mac offers none. Turn one on in System Settings, General, Sharing, like File Sharing.
- `the Mac's router was not found, so not probed`: the Mac is on no network with a router.

## 5. Take jobs from a public repository

A runner group lets in only private repositories by default, and every runner starts in the Default group. To take a public repository's jobs, make a group for this Mac's runners. GitHub's page "Managing access to self-hosted runners using groups" says organization owners on the Team plan can create more groups. Not checked on a Free organization.

1. In your organization's **Settings**, open **Actions**, then **Runner groups**, then **New runner group**.
2. Name it, like `Catflap`.
3. Give it the repositories that may use it, and set it to allow public repositories.
4. Create the group.
5. In Catflap's Settings, type the name in **Group** under your organization, and save. For `catflap serve`, add `"group": "Catflap"` to the entry's `options`.

Catflap then deletes its scale set in the old group and creates one in the new. Changing the group restarts that entry: jobs still running after a few seconds are cut off, as with a change of organization or name. Every runner in a group is open to the same repositories. So put only runners that you trust with a stranger's code in this one, and leave the others in Default.

Whatever the group, protect a public repository with two organization settings under **Actions**, **General**:

- **Approval for running fork pull request workflows from contributors:** **Require approval for all external contributors**. The other two options let in anyone who once had a change merged.
- **Workflow permissions:** the read-only choice.

Read a stranger's change before you approve its run: the workflow comes from their branch. Members of your organization need no approval.
