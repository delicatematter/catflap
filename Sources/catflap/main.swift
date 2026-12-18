import CatflapCore
import Foundation
import os

let usage = """
    usage: catflap run --image REF --cpus N --memory GiB --disk GiB --timeout SECONDS [--env NAME]... -- COMMAND...
           catflap check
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
        guard ["--image", "--cpus", "--memory", "--disk", "--timeout"].contains(flag), let v = it.next() else { fail(usage) }
        values[String(flag.dropFirst(2))] = v
    }
    func number(_ key: String) -> Int {
        guard let s = values[key], let n = Int(s), n > 0 else { fail("--\(key) needs a positive number") }
        return n
    }
    guard let image = values["image"] else { fail(usage) }
    return Job(
        image: image, command: Array(args[(dash + 1)...]), environment: environment, cpus: number("cpus"),
        memoryGiB: number("memory"),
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

let args = CommandLine.arguments.dropFirst()
let supervisor = Supervisor.bundled()
supervisor.sweep()

switch args.first {
case "run":
    let job = parseRun(args.dropFirst())
    await runToEnd {
        // A terminal acts on control bytes; a job must not drive the owner's terminal.
        let filter = isatty(STDOUT_FILENO) == 1 ? OSAllocatedUnfairLock(initialState: TerminalFilter()) : nil
        let outcome = try await supervisor.run(job) { data in
            let shown = filter?.withLock { $0.filter(data) } ?? data
            do { try FileHandle.standardOutput.write(contentsOf: shown) } catch { stopper.stop(code: 128 + SIGPIPE) }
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
            print("\(p.ok ? "ok  " : "FAIL") \(p.kind.rawValue.padding(toLength: 6, withPad: " ", startingAt: 0)) \(p.target) \(p.result)")
        }
        print("listener probes: \(report.listenerProbes)")
        print("vm started in \(String(format: "%.2f", report.startSeconds))s, \(report.outcome)")
        print("leftovers: \(report.leftovers.isEmpty ? "none" : report.leftovers.joined(separator: ", "))")
        print(report.passed ? "PASS" : "FAIL")
        return report.passed ? 0 : 1
    }
default:
    fail(usage)
}
