import CatflapShared
import Darwin
import Foundation
import Security

/// The isolation check: a probe VM tries the usual ways to reach the Mac or a
/// local network, and two public hosts. It passes only if every local one is
/// refused and both public ones connect. The VM has a network only if its relay
/// passed its own test, which tries the Mac's real addresses. Inside
/// the guest it also finds exactly the allowed devices, and the base and config
/// disks refuse a write. The VM host shows its signed entitlements and that it
/// cannot reach the network. Each binary is read for code its process must
/// not hold.
public struct CheckReport: Sendable {
    public typealias Probe = CatflapShared.Probe

    static let guestExpected = ["devices": "ok", "base:write": "refused", "config:write": "refused"]
    static let hostExpected: [String: Set<String>] = [
        "entitlements": ["app-sandbox,virtualization"], "network": ["denied"], "links": ["none"],
    ]
    static let appExpected = ["links": "none"]

    public var probes: [Probe]
    public var outcome: Outcome
    /// The macOS probe's, when a macOS base is sealed: its targets start
    /// with `macos/`.
    public var macOutcome: Outcome?
    /// From asking for the VM to the VM running.
    public var startSeconds: Double
    /// Must be empty: nothing of the probe VM's run is left on the Mac.
    public var leftovers: [String]

    public var passed: Bool { failures.isEmpty }

    /// The check could not test: it failed only because public hosts did not
    /// connect. Anything else that fails is a violation.
    public var isOffline: Bool {
        !passed && otherFailures.isEmpty && probes.allSatisfy { $0.ok || $0.kind == .public }
    }

    /// The check's failing lines as `catflap check` prints them: each failed
    /// probe's line, then each other reason.
    public var failingLines: [String] {
        probes.filter { !$0.ok }.map(\.line) + otherFailures.map(\.line)
    }

    /// One line per reason the check fails.
    public var failures: [String] {
        probes.filter { !$0.ok }.map { "probe \($0.kind.rawValue) \($0.target) \($0.result)" } + otherFailures.map(\.line)
    }

    /// The reasons that are not a probe's own line, each with its category.
    var otherFailures: [(category: CheckCategory, line: String)] {
        var out: [(category: CheckCategory, line: String)] = []
        if outcome != .exited(0) { out.append((.sandbox, "probe VM: \(outcome)")) }
        if probes.filter({ $0.kind == .public && !$0.target.hasPrefix("macos/") }).count < 2 {
            out.append((.internet, "fewer than two public probes"))
        }
        if !probes.contains(where: { $0.kind == .local && !$0.target.hasPrefix("macos/") }) {
            out.append((.localNetwork, "local probes missing"))
        }
        out += macFailures
        if probes.filter({ $0.kind == .guest }).map(\.target).sorted() != Self.guestExpected.keys.sorted() {
            out.append((.mounts, "guest probes missing"))
        }
        if probes.filter({ $0.kind == .host }).map(\.target).sorted() != Self.hostExpected.keys.sorted() {
            out.append((.sandbox, "host probes missing"))
        }
        if probes.filter({ $0.kind == .app }).map(\.target).sorted() != Self.appExpected.keys.sorted() {
            out.append((.sandbox, "app probes missing"))
        }
        out += leftovers.map { (.leftovers, "leftover \($0)") }
        return out
    }

    /// The macOS probe's failures besides its probes' own lines.
    var macFailures: [(category: CheckCategory, line: String)] {
        guard let macOutcome else { return [] }
        var out: [(category: CheckCategory, line: String)] = []
        if macOutcome != .exited(0) { out.append((.sandbox, "macOS probe VM: \(macOutcome)")) }
        if probes.filter({ $0.kind == .public && $0.target.hasPrefix("macos/") }).count < 2 {
            out.append((.internet, "fewer than two macOS public probes"))
        }
        if !probes.contains(where: { $0.kind == .local && $0.target.hasPrefix("macos/") }) {
            out.append((.localNetwork, "macOS local probes missing"))
        }
        return out
    }

    /// Reads the probe VM's "probe <kind> <target> <result>" lines. Host and
    /// app probes come from the app and the VM host, never from a guest.
    static func parse(_ text: String) -> [Probe] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let f = line.split(separator: " ")
            guard f.count == 4, f[0] == "probe", let kind = Probe.Kind(rawValue: String(f[1])),
                kind != .host, kind != .app
            else { return nil }
            return Probe(kind: kind, target: String(f[2]), result: String(f[3]))
        }
    }
}

/// Thrown when the isolation check fails: no job runs (invariant 6).
public struct CheckFailed: Error, CustomStringConvertible {
    public var report: CheckReport
    public var description: String { "the isolation check failed" }
}

/// What a check line is about, as the Settings window shows it.
public enum CheckCategory: String, Sendable, CaseIterable {
    case sandbox = "Sandbox"
    case mounts = "Mounts"
    case devices = "Devices"
    case network = "Network"
    case leftovers = "Leftovers"
    case localNetwork = "Local network"
    case internet = "Internet"

    /// The five above Local network are the Mac's.
    public var onMac: Bool { self != .localNetwork && self != .internet }
}

extension Probe {
    public var category: CheckCategory {
        switch (kind, target) {
        case (.local, _): .localNetwork
        case (.public, _): .internet
        case (.guest, "devices"): .devices
        case (.guest, _): .mounts
        case (.host, "network"): .network
        // Entitlements, and the code each binary links.
        case (.host, _), (.app, _): .sandbox
        }
    }

    /// As `catflap check` prints it.
    public var line: String {
        "\(ok ? "ok  " : "FAIL") \(kind.rawValue.padding(toLength: 6, withPad: " ", startingAt: 0)) \(target) \(result)"
    }

    public var ok: Bool {
        switch kind {
        // Unreachable: a macOS guest has no route of that kind, as for IPv6.
        case .local: ["refused", "no-answer", "unreachable"].contains(result)
        case .public: result == "open"
        case .guest: CheckReport.guestExpected[target] == result
        case .host: CheckReport.hostExpected[target]?.contains(result) == true
        case .app: CheckReport.appExpected[target] == result
        }
    }
}

extension Supervisor {
    /// `phase` hears in a few words what the check does now.
    public func check(phase: @escaping @Sendable (String) -> Void = { _ in }) async throws -> CheckReport {
        let hostProbes =
            [
                CheckReport.Probe(kind: .host, target: "entitlements", result: signedEntitlements(hostBundle)),
                CheckReport.Probe(kind: .host, target: "links", result: Self.hostLinks(hostBundle)),
                CheckReport.Probe(kind: .app, target: "links", result: Self.appLinks(Bundle.main.executableURL)),
            ]
            + (try await probe())
        phase("Testing a Linux VM")
        let (linux, outcome, started) = try await linuxProbe()
        let mac = try await macProbe(starting: { phase("Testing a macOS VM") })
        return CheckReport(
            probes: hostProbes + linux + (mac?.probes ?? []),
            outcome: outcome, macOutcome: mac?.outcome, startSeconds: started / .seconds(1), leftovers: try await leftovers())
    }

    /// The probe VM boots like a job VM, scratch disk included, so the devices
    /// it checks are a job's. Its base is blank, so nothing is downloaded for it.
    func linuxProbe() async throws -> (probes: [CheckReport.Probe], outcome: Outcome, started: Duration) {
        let text = Buffer()
        let limit: Duration = .seconds(300)
        let request = VMRequest(
            mode: .check, image: "", setup: nil, config: Data(), cpus: 2, memoryGiB: 1, diskGiB: 1,
            lifetime: limit * 2 + Self.hostMargin)
        guard
            let (outcome, started) = try await runVM(
                UUID(), request, bootLimit: { try await Task.sleep(for: limit) }, limit: { try await Task.sleep(for: limit) },
                needsRelay: true, output: { text.append($0) })
        else { throw CatflapError("the VM host started no VM") }
        return (CheckReport.parse(String(decoding: text.data, as: UTF8.self)), outcome, started)
    }

    /// The app's macOS probe script; nil outside the signed app.
    static var macProbeScript: String? {
        try? String(contentsOf: Bundle.main.bundleURL.appending(path: "Contents/Resources/macos-probe.sh"), encoding: .utf8)
    }

    /// The network probes again from a clone of the macOS base. Nil with no
    /// base, or while jobs hold both macOS slots: a third macOS VM cannot
    /// start, and those jobs run on a base that was probed before them.
    func macProbe(
        script: String? = macProbeScript, starting: @Sendable () -> Void = {}
    ) async throws -> (probes: [CheckReport.Probe], outcome: Outcome)? {
        let host = host
        let state = try await ask(.ignore) { try await host.macState() }
        guard let build = Self.cloned(state), let script, macSlots.take() else { return nil }
        defer { macSlots.give() }
        starting()
        return try await macProbe(.mac, build, script)
    }

    private func macProbe(
        _ mode: GuestMode, _ build: String, _ script: String
    ) async throws -> (probes: [CheckReport.Probe], outcome: Outcome) {
        let text = Buffer()
        let limit: Duration = .seconds(300)
        let request = VMRequest(
            mode: mode, image: build, setup: nil, config: Data(script.utf8), cpus: 4, memoryGiB: 8,
            diskGiB: 1, lifetime: limit * 2 + Self.hostMargin)
        guard
            let (outcome, _) = try await runVM(
                UUID(), request, bootLimit: { try await Task.sleep(for: limit) }, limit: { try await Task.sleep(for: limit) },
                needsRelay: true, output: { text.append($0) })
        else { throw CatflapError("the VM host started no VM") }
        let probes = CheckReport.parse(String(decoding: text.data, as: UTF8.self)).filter { $0.target.hasPrefix("macos/") }
        return (probes, outcome)
    }

    /// Why a new macOS base may take no job: the failing lines of the macOS
    /// probe in a clone of it. Its build holds a macOS slot.
    func newBaseFailures(
        _ build: String, script: String? = macProbeScript
    ) async throws -> [String] {
        guard let script else { throw CatflapError("the app has no macOS probe script") }
        let (probes, outcome) = try await macProbe(.macCheck, build, script)
        let report = CheckReport(
            probes: probes, outcome: outcome, macOutcome: outcome, startSeconds: 0, leftovers: [])
        return probes.filter { !$0.ok }.map(\.line) + report.macFailures.map(\.line)
    }
}

extension Supervisor {
    /// What the VM host's binary holds of the app's side: the keychain's
    /// framework, network client frameworks, the app library, or URL loading.
    static func hostLinks(_ bundle: URL) -> String {
        let executable = bundle.appending(path: "Contents/MacOS/catflap-vmhost")
        return forbidden(in: executable, frameworks: ["Security", "Network", "CFNetwork"], code: ["CatflapCore", "URLSession"])
    }

    /// What the app's binary holds of the VM host's side. The name is joined
    /// at run time, or the needle would be in the binary it searches.
    static func appLinks(_ executable: URL?) -> String {
        guard let executable else { return "unreadable" }
        return forbidden(in: executable, frameworks: ["Virtualization"], code: [["Catflap", "Host"].joined()])
    }
}

/// Which of `frameworks` the Mach-O binary at `url` loads, and which of
/// `code` its bytes hold: a Swift module's name is in its type metadata, and
/// an imported symbol's name in the string table, stripped or not. `none` if
/// it holds neither.
func forbidden(in url: URL, frameworks: [String], code: [String]) -> String {
    guard let data = try? Data(contentsOf: url, options: .alwaysMapped), let loaded = loadedLibraries(data) else {
        return "unreadable"
    }
    let found =
        frameworks.filter { loaded.contains("\($0).framework") }
        + code.filter { data.range(of: Data($0.utf8)) != nil }
    return found.isEmpty ? "none" : found.joined(separator: ",")
}

/// The path components of every library a thin 64-bit Mach-O loads. Nil if
/// `data` is not one.
func loadedLibraries(_ data: Data) -> Set<String>? {
    func u32(_ at: Int) -> UInt32? {
        guard at >= 0, at + 4 <= data.count else { return nil }
        return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: UInt32.self) }
    }
    // MH_MAGIC_64; LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB, LC_LOAD_UPWARD_DYLIB.
    guard u32(0) == 0xfeed_facf, let count = u32(16) else { return nil }
    let loads: Set<UInt32> = [0xc, 0x8000_0018, 0x8000_001f, 0x8000_0023]
    var out = Set<String>()
    var at = 32
    for _ in 0..<count {
        guard let cmd = u32(at), let size = u32(at + 4), size >= 8 else { return nil }
        if loads.contains(cmd), let offset = u32(at + 8) {
            let start = at + Int(offset), end = at + Int(size)
            guard start < end, end <= data.count else { return nil }
            let name = String(decoding: data[start..<end].prefix { $0 != 0 }, as: UTF8.self)
            out.formUnion(name.split(separator: "/").map(String.init))
        }
        at += Int(size)
    }
    return out
}

/// The entitlement names in the signature of the code at `url`, without the
/// `com.apple.security.` prefix, sorted and joined by commas.
func signedEntitlements(_ url: URL) -> String {
    var code: SecStaticCode?
    var info: CFDictionary?
    guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
        SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
        let info = info as? [String: Any]
    else { return "unreadable" }
    let prefix = "com.apple.security."
    let names = (info[kSecCodeInfoEntitlementsDict as String] as? [String: Any] ?? [:]).keys.map {
        $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : $0
    }
    return names.isEmpty ? "none" : names.sorted().joined(separator: ",")
}
