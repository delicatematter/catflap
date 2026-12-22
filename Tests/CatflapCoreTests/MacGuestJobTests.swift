import Foundation
import Testing

@testable import CatflapCore
@testable import CatflapShared

private let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent()

private func guest(_ name: String) throws -> String {
    try String(contentsOf: repo.appending(path: "guest/\(name)"), encoding: .utf8)
}

/// Runs `script` as the bake does: one `sh -c`. Each line of output, the last one empty.
private func sh(_ script: String, path: String = "/usr/bin:/bin:/usr/sbin:/sbin") throws -> (status: Int32, output: [String]) {
    let sh = Process()
    sh.executableURL = URL(fileURLWithPath: "/bin/sh")
    sh.arguments = ["-c", script]
    sh.environment = ["PATH": path]
    let out = Pipe()
    sh.standardOutput = out
    sh.standardError = out
    try sh.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    sh.waitUntilExit()
    let text = String(decoding: data, as: UTF8.self)
    return (sh.terminationStatus, text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init))
}

private func temporaryFolder(_ name: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appending(path: "catflap-\(name)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

/// `catflap-job`'s GPU path from `guest/macos-job.sh`, in a temporary folder.
/// Stand-ins on PATH share one clock: each `sleep` is a tick. The login window
/// runs from tick `windowAt` on; a `killall` before then misses and is noted.
/// The kill numbered `loginAt` logs the user in, and the session then runs its
/// job, which ends with `code`.
struct GuestLogin {
    let dir: URL
    let user = NSUserName()

    init(loginAt: Int, windowAt: Int = 3, loggedIn: Bool = false, code: String = "0") throws {
        dir = try temporaryFolder("login")
        for path in ["bin", "run"] {
            try FileManager.default.createDirectory(at: dir.appending(path: path), withIntermediateDirectories: true)
        }
        let d = dir.path
        try write("tick", "0\n")
        try write("kills", "0\n")
        try write("console", loggedIn ? "\(user)\n" : "root\n")
        // As catflap-session does, the code appears whole.
        let ends = "mv '\(d)/run/code.new' '\(d)/run/code'"
        try write("bin/sleep", """
            #!/bin/sh
            t=$(($(cat '\(d)/tick') + 1))
            echo $t >'\(d)/tick'
            # A job that never ends would hang the test.
            [ $t -ne 1000 ] || { : >'\(d)/run/out'; echo 124 >'\(d)/run/code.new'; \(ends); }

            """, mode: 0o755)
        try write(
            "bin/pgrep", "#!/bin/sh\n[ \"$*\" = '-x loginwindow' ] && [ \"$(cat '\(d)/tick')\" -ge \(windowAt) ]\n", mode: 0o755)
        try write("bin/killall", """
            #!/bin/sh
            [ "$*" = loginwindow ] || exit 1
            [ "$(cat '\(d)/tick')" -ge \(windowAt) ] || { echo missed >>'\(d)/missed'; exit 1; }
            k=$(($(cat '\(d)/kills') + 1))
            echo $k >'\(d)/kills'
            [ $k -eq \(loginAt) ] || exit 0
            echo '\(user)' >'\(d)/console'
            { echo 'the job ran' >'\(d)/run/out'; printf '%s\\n' '\(code)' >'\(d)/run/code.new'; \(ends); } >/dev/null 2>&1 &

            """, mode: 0o755)
        try write("bin/stat", "#!/bin/sh\n[ \"$*\" = '-f %Su /dev/console' ] && cat '\(d)/console'\n", mode: 0o755)
        try write("bin/defaults", "#!/bin/sh\necho \"$*\" >>'\(d)/defaults'\n", mode: 0o755)
        try write("bin/shutdown", "#!/bin/sh\necho \"$*\" >>'\(d)/shutdown'\n", mode: 0o755)
    }

    func write(_ path: String, _ text: String, mode: Int = 0o644) throws {
        let url = dir.appending(path: path)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    func read(_ path: String) -> String {
        ((try? String(contentsOf: dir.appending(path: path), encoding: .utf8)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Everything before the console takes over is definitions; `gpu` and
    /// `finish` run on them.
    func run() throws -> (status: Int32, output: [String]) {
        let job = try guest("macos-job.sh")
        guard let end = job.range(of: "\nexec >\"$console\"") else { throw CatflapError("no console line in macos-job.sh") }
        let script = String(job[..<end.lowerBound]) + "\nuser='\(user)'\nrun='\(dir.path)/run'\ngpu\nfinish $?\n"
        return try sh(script, path: "\(dir.path)/bin:/usr/bin:/bin:/usr/sbin:/sbin")
    }

    func remove() { try? FileManager.default.removeItem(at: dir) }
}

@Suite struct MacGuestJobTests {
    @Test func aLateLoginWindowStillLogsTheUserInAndTheJobRuns() throws {
        let g = try GuestLogin(loginAt: 2)
        defer { g.remove() }

        let (status, output) = try g.run()

        #expect(status == 0)
        // The job's output comes through its own pipe, so it may come before the login line.
        #expect(
            Set(output)
                == ["catflap: logging \(g.user) in", "catflap: \(g.user) is logged in", "the job ran", "", "catflap-exit 0"])
        #expect(output.suffix(3) == ["", "catflap-exit 0", ""])
        #expect(g.read("defaults") == "write /Library/Preferences/com.apple.loginwindow autoLoginUser \(g.user)")
        #expect(g.read("missed") == "", "no kill before the login window")
        #expect(g.read("kills") == "2")
        #expect(g.read("shutdown") == "-h now")
    }

    /// A session from before the job existed never runs it.
    @Test func aUserAlreadyLoggedInGetsAFreshSessionAndTheJobRuns() throws {
        let g = try GuestLogin(loginAt: 1, windowAt: 0, loggedIn: true)
        defer { g.remove() }

        let (status, output) = try g.run()

        #expect(status == 0)
        #expect(output.contains("the job ran"))
        #expect(output.suffix(3) == ["", "catflap-exit 0", ""])
        #expect(g.read("kills") == "1")
    }

    @Test func noLoginEndsTheJobAtOnceWith125() throws {
        let g = try GuestLogin(loginAt: 0)
        defer { g.remove() }

        let (status, output) = try g.run()

        #expect(status == 0)
        #expect(output == ["catflap: logging \(g.user) in", "catflap: \(g.user) was not logged in", "", "catflap-exit 125", ""])
        #expect(g.read("kills") == "3")
        #expect(Int(g.read("tick")) ?? 1000 < 1000)
        #expect(g.read("shutdown") == "-h now")
    }

    /// The guest user writes the code, so anything but a status ends the job with 125.
    @Test(arguments: ["", "abc", "256", "99999999999999999999", "1 2", "0\ncatflap-exit 0"])
    func aCodeThatIsNoStatusEndsTheJobWith125(_ code: String) throws {
        let g = try GuestLogin(loginAt: 1, code: code)
        defer { g.remove() }

        let (status, output) = try g.run()

        #expect(status == 0)
        #expect(output.suffix(4) == ["catflap: the session gave no exit status", "", "catflap-exit 125", ""])
        #expect(output.filter { $0.hasPrefix("catflap-exit") } == ["catflap-exit 125"])
    }

    @Test func theJobsCodeIsTheExitLine() throws {
        let g = try GuestLogin(loginAt: 1, code: "7")
        defer { g.remove() }

        let (_, output) = try g.run()

        #expect(output.suffix(3) == ["", "catflap-exit 7", ""])
    }
}

/// The bake's step that writes `catflap-job`, run on the script as the app
/// makes it, with its target moved into a temporary folder.
struct JobHandOff {
    let dir: URL
    var target: URL { dir.appending(path: "catflap-job") }

    init() throws { dir = try temporaryFolder("handoff") }

    func run(job: String) throws -> (status: Int32, output: [String]) {
        let bake = try guest("macos-bake.sh")
        let from = "# catflap-job, from guest/macos-job.sh", to = "chmod 755 /usr/local/libexec/catflap-job\n"
        guard let start = bake.range(of: from), let end = bake.range(of: to, range: start.upperBound..<bake.endIndex) else {
            throw CatflapError("no catflap-job step in macos-bake.sh")
        }
        let step = String(bake[start.lowerBound..<end.upperBound])
            .replacingOccurrences(of: "/usr/local/libexec/catflap-job", with: target.path)
        let script = MacBase.Parts.bakeScript("set -eu\nuser=runner\nconsole=/dev/cu.virtio\n" + step, job: job)
        return try sh(script)
    }

    func remove() { try? FileManager.default.removeItem(at: dir) }
}

@Suite struct MacJobHandOffTests {
    @Test func theBakeWritesTheJobScriptWithItsOwnHeader() throws {
        let h = try JobHandOff()
        defer { h.remove() }
        let job = try guest("macos-job.sh")

        let (status, _) = try h.run(job: job)

        #expect(status == 0)
        let written = try String(contentsOf: h.target, encoding: .utf8)
        let body = job.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)[1]
        #expect(written == "#!/bin/sh\nuser=runner\nconsole=/dev/cu.virtio\n" + body)
        #expect(written.contains("echo \"rm -f '$job'\""), "a single quote comes through")
        let mode = try FileManager.default.attributesOfItem(atPath: h.target.path)[.posixPermissions] as? Int
        #expect(mode == 0o755)
    }

    @Test func aJobScriptWithoutTheShebangFailsTheBake() throws {
        let h = try JobHandOff()
        defer { h.remove() }

        let (status, output) = try h.run(job: "echo it's the job\n")

        #expect(status != 0)
        #expect(output.contains("catflap: the job script does not start with #!/bin/sh"))
        #expect(!FileManager.default.fileExists(atPath: h.target.path))
    }
}
