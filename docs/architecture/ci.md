# CI

Workflow: `.github/workflows/ci.yml`. It runs on every pull request and every push to main, on a Catflap VM (`runs-on: catflap`), with read-only permissions and no secret. A newer push to a pull request cancels the older run.

### Linux checks run in Docker on a Catflap VM
**Chose:** the `relay` job (gofmt, vet, test) and the `shell` job (syntax, shellcheck) run on the VM. It has Docker and no Go, so each tool runs in its own image; the Go version is read from `relay/go.mod`.
**Over:** adding toolchains to the VM image.
**Because:** the image stays small and the toolchain version lives in one place.

### The Swift tests and the app build run on a Mac
**Chose:** no Swift job in `ci.yml`. The Swift tests and the app build run on a Mac, outside this workflow.
**Over:** a `core` job on Linux.
**Because:** tried once in the official Swift image. `CatflapShared`, the smallest target, already imports `os`, `XPC` and `Darwin`, which Linux lacks. `CatflapCore` adds `Security`, `AppKit` and `UserNotifications`. That is a port, not a few lines.
**Revisit if:** a target with no Apple framework appears.

Without Xcode, with only the Command Line Tools: `swift build --target CatflapCoreTests -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing`, then `swift test --skip-build --filter CatflapCoreTests`. `CatflapMenuUITests` needs Xcode.
