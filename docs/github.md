# Run GitHub Actions jobs on your Mac

Catflap takes jobs for one runner scale set. Each job gets a fresh VM, which is destroyed when the job ends. No VM runs while no job waits.

## 1. Make a token on GitHub

Open your profile picture, then **Settings**, **Developer settings**, **Personal access tokens**, **Fine-grained tokens**, **Generate new token**.

For an organization:
- **Resource owner:** the organization.
- **Repository access:** Public repositories (read-only). Catflap needs no repository.
- **Permissions**, **Organization permissions:** **Self-hosted runners**: Read and write. Nothing else.

For one repository instead:
- **Resource owner:** the repository's owner.
- **Repository access:** Only select repositories, then that repository.
- **Permissions**, **Repository permissions:** **Administration**: Read and write. Nothing else.

An organization may need to approve the token before it works. Copy it once it is shown.

## 2. Store it in the keychain

```sh
build/Catflap.app/Contents/MacOS/catflap credential set github
```

Paste the token and press Return; it is not shown. `catflap credential remove github` removes it. After an update of Catflap, macOS may ask once whether Catflap may use it: pick **Always Allow**.

## 3. Run Catflap

Write a settings file, here `github.json`. Put your organization or repository in `url`, and pick a `name`:

```json
{
  "image": "ghcr.io/actions/actions-runner:latest",
  "setup": "actions-runner",
  "command": ["/usr/local/bin/catflap-github-runner"],
  "schedulers": [
    {"kind": "github", "options": {"url": "https://github.com/ORG", "name": "catflap"}}
  ]
}
```

```sh
build/Catflap.app/Contents/MacOS/catflap serve --config - < github.json
```

It runs the isolation check, builds the runner image's base disk, and registers the scale set. Ctrl-C closes the session and stops every VM.

## 4. Use it in a workflow

```yaml
runs-on: catflap
```

A job gets 30 minutes, 4 CPUs, 8 GiB of memory and 32 GiB of disk unless the settings say otherwise. It can use Docker. It reaches the internet, and nothing on your Mac or your local network.
