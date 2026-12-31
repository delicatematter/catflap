import CatflapShared
import Darwin
import Foundation
import Security

/// The isolation check: a probe VM tries the Mac's own addresses on every
/// port the Mac listens on, the gateway, and the usual tricks for reaching
/// local addresses. It passes only if all of them are refused, at least one
/// listener of the Mac was among them, and two public hosts connect. Inside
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
    /// The Mac's addresses times the ports it listens on: the probes the VM
    /// must have run against the Mac's own listeners. 0 if no port is open on
    /// those addresses: then nothing real was refused.
    public var expectedListenerProbes: Int
    /// The Mac's default router was found, so the VM could try it.
    public var foundRouter = true
    public var outcome: Outcome
    /// The macOS probe's, when a macOS base is sealed: its targets start
    /// with `macos/`, and it must have run as many listener probes.
    public var macOutcome: Outcome?
    /// From asking for the VM to the VM running.
    public var startSeconds: Double
    /// Must be empty: nothing of the probe VM's run is left on the Mac.
    public var leftovers: [String]

    public var listenerProbes: Int { listenerProbes(prefix: "") }

    func listenerProbes(prefix: String) -> Int {
        probes.filter {
            $0.kind == .local && $0.target.hasPrefix(prefix + "mac-") && !$0.target.contains(".nip.io")
                && !$0.target.contains("-v6mapped")
        }.count
    }

    public var passed: Bool { failures.isEmpty }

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
        // With a macOS probe too, `macFailures` has said it.
        if expectedListenerProbes == 0 {
            if macOutcome == nil { out.append((.localNetwork, Self.noOpenPort)) }
        } else if listenerProbes != expectedListenerProbes {
            out.append((.localNetwork, "listener probes: \(listenerProbes) of \(expectedListenerProbes)"))
        }
        if !foundRouter { out.append((.localNetwork, "the Mac's router was not found, so not probed")) }
        out += leftovers.map { (.leftovers, "leftover \($0)") }
        return out
    }

    static let noOpenPort = "no open port on this Mac's network addresses, so nothing to test against"

    /// The macOS probe's failures besides its probes' own lines.
    var macFailures: [(category: CheckCategory, line: String)] {
        guard let macOutcome else { return [] }
        var out: [(category: CheckCategory, line: String)] = []
        if macOutcome != .exited(0) { out.append((.sandbox, "macOS probe VM: \(macOutcome)")) }
        if probes.filter({ $0.kind == .public && $0.target.hasPrefix("macos/") }).count < 2 {
            out.append((.internet, "fewer than two macOS public probes"))
        }
        let mac = listenerProbes(prefix: "macos/")
        if expectedListenerProbes == 0 {
            out.append((.localNetwork, Self.noOpenPort))
        } else if mac != expectedListenerProbes {
            out.append((.localNetwork, "macOS listener probes: \(mac) of \(expectedListenerProbes)"))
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

/// A Mac address with the label the check prints instead of it.
struct MacAddress: Equatable {
    var label: String
    var ip: String
}

extension Supervisor {
    /// The probe VM boots like a job VM, scratch disk included, so the devices
    /// it checks are a job's. A small image keeps its prep short.
    static let checkImage = "alpine:3"

    /// What a probe VM is told of the Mac, as shell variables.
    struct ProbeTargets {
        var config: String
        var expectedListenerProbes: Int
        var foundRouter: Bool

        init(
            addresses: [MacAddress] = macAddresses(), router: ([MacAddress]) -> String? = defaultGateway,
            listening: ([String]) -> [UInt16] = listeningPorts
        ) {
            let ports = listening(addresses.map(\.ip))
            // A port open on loopback alone is tried too, and counts for nothing:
            // at the Mac's other addresses the Mac itself refuses it.
            let all = Set(ports).union(listening(["127.0.0.1"])).sorted()
            let router = router(addresses)
            config = """
                addrs=\(shellQuote(addresses.map { "\($0.label)=\($0.ip)" }.joined(separator: ",")))
                ports=\(shellQuote(all.map(String.init).joined(separator: ",")))
                gateway=\(shellQuote(router ?? ""))

                """
            expectedListenerProbes = ports.isEmpty ? 0 : addresses.count * all.count
            foundRouter = router != nil
        }
    }

    public func check() async throws -> CheckReport {
        let targets = ProbeTargets()
        let hostProbes =
            [
                CheckReport.Probe(kind: .host, target: "entitlements", result: signedEntitlements(hostBundle)),
                CheckReport.Probe(kind: .host, target: "links", result: Self.hostLinks(hostBundle)),
                CheckReport.Probe(kind: .app, target: "links", result: Self.appLinks(Bundle.main.executableURL)),
            ]
            + (try await probe())
        let text = Buffer()
        let (outcome, started) = try await runOnBase(
            mode: .check, image: Self.checkImage, setup: nil, config: Data(targets.config.utf8), cpus: 2, memoryGiB: 1,
            diskGiB: 1, bootLimit: { try await Task.sleep(for: .seconds(300)) },
            limit: { try await Task.sleep(for: .seconds(300)) }, lifetime: .seconds(600), output: { text.append($0) })
        let mac = try await macProbe(targets)
        return CheckReport(
            probes: hostProbes + CheckReport.parse(String(decoding: text.data, as: UTF8.self))
                + (mac?.probes ?? []),
            expectedListenerProbes: targets.expectedListenerProbes, foundRouter: targets.foundRouter, outcome: outcome,
            macOutcome: mac?.outcome, startSeconds: started / .seconds(1), leftovers: try await leftovers())
    }

    /// The app's macOS probe script; nil outside the signed app.
    static var macProbeScript: String? {
        try? String(contentsOf: Bundle.main.bundleURL.appending(path: "Contents/Resources/macos-probe.sh"), encoding: .utf8)
    }

    /// The network probes again from a clone of the macOS base. Nil with no
    /// base, or while jobs hold both macOS slots: a third macOS VM cannot
    /// start, and those jobs run on a base that was probed before them.
    func macProbe(
        _ targets: ProbeTargets, script: String? = macProbeScript
    ) async throws -> (probes: [CheckReport.Probe], outcome: Outcome)? {
        let host = host
        let state = try await ask(.ignore) { try await host.macState() }
        guard let build = Self.cloned(state), let script, macSlots.take() else { return nil }
        defer { macSlots.give() }
        return try await macProbe(.mac, build, targets, script)
    }

    private func macProbe(
        _ mode: GuestMode, _ build: String, _ targets: ProbeTargets, _ script: String
    ) async throws -> (probes: [CheckReport.Probe], outcome: Outcome) {
        let text = Buffer()
        let limit: Duration = .seconds(300)
        let request = VMRequest(
            mode: mode, image: build, setup: nil, config: Data((targets.config + script).utf8), cpus: 4, memoryGiB: 8,
            diskGiB: 1, lifetime: limit * 2 + Self.hostMargin)
        guard
            let (outcome, _) = try await runVM(
                UUID(), request, bootLimit: { try await Task.sleep(for: limit) }, limit: { try await Task.sleep(for: limit) },
                output: { text.append($0) })
        else { throw CatflapError("the VM host started no VM") }
        let probes = CheckReport.parse(String(decoding: text.data, as: UTF8.self)).filter { $0.target.hasPrefix("macos/") }
        return (probes, outcome)
    }

    /// Why a new macOS base may take no job: the failing lines of the macOS
    /// probe in a clone of it. Its build holds a macOS slot.
    func newBaseFailures(
        _ build: String, targets: ProbeTargets = ProbeTargets(), script: String? = macProbeScript
    ) async throws -> [String] {
        guard let script else { throw CatflapError("the app has no macOS probe script") }
        let (probes, outcome) = try await macProbe(.macCheck, build, targets, script)
        let report = CheckReport(
            probes: probes, expectedListenerProbes: targets.expectedListenerProbes, outcome: outcome, macOutcome: outcome,
            startSeconds: 0, leftovers: [])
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

/// The Mac's IPv4 addresses other than loopback, labeled by interface.
func macAddresses() -> [MacAddress] {
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0 else { return [] }
    defer { freeifaddrs(head) }
    var out: [MacAddress] = []
    var p = head
    while let ifa = p?.pointee {
        defer { p = ifa.ifa_next }
        guard let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
            ifa.ifa_flags & UInt32(IFF_LOOPBACK) == 0, ifa.ifa_flags & UInt32(IFF_UP) != 0
        else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
        else { continue }
        let name = String(cString: ifa.ifa_name)
        let same = out.filter { $0.label.hasPrefix("mac-\(name)") }.count
        out.append(MacAddress(label: same == 0 ? "mac-\(name)" : "mac-\(name)-\(same + 1)", ip: String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)))
    }
    return out
}

/// Every TCP port that accepts a connection on any of `ips`, found by
/// connecting from the Mac itself. netstat shows nothing inside the App
/// Sandbox, so this is the one way to list listeners from here.
func listeningPorts(on ips: [String]) -> [UInt16] {
    var open = Set<UInt16>()
    for ip in ips {
        var port: UInt32 = 1
        while port <= 65535 {
            // Small batches stay under the default limit of 256 open files.
            let batch = (port..<min(port + 128, 65536)).map { UInt16($0) }
            open.formUnion(connectable(ip: ip, ports: batch))
            port += 128
        }
    }
    return open.sorted()
}

private func connectable(ip: String, ports: [UInt16]) -> [UInt16] {
    var fds: [Int32] = []
    var waiting: [(fd: Int32, port: UInt16)] = []
    var found: [UInt16] = []
    defer { fds.forEach { close($0) } }
    for port in ports {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { continue }
        fds.append(fd)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var sa = sockaddr_in()
        sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sa.sin_family = sa_family_t(AF_INET)
        sa.sin_port = port.bigEndian
        inet_pton(AF_INET, ip, &sa.sin_addr)
        let rc = withUnsafePointer(to: &sa) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if rc == 0 { found.append(port) } else if errno == EINPROGRESS { waiting.append((fd, port)) }
    }
    var pfds = waiting.map { pollfd(fd: $0.fd, events: Int16(POLLOUT), revents: 0) }
    let deadline = Date().addingTimeInterval(1)
    while Date() < deadline, pfds.contains(where: { $0.fd >= 0 }) {
        guard poll(&pfds, nfds_t(pfds.count), 100) > 0 else { continue }
        for i in pfds.indices where pfds[i].fd >= 0 && pfds[i].revents != 0 {
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(pfds[i].fd, SOL_SOCKET, SO_ERROR, &err, &len)
            if err == 0 { found.append(waiting[i].port) }
            pfds[i].fd = -1
        }
    }
    return found
}

/// The Mac's default router. A VPN that takes the default route has none, so
/// then the router of the first interface that has one.
func defaultGateway(_ addresses: [MacAddress]) -> String? {
    let interfaces = addresses.compactMap { $0.label.split(separator: "-").dropFirst().first.map(String.init) }
    return ([[]] + interfaces.map { ["-ifscope", $0] }).lazy.compactMap(gateway).first
}

/// The IPv4 gateway of a default route, from `route`, which works inside the sandbox.
private func gateway(_ scope: [String]) -> String? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/sbin/route")
    p.arguments = ["-n", "get"] + scope + ["default"]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return nil }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
        let f = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        var ip = in_addr()
        if f.count == 2, f[0] == "gateway", inet_pton(AF_INET, f[1], &ip) == 1 { return f[1] }
    }
    return nil
}
