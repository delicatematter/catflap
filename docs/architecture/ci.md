# CI

Workflow: `.github/workflows/ci.yml`. It runs on every pull request and every push to main, with read-only permissions and no secret. A newer push to a pull request cancels the older run.

Every job runs on a self-hosted runner. The project's own runners sit in a runner group that allows this repository. The labels:

| Label | Jobs | Needs |
|---|---|---|
| `catflap-linux` | `relay`, `shell` | a job container: Catflap's arm64 VM, or any runner that runs `container:` |
| `catflap-macos` | `swift` | a Catflap macOS guest with the Command Line Tools |
| `catflap-macos-gpu` | `app` | a Catflap macOS guest with Xcode in its base |

### Linux checks run in a job container
**Chose:** the `relay` job (gofmt, vet, test) runs in `golang:1`, the `shell` job (syntax, shellcheck) in `buildpack-deps:scm` with a pinned shellcheck release. Both images are multi-arch and unpinned.
**Over:** `docker run` in a step, and toolchains in the VM image.
**Because:** a job that asks for a shared label must run on every kind of machine that carries it. Besides Catflap's arm64 VM, `catflap-linux` can be served by an x86-64 runner in container mode, like a Kubernetes runner. Such a runner refuses a job without `container:` and has no Docker for steps. Both images are Debian: in an Alpine container the runner's Node, which `actions/checkout` needs, runs on x86-64 only. `container:` cannot read `relay/go.mod`, so the image is the newest Go. The `go` line there stays the least version: an older image fails and says so.

### The core tests run in a macOS guest
**Chose:** the `swift` job runs `CatflapCoreTests` in a macOS guest, `runs-on: catflap-macos`. The app needs Xcode, so the `app` job only builds it, on `catflap-macos-gpu`. There are no UI tests: core tests on the models cover the UI.
**Over:** a `core` job on Linux.
**Because:** tried once in the official Swift image. `CatflapShared`, the smallest target, already imports `os`, `XPC` and `Darwin`, which Linux lacks. That is a port, not a few lines.

Without Xcode, with only the Command Line Tools: `swift build --target CatflapCoreTests -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing`, then run its bundle with the Command Line Tools' `swiftpm-testing-helper`, as the `swift` job does. The job sets `DEVELOPER_DIR` to the Command Line Tools, so it runs the same whether the base has Xcode or not: measured, Xcode's `swift` builds a bundle the Command Line Tools' helper cannot load.
