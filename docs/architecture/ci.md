# CI

Workflow: `.github/workflows/ci.yml`. Releases have their own, [release.md](../release.md). `ci.yml` runs on every pull request, on every push to main and by hand (`gh workflow run ci.yml`), with read-only permissions and no secret. A newer push to a pull request cancels the older run.

Every job runs on a self-hosted runner. The runners sit in a runner group that the organization's other repositories use too, so a Linux job can land on any runner in it with the label. The labels:

| Label | Jobs | Needs |
|---|---|---|
| `catflap-linux` | `relay`, `shell`, and `plan`, `attest`, `release` of `release.yml` | a job container: Catflap's arm64 VM, or any runner that runs `container:` |
| `catflap-macos` | `swift` | a Catflap macOS guest with the Command Line Tools |
| `catflap-macos-gpu` | `app`, and `pack` of `release.yml` | a Catflap macOS guest with Xcode in its base |

### CI never runs for a fork
**Chose:** each job skips a pull request whose branch is in another repository. `.github/check-runs-on.sh` fails a job without that exact condition, which may only be narrowed with `&&`, a job on any other runner, an event that a stranger can start, like a comment, a checkout that keeps its token, and a permission to write outside the release's last two jobs. Settings do the rest:
- Only collaborators can open a pull request.
- A run from a fork waits for approval, unless a member of the organization sent it: "Require approval for all external contributors". GitHub offers this only on a public repository.
- Only GitHub's own actions run, pinned to a commit.

**Over:** GitHub's own runners. They would not test Catflap in Catflap.
**Because:** the runners are the maintainer's machines. GitHub reads a pull request's workflow from the pull request, so a fork can delete the condition. The settings stop that fork.
**Watch for:** a run that waits for approval is a stranger's. Nobody approves it.

### Files, commits and pull requests are checked for leaks
**Chose:** `.github/leak-check.sh` refuses a home folder with a user name, an email address that is not a noreply one, a private network address and a secret. The `shell` job runs it on the tracked files, on a pull request's title and body, and on the messages, people and added lines of its commits. The same check runs on what you commit and push once you turn the hooks on in your clone: `git config core.hooksPath .githooks`.
**Over:** a review by eye; a secret scanner, which knows only the last.
**Because:** a merged message stays in the history for good, and GitHub keeps every edit of a pull request's text. A hook stops the text before it leaves the machine. CI catches a clone without hooks.
**Watch for:**
- It says what it found and where, never the text, because CI's log is as public.
- An edit to a pull request's title or body starts no run, so it is checked only at the next push.
- It knows shapes, not meaning: a host name or a quote passes.
- `relay/deny` is left out, since it spells the ranges the relay refuses. So are other projects' code and licenses.

### Linux checks run in a job container
**Chose:** the `relay` job (gofmt, vet, test) runs in `golang:1`, the `shell` job (syntax, shellcheck) in `buildpack-deps:scm` with a pinned shellcheck release. Both images are multi-arch and unpinned.
**Over:** `docker run` in a step, and toolchains in the VM image.
**Because:** a job that asks for a shared label must run on every kind of machine that carries it. Besides Catflap's arm64 VM, `catflap-linux` can be served by an x86-64 runner in container mode, like a Kubernetes runner. Such a runner refuses a job without `container:` and has no Docker for steps. Both images are Debian: in an Alpine container the runner's Node, which `actions/checkout` needs, runs on x86-64 only. `container:` cannot read `relay/go.mod`, so the image is the newest Go. The `go` line there stays the least version: an older image fails and says so.

### The core tests run in a macOS guest
**Chose:** the `swift` job runs `CatflapCoreTests` in a macOS guest, `runs-on: catflap-macos`. The app needs Xcode, so the `app` job only builds it, on `catflap-macos-gpu`. There are no UI tests: core tests on the models cover the UI.
**Over:** a `core` job on Linux.
**Because:** tried once in the official Swift image. `CatflapShared`, the smallest target, already imports `os`, `XPC` and `Darwin`, which Linux lacks. That is a port, not a few lines.

Without Xcode, with only the Command Line Tools: `swift build --target CatflapCoreTests -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing`, then run its bundle with the Command Line Tools' `swiftpm-testing-helper`, as the `swift` job does. The job sets `DEVELOPER_DIR` to the Command Line Tools, so it runs the same whether the base has Xcode or not: measured, Xcode's `swift` builds a bundle the Command Line Tools' helper cannot load.
