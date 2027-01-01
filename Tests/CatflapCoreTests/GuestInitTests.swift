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

/// The guest init's `system_line` on an image root in a temporary folder.
/// Stand-ins: `chroot` reads the path under the root and records what it was
/// asked; `timeout` runs its command. The kernel's own chroot, which keeps
/// links inside the root, was measured in a real VM (engine.md).
struct ImageRoot {
    let dir = FileManager.default.temporaryDirectory.appending(path: "catflap-system-\(UUID().uuidString)")
    var root: URL { dir.appending(path: "root") }

    init() throws {
        for path in ["root/etc", "root/usr/lib", "bin"] {
            try FileManager.default.createDirectory(at: dir.appending(path: path), withIntermediateDirectories: true)
        }
        let d = dir.path
        try write("bin/chroot", "#!/bin/sh\necho \"$*\" >>'\(d)/asked'\nexec cat \"$1$3\"\n", mode: 0o755)
        try write("bin/timeout", "#!/bin/sh\nshift\nexec \"$@\"\n", mode: 0o755)
    }

    func write(_ path: String, _ text: String, mode: Int = 0o644) throws {
        let url = dir.appending(path: path)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    func link(_ path: String, to target: String) throws {
        try FileManager.default.createSymbolicLink(atPath: dir.appending(path: path).path, withDestinationPath: target)
    }

    /// The paths `chroot` was asked for, each with its root.
    var asked: [String] {
        ((try? String(contentsOf: dir.appending(path: "asked"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    func line() throws -> String {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let initScript = try String(contentsOf: repo.appending(path: "guest/init"), encoding: .utf8)
        guard let start = initScript.range(of: "system_line() {"),
            let end = initScript.range(of: "\n}\n", range: start.upperBound..<initScript.endIndex)
        else { throw CatflapError("no system_line in the guest init") }
        let sh = Process()
        sh.executableURL = URL(fileURLWithPath: "/bin/sh")
        sh.arguments = ["-c", String(initScript[start.lowerBound..<end.upperBound]) + "system_line '\(root.path)'\n"]
        sh.environment = ["PATH": "\(dir.path)/bin:/usr/bin:/bin"]
        let out = Pipe()
        sh.standardOutput = out
        try sh.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        sh.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    func remove() { try? FileManager.default.removeItem(at: dir) }
}

@Suite struct GuestSystemLineTests {
    static let debian = "PRETTY_NAME=\"Debian GNU/Linux 12 (bookworm)\"\nNAME=\"Debian GNU/Linux\"\nVERSION_ID=\"12\"\n"

    @Test func theLineHasTheImagesNameAndVersionReadInsideItsRoot() throws {
        let r = try ImageRoot()
        defer { r.remove() }
        try r.write("root/etc/os-release", Self.debian)
        #expect(try r.line() == "catflap-system Debian GNU/Linux 12\n")
        #expect(r.asked == ["\(r.root.path) cat /etc/os-release"])
    }

    /// Debian and Ubuntu link it to `../usr/lib/os-release`.
    @Test func aRelativeLinkIsFollowed() throws {
        let r = try ImageRoot()
        defer { r.remove() }
        try r.write("root/usr/lib/os-release", "NAME='Ubuntu'\nVERSION_ID=24.04\n")
        try r.link("root/etc/os-release", to: "../usr/lib/os-release")
        #expect(try r.line() == "catflap-system Ubuntu 24.04\n")
    }

    @Test func withNoEtcFileTheUsrLibOneIsRead() throws {
        let r = try ImageRoot()
        defer { r.remove() }
        try r.write("root/usr/lib/os-release", Self.debian)
        #expect(try r.line() == "catflap-system Debian GNU/Linux 12\n")
        #expect(r.asked.map { $0.replacingOccurrences(of: r.root.path, with: "<root>") } == [
            "<root> cat /etc/os-release", "<root> cat /usr/lib/os-release",
        ])
    }

    /// Printed even then, so a job cannot print the first one.
    @Test func aMissingFileGivesAnEmptyLine() throws {
        let r = try ImageRoot()
        defer { r.remove() }
        #expect(try r.line() == "catflap-system  \n")
    }

    /// Only the first 4096 bytes are read, and the line is cut at 200 bytes.
    @Test func aHugeFileIsReadOnlyInPartAndALongNameIsCut() throws {
        let r = try ImageRoot()
        defer { r.remove() }
        try r.write("root/etc/os-release", String(repeating: "#\n", count: 3000) + "NAME=late\n")
        #expect(try r.line() == "catflap-system  \n", "the name lies past 4096 bytes")
        try r.write("root/etc/os-release", "NAME=" + String(repeating: "x", count: 1_000_000) + "\nVERSION_ID=1\n")
        let line = try r.line()
        #expect(line.utf8.count == 201 && line.hasPrefix("catflap-system xxx") && line.hasSuffix("x\n"))
    }
}

/// The guest init's `job_root` on a job root in a temporary folder. Stand-ins:
/// `unshare`, `mount` and `chroot` record what they were asked and from which
/// folder. That docker exec then lands in the job root was measured in a real
/// VM (engine.md).
struct NamespaceRoot {
    let dir = FileManager.default.temporaryDirectory.appending(path: "catflap-jobroot-\(UUID().uuidString)")
    var root: URL { dir.appending(path: "root") }

    init(mountFails: Bool = false) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.appending(path: "bin"), withIntermediateDirectories: true)
        let log = dir.appending(path: "asked").path
        let stands = [
            "unshare": "echo \"unshare $1\" >>'\(log)'\nshift\nexec \"$@\"\n",
            "mount": "echo \"mount $* in $(pwd)\" >>'\(log)'\n" + (mountFails ? "exit 32\n" : ""),
            "chroot": "echo \"chroot $* in $(pwd) HOME=$HOME\" >>'\(log)'\n",
        ]
        for (name, body) in stands {
            let url = dir.appending(path: "bin/\(name)")
            try ("#!/bin/sh\n" + body).write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
    }

    /// Its exit status, and each stand-in's line, with the root as `<root>`.
    func run() throws -> (status: Int32, asked: [String]) {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let initScript = try String(contentsOf: repo.appending(path: "guest/init"), encoding: .utf8)
        guard let start = initScript.range(of: "job_root() {"),
            let end = initScript.range(of: "\n}\n", range: start.upperBound..<initScript.endIndex)
        else { throw CatflapError("no job_root in the guest init") }
        let sh = Process()
        sh.executableURL = URL(fileURLWithPath: "/bin/sh")
        sh.arguments = ["-c", String(initScript[start.lowerBound..<end.upperBound]) + "job_root '\(root.path)' /dev/shm/job\n"]
        sh.environment = ["PATH": "\(dir.path)/bin:/usr/bin:/bin", "HOME": "/"]
        try sh.run()
        sh.waitUntilExit()
        let asked = ((try? String(contentsOf: dir.appending(path: "asked"), encoding: .utf8)) ?? "")
            .split(separator: "\n").map { $0.replacingOccurrences(of: root.path, with: "<root>") }
        return (sh.terminationStatus, asked)
    }

    func remove() { try? FileManager.default.removeItem(at: dir) }
}

@Suite struct GuestJobRootTests {
    /// As switch_root does, so a process that joins the namespace lands in the job root.
    @Test func theJobRootIsMovedOntoSlashInANamespaceOfItsOwn() throws {
        let r = try NamespaceRoot()
        defer { r.remove() }
        let (status, asked) = try r.run()
        #expect(status == 0)
        #expect(
            asked == [
                "unshare -m",
                "mount --move . / in <root>",
                "chroot . /bin/sh /dev/shm/job in <root> HOME=/root",
            ])
    }

    @Test func aMoveThatFailsRunsNoJob() throws {
        let r = try NamespaceRoot(mountFails: true)
        defer { r.remove() }
        let (status, asked) = try r.run()
        #expect(status != 0)
        #expect(asked.last?.hasPrefix("mount") == true)
    }
}

/// The guest init's `run_job`, then the exit line, as the run mode ends.
/// Stand-ins: `job_root` waits until the stop watcher has read the config disk
/// once, then exits 3; `tail` prints the read error that a poweroff causes,
/// and the stop mark once the exit line is out, so the watcher ends.
@Suite struct GuestRunJobTests {
    @Test func theStopWatcherWritesNothingSoTheExitLineStaysLast() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "catflap-runjob-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir.appending(path: "bin"), withIntermediateDirectories: true)
        let d = dir.path
        let stands = [
            "blockdev": "exit 0\n",
            "tail": "echo 'tail: read error: I/O error' >&2\ntouch '\(d)/read'\n[ ! -f '\(d)/ended' ] || echo catflap-stop\n",
        ]
        for (name, body) in stands {
            let url = dir.appending(path: "bin/\(name)")
            try ("#!/bin/sh\n" + body).write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let initScript = try String(contentsOf: repo.appending(path: "guest/init"), encoding: .utf8)
        guard let start = initScript.range(of: "run_job() {"),
            let end = initScript.range(of: "\n}\n", range: start.upperBound..<initScript.endIndex)
        else { throw CatflapError("no run_job in the guest init") }
        let script = """
            # The watcher outlives this script; without the folder it would never end.
            sleep() { [ -d '\(d)' ] || exit 0; /bin/sleep "$1"; }
            job_root() { until [ -f '\(d)/read' ]; do sleep 0.01; done; exit 3; }
            \(initScript[start.lowerBound..<end.upperBound])
            run_job /mnt /job
            code=$?
            printf '\\ncatflap-exit %s\\n' $code
            touch '\(d)/ended'

            """
        let sh = Process()
        sh.executableURL = URL(fileURLWithPath: "/bin/sh")
        sh.arguments = ["-c", script]
        sh.environment = ["PATH": "\(d)/bin:/usr/bin:/bin"]
        let out = Pipe()
        sh.standardOutput = out
        sh.standardError = out
        try sh.run()
        // Ends when every writer has closed the console, the watcher included.
        let console = out.fileHandleForReading.readDataToEndOfFile()
        sh.waitUntilExit()
        #expect(String(decoding: console, as: UTF8.self) == "\ncatflap-exit 3\n")
    }
}

/// `tcp` of the Linux probe script, with a stand-in `nc` that prints what
/// busybox's was measured to print and exits as it did.
@Suite struct GuestProbeTests {
    func result(_ said: String, _ code: Int, silent: Bool = false) throws -> String {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let probe = try String(contentsOf: repo.appending(path: "guest/probe.sh"), encoding: .utf8)
        guard let start = probe.range(of: "tcp() {"),
            let end = probe.range(of: "\n}\n", range: start.upperBound..<probe.endIndex)
        else { throw CatflapError("no tcp in the probe script") }
        let sh = Process()
        sh.executableURL = URL(fileURLWithPath: "/bin/sh")
        sh.arguments = [
            "-c",
            "nc() { echo \"\(said)\" >&2; return \(code); }\n" + String(probe[start.lowerBound..<end.upperBound])
                + "tcp local private 10.0.0.1 22 \(silent ? "silent" : "")\n",
        ]
        let out = Pipe()
        sh.standardOutput = out
        try sh.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        sh.waitUntilExit()
        let line = String(decoding: data, as: UTF8.self)
        #expect(line.hasPrefix("probe local private:22 ") && line.hasSuffix("\n"))
        return line.split(separator: " ").last.map { $0.trimmingCharacters(in: .newlines) } ?? ""
    }

    @Test func eachWayAConnectionEndsHasItsOwnResult() throws {
        #expect(try result("10.0.0.1 (10.0.0.1:22) open", 0) == "open")
        #expect(try result("nc: 10.0.0.1 (10.0.0.1:22): Connection refused", 1) == "refused")
        #expect(try result("nc: 10.0.0.1 (10.0.0.1:22): Operation timed out", 1) == "timeout")
        #expect(try result("nc: 10.0.0.1 (10.0.0.1:22): Operation timed out", 1, silent: true) == "no-answer")
    }

    /// Or a check whose VM has no route, no names or no `nc` would pass its local probes.
    @Test func aTryThatNeverReachedTheRelayIsNotARefusal() throws {
        for said in ["nc: bad address 'github.com'", "nc: 10.0.0.1 (10.0.0.1:22): Host is unreachable", "sh: nc: not found", ""] {
            #expect(try result(said, 1) == "failed", "\(said)")
            #expect(try result(said, 1, silent: true) == "failed", "\(said)")
        }
    }
}
