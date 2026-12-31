import CatflapCore
import CatflapMenuUI
import Foundation
import os

// ssh's SSH_ASKPASS during a macOS base build: the password lives only in memory.
if let password = ProcessInfo.processInfo.environment["CATFLAP_ASKPASS"] {
    print(password)
    exit(0)
}
// With no subcommand, from Finder or at login, this is the menu bar app.
if startsMenuBarApp(Array(CommandLine.arguments.dropFirst())) {
    runMenuBarApp()
}

let usage = """
    usage: catflap                       (the menu bar app)
           catflap run --image REF --cpus N --memory GiB --disk GiB --timeout SECONDS [--setup NAME] [--env NAME]... -- COMMAND...
           catflap run --guest macos|macos-gpu --cpus N --memory GiB --timeout SECONDS [--env NAME]... -- COMMAND...
           catflap check
           catflap serve --config FILE|-
           catflap macos-base build [--xcode] | remove
           catflap credential set github     (reads the token from stdin)
           catflap credential remove github
    """

func fail(_ message: String, code: Int32 = 2) -> Never {
    FileHandle.standardError.write(Data("catflap: \(message)\n".utf8))
    exit(code)
}

func parseRun(_ args: ArraySlice<String>) -> Job {
    guard let dash = args.firstIndex(of: "--"), dash + 1 < args.endIndex else { fail(usage) }
    var values: [String: String] = [:]
    var environment: [String: String] = [:]
    var it = args[..<dash].makeIterator()
    while let flag = it.next() {
        if flag == "--env", let name = it.next() {
            // The value comes from our own environment, never from argv, where any process could read it.
            guard let value = ProcessInfo.processInfo.environment[name] else { fail("--env \(name) is not set") }
            environment[name] = value
            continue
        }
        guard ["--image", "--setup", "--cpus", "--memory", "--disk", "--timeout", "--guest"].contains(flag), let v = it.next()
        else { fail(usage) }
        values[String(flag.dropFirst(2))] = v
    }
    func number(_ key: String) -> Int {
        guard let s = values[key], let n = Int(s), n > 0 else { fail("--\(key) needs a positive number") }
        return n
    }
    if let name = values["guest"] {
        guard let guest = Guest(rawValue: name), guest.isMac, values["image"] == nil, values["setup"] == nil, values["disk"] == nil
        else { fail(usage) }
        return Job(
            guest: guest, image: "", command: Array(args[(dash + 1)...]), environment: environment, cpus: number("cpus"),
            memoryGiB: number("memory"), diskGiB: 1, timeout: .seconds(number("timeout")))
    }
    guard let image = values["image"] else { fail(usage) }
    var setup: SetupScript?
    if let name = values["setup"] {
        do { setup = try SetupScript.load(name, from: Supervisor.bundledSetupScripts) } catch { fail("\(error)") }
    }
    return Job(
        image: image, setup: setup, command: Array(args[(dash + 1)...]), environment: environment,
        cpus: number("cpus"), memoryGiB: number("memory"),
        diskGiB: number("disk"), timeout: .seconds(number("timeout")))
}

/// Ends a run the way a timeout does, so the VM stops and its disk is
/// deleted before the process exits. Records the exit code to use.
final class Stopper: Sendable {
    private let state = OSAllocatedUnfairLock<(task: Task<Int32, Error>?, code: Int32?)>(initialState: (nil, nil))

    func start(_ body: @escaping @Sendable () async throws -> Int32) -> Task<Int32, Error> {
        let task = Task { try await body() }
        state.withLock { $0.task = task }
        return task
    }

    func stop(code: Int32) {
        let task = state.withLock { s -> Task<Int32, Error>? in
            if s.code == nil { s.code = code }
            return s.task
        }
        task?.cancel()
    }

    var code: Int32? { state.withLock { $0.code } }
}

let stopper = Stopper()
// A closed stdout must fail the write, not kill the process.
signal(SIGPIPE, SIG_IGN)
let signalSources = [SIGINT, SIGTERM, SIGHUP].map { sig in
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    source.setEventHandler { stopper.stop(code: 128 + sig) }
    source.resume()
    return source
}

func runToEnd(_ body: @escaping @Sendable () async throws -> Int32) async -> Never {
    do {
        exit(try await stopper.start(body).value)
    } catch {
        if let code = stopper.code { exit(code) }
        fail("\(error)", code: 125)
    }
}

func log(_ line: String) { FileHandle.standardError.write(Data("catflap: \(line)\n".utf8)) }

/// Reads stdin with echo off when it is a terminal.
func readSecret() -> Data {
    var old = termios()
    let tty = isatty(STDIN_FILENO) == 1 && tcgetattr(STDIN_FILENO, &old) == 0
    if tty {
        var quiet = old
        quiet.c_lflag &= ~tcflag_t(ECHO)
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &quiet)
        FileHandle.standardError.write(Data("GitHub token: ".utf8))
    }
    defer {
        if tty {
            tcsetattr(STDIN_FILENO, TCSAFLUSH, &old)
            FileHandle.standardError.write(Data("\n".utf8))
        }
    }
    if tty { return Data((readLine() ?? "").utf8) }
    return FileHandle.standardInput.readData(ofLength: 1025)
}

let args = CommandLine.arguments.dropFirst()
// Before anything else: these touch no VM.
if args.first == "credential" {
    guard args.count == 3, args.last == "github" else { fail(usage) }
    do {
        switch args.dropFirst().first {
        case "set":
            try GitHubCredential().set(readSecret())
            print("stored the GitHub token in the keychain")
        case "remove":
            print(try GitHubCredential().remove() ? "removed the GitHub token" : "no GitHub token was stored")
        default:
            fail(usage)
        }
    } catch {
        fail("\(error)")
    }
    exit(0)
}
// One Catflap only, checked before anything is made. Held until exit.
let runLock: RunLock?
if ["serve", "macos-base", "run", "check"].contains(args.first) {
    do { runLock = try RunLock.take(RunLock.inContainer) } catch { fail("\(error)") }
    if runLock == nil {
        FileHandle.standardError.write(Data("Catflap is already running\n".utf8))
        exit(1)
    }
} else {
    runLock = nil
}
let supervisor = Supervisor.bundled()

switch args.first {
case "run":
    let job = parseRun(args.dropFirst())
    await runToEnd {
        // A terminal acts on control bytes; a job must not drive the owner's terminal.
        let filter = isatty(STDOUT_FILENO) == 1 ? OSAllocatedUnfairLock(initialState: TerminalFilter()) : nil
        let outcome: Outcome
        do {
            outcome = try await supervisor.runChecked(job) { data in
                let shown = filter?.withLock { $0.filter(data) } ?? data
                do { try FileHandle.standardOutput.write(contentsOf: shown) } catch { stopper.stop(code: 128 + SIGPIPE) }
            }
        } catch let failed as CheckFailed {
            for line in failed.report.failures { log("FAIL \(line)") }
            fail("the isolation check failed; no job runs", code: 125)
        }
        switch outcome {
        case .exited(let code): return code
        case .timedOut: fail("timed out after \(job.timeout); the VM was destroyed", code: 124)
        case .noExitCode: fail("the VM stopped without an exit code", code: 125)
        }
    }
case "check":
    await runToEnd {
        let report = try await supervisor.check()
        for p in report.probes {
            print(p.line)
        }
        print("listener probes: \(report.listenerProbes)")
        print("vm started in \(String(format: "%.2f", report.startSeconds))s, \(report.outcome)")
        print("leftovers: \(report.leftovers.isEmpty ? "none" : report.leftovers.joined(separator: ", "))")
        print(report.passed ? "PASS" : "FAIL")
        return report.passed ? 0 : 1
    }
case "serve":
    guard args.count == 3, args.dropFirst().first == "--config", let path = args.last else { fail(usage) }
    let settings: Settings
    let setup: SetupScript?
    let schedulers: [any Scheduler]
    let slots = FreeSlots(), memory = ScaleSetMemory.inContainer()
    do {
        settings =
            path == "-"
            ? try Settings.parse(FileHandle.standardInput.readToEnd() ?? Data())
            : try Settings.load(URL(fileURLWithPath: path))
        setup = try settings.setup.map { try SetupScript.load($0, from: Supervisor.bundledSetupScripts) }
        // A tool in a terminal may wait on the keychain prompt; the app never does.
        let token = try settings.schedulers.contains { $0.kind == "github" } ? GitHubCredential().token() : nil
        schedulers = try settings.schedulers.map {
            try makeScheduler($0, guest: .linux, accepts: settings.labels.linux, slots: slots, memory: memory, token: token, log: log)
        }
    } catch {
        fail("\(error)")
    }
    let tty = isatty(STDOUT_FILENO) == 1
    let shown = VMOutput(tty: tty)
    let dispatcher = Dispatcher(
        supervisor: supervisor, settings: settings, setup: setup, schedulers: schedulers, clock: ContinuousClock(),
        log: { log($0.text) },
        output: { id, data in try? FileHandle.standardOutput.write(contentsOf: shown.feed(id, data)) },
        ended: { shown.end($0) }, slots: slots)
    await runToEnd {
        // A signal cancels this; the dispatcher then stops every VM before it returns.
        do {
            try await dispatcher.run()
        } catch let failed as CheckFailed {
            for line in failed.report.failures { print("FAIL \(line)") }
            fail("the isolation check failed; no job runs", code: 1)
        }
        return 0
    }
case "macos-base":
    let words = Array(args)
    let what = words.count > 1 ? words[1] : ""
    let xcode = words.count == 3 && what == "build" && words[2] == "--xcode"
    guard (args.count == 2 || xcode), what == "build" || what == "remove" else { fail(usage) }
    guard let parts = MacBase.Parts.bundled(supervisor) else { fail("the app has no bake script") }
    let base = MacBase(parts, log: log)
    base.want(xcode: xcode)
    await runToEnd {
        if what == "remove" {
            await base.turn(false)
            return 0
        }
        return await base.refresh() ? 0 : 1
    }
default:
    fail(usage)
}
