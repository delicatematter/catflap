# CI

Workflow: `.github/workflows/ci.yml`. It runs on every pull request and every push to main, with read-only permissions and no secret. The Linux jobs ask for `catflap`, this Mac only, until they are proven on the Kubernetes runner that also carries `catflap-linux`. A newer push to a pull request cancels the older run.

### Linux checks run in a job container
**Chose:** the `relay` job (gofmt, vet, test) runs in `golang:1`, the `shell` job (syntax, shellcheck) in `buildpack-deps:scm` with the newest shellcheck release. Both images are multi-arch and unpinned.
**Over:** `docker run` in a step, and toolchains in the VM image.
**Because:** a job that asks for a shared label must run on every kind of machine that carries it. `catflap-linux` is served by Catflap's arm64 VM and by an x86-64 Kubernetes runner in container mode. That runner refuses a job without `container:` and has no Docker for steps. Both images are Debian: in an Alpine container the runner's Node, which `actions/checkout` needs, runs on x86-64 only. `container:` cannot read `relay/go.mod`, so the image is the newest Go. The `go` line there stays the least version: an older image fails and says so.

### The core tests run in a macOS guest
**Chose:** the `swift` job runs `CatflapCoreTests` in a macOS guest, `runs-on: catflap-macos`. `CatflapMenuUITests` and the app build need Xcode and run on a Mac outside this workflow (#73).
**Over:** a `core` job on Linux.
**Because:** tried once in the official Swift image. `CatflapShared`, the smallest target, already imports `os`, `XPC` and `Darwin`, which Linux lacks. That is a port, not a few lines.

Without Xcode, with only the Command Line Tools: `swift build --target CatflapCoreTests -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing`, then run its bundle with the Command Line Tools' `swiftpm-testing-helper`, as the `swift` job does. `swift test` would also open `CatflapMenuUITests`, which only Xcode builds. The job sets `DEVELOPER_DIR` to the Command Line Tools, so it runs the same whether the base has Xcode or not: measured, Xcode's `swift` builds a bundle the Command Line Tools' helper cannot load.
