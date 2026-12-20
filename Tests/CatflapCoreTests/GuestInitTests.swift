import Foundation
import Testing

@testable import CatflapShared

/// Runs the guest init's `job_basics` on a job root in a temporary folder, as
/// `runGuest` runs the setup script: with a stand-in `mount` that records its
/// arguments and fails for a target ending in `failAt`.
struct JobRoot {
    let dir: URL
    var root: URL { dir.appending(path: "root") }
    var scratch: URL { dir.appending(path: "scratch") }

    init() throws {
        dir = FileManager.default.temporaryDirectory.appending(path: "catflap-guest-\(UUID().uuidString)")
        for path in ["root/etc", "root/dev", "scratch", "bin"] {
            try FileManager.default.createDirectory(at: dir.appending(path: path), withIntermediateDirectories: true)
        }
    }

    func run(failAt: String? = nil) throws -> (status: Int32, mounts: [String]) {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let initScript = try String(contentsOf: repo.appending(path: "guest/init"), encoding: .utf8)
        guard let start = initScript.range(of: "job_basics() {"),
            let end = initScript.range(of: "\n}\n", range: start.upperBound..<initScript.endIndex)
        else { throw CatflapError("no job_basics in the guest init") }
        let d = dir.path
        let mount =
            "#!/bin/sh\necho \"$*\" >>'\(d)/mounts'\n" + (failAt.map { "case \"$*\" in *'\($0)') exit 1 ;; esac\n" } ?? "")
        let script = String(initScript[start.lowerBound..<end.upperBound]) + "job_basics '\(root.path)' '\(scratch.path)'\n"
        for (path, text) in [("bin/mount", mount), ("script", script)] {
            let url = dir.appending(path: path)
            try text.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        let sh = Process()
        sh.executableURL = URL(fileURLWithPath: "/bin/sh")
        sh.arguments = [dir.appending(path: "script").path]
        sh.environment = ["PATH": "\(d)/bin:/usr/bin:/bin"]
        try sh.run()
        sh.waitUntilExit()
        let mounts = ((try? String(contentsOf: dir.appending(path: "mounts"), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
        return (sh.terminationStatus, mounts)
    }

    func link(_ path: String) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: root.appending(path: path).path)
    }

    func remove() { try? FileManager.default.removeItem(at: dir) }
}

@Suite struct GuestInitTests {
    @Test func aJobRootGetsLocalhostTheStandardStreamsShmAndATmpOnTheScratchDisk() throws {
        let j = try JobRoot()
        defer { j.remove() }
        // An image's own /etc/hosts may be a link; it is replaced, never followed.
        let outside = j.dir.appending(path: "outside")
        try "kept\n".write(to: outside, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            atPath: j.root.appending(path: "etc/hosts").path, withDestinationPath: outside.path)

        let (status, mounts) = try j.run()

        #expect(status == 0)
        let hosts = try String(contentsOf: j.root.appending(path: "etc/hosts"), encoding: .utf8)
        #expect(hosts == "127.0.0.1\tlocalhost\n::1\tlocalhost ip6-localhost ip6-loopback\n")
        #expect(try String(contentsOf: outside, encoding: .utf8) == "kept\n")
        #expect(j.link("dev/fd") == "/proc/self/fd")
        #expect(["stdin", "stdout", "stderr"].map { j.link("dev/\($0)") } == (0...2).map { "/proc/self/fd/\($0)" })
        let tmp = try FileManager.default.attributesOfItem(atPath: j.scratch.appending(path: "tmp").path)
        #expect((tmp[.posixPermissions] as? Int) == 0o1777)
        #expect(
            mounts == [
                "-t tmpfs -o mode=1777 shm \(j.root.path)/dev/shm",
                "--bind \(j.scratch.path)/tmp \(j.root.path)/tmp",
            ])
    }

    @Test func aMountThatFailsFailsTheJobRoot() throws {
        for target in ["/dev/shm", "/tmp"] {
            let j = try JobRoot()
            defer { j.remove() }
            #expect(try j.run(failAt: target).status != 0, "\(target)")
        }
    }
}
