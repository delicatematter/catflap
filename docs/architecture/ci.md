# CI

Workflow: `.github/workflows/ci.yml`. It runs on every pull request and every push to main, on a Catflap VM (`runs-on: catflap`, this Mac only: the Linux jobs call `docker run`, which a Kubernetes runner in container mode cannot do, #102), with read-only permissions and no secret. A newer push to a pull request cancels the older run.

### Linux checks run in Docker on a Catflap VM
**Chose:** the `relay` job (gofmt, vet, test) and the `shell` job (syntax, shellcheck) run on the VM. It has Docker and no Go, so each tool runs in its own image; the Go version is read from `relay/go.mod`.
**Over:** adding toolchains to the VM image.
**Because:** the image stays small and the toolchain version lives in one place.

### The core tests run in a macOS guest
**Chose:** the `swift` job runs `CatflapCoreTests` in a macOS guest, `runs-on: catflap-macos`. `CatflapMenuUITests` and the app build need Xcode and run on a Mac outside this workflow (#73).
**Over:** a `core` job on Linux.
**Because:** tried once in the official Swift image. `CatflapShared`, the smallest target, already imports `os`, `XPC` and `Darwin`, which Linux lacks. That is a port, not a few lines.

Without Xcode, with only the Command Line Tools: `swift build --target CatflapCoreTests -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing`, then run its bundle with the Command Line Tools' `swiftpm-testing-helper`, as the `swift` job does. `swift test` would also open `CatflapMenuUITests`, which only Xcode builds. The job sets `DEVELOPER_DIR` to the Command Line Tools, so it runs the same whether the base has Xcode or not: measured, Xcode's `swift` builds a bundle the Command Line Tools' helper cannot load.
