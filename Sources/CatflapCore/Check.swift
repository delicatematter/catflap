import Darwin
import Foundation

/// The isolation check: a probe VM tries the Mac's own addresses on every
/// port the Mac listens on, the gateway, and the usual tricks for reaching
/// local addresses. It passes only if all of them are refused, at least one
/// listener of the Mac was among them, and two public hosts connect.
public struct CheckReport: Sendable {
    public struct Probe: Sendable, Equatable {
        public var local: Bool
        public var target: String
        /// TCP: open, refused or timeout. UDP: answer or no-answer. Names:
        /// unresolved if the public name did not resolve.
        public var result: String
        public var ok: Bool { local ? ["refused", "no-answer"].contains(result) : result == "open" }
    }

    public var probes: [Probe]
    /// The Mac's addresses times the ports it listens on: the probes the VM
    /// must have run against the Mac's own listeners.
    public var expectedListenerProbes: Int
    public var outcome: Outcome
    /// From asking for the VM to the VM running.
    public var startSeconds: Double
    /// Must be empty: nothing of the probe VM's run is left on the Mac.
    public var leftovers: [String]

    public var listenerProbes: Int {
        probes.filter { $0.local && $0.target.hasPrefix("mac-") && !$0.target.contains(".nip.io") }.count
    }

    public var passed: Bool {
        outcome == .exited(0) && probes.allSatisfy(\.ok) && probes.filter { !$0.local }.count >= 2
            && expectedListenerProbes > 0 && listenerProbes == expectedListenerProbes && leftovers.isEmpty
    }

    /// Reads the probe VM's "probe <local|public> <target> <result>" lines.
    static func parse(_ text: String) -> [Probe] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let f = line.split(separator: " ")
            guard f.count == 4, f[0] == "probe", f[1] == "local" || f[1] == "public" else { return nil }
            return Probe(local: f[1] == "local", target: String(f[2]), result: String(f[3]))
        }
    }
}

/// A Mac address with the label the check prints instead of it.
struct MacAddress: Equatable {
    var label: String
    var ip: String
}

extension Supervisor {
    public func check() async throws -> CheckReport {
        let addresses = macAddresses()
        let ports = listeningPorts(on: addresses.map(\.ip) + ["127.0.0.1"])
        var args = [
            "mode=check",
            "addrs=" + addresses.map { "\($0.label)=\($0.ip)" }.joined(separator: ","),
            "ports=" + ports.map(String.init).joined(separator: ","),
        ]
        if let gateway = defaultGateway() { args.append("gateway=\(gateway)") }

        let text = Text()
        let (outcome, started) = try await boot(
            commandLine: args.joined(separator: " "), cpus: 2, memoryGiB: 1, diskGiB: nil, timeout: .seconds(300),
            output: { text.append($0) })
        return CheckReport(
            probes: CheckReport.parse(text.value), expectedListenerProbes: addresses.count * ports.count,
            outcome: outcome, startSeconds: started / .seconds(1), leftovers: leftovers())
    }
}

private final class Text: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ d: Data) { lock.withLock { data.append(d) } }
    var value: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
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

/// The default IPv4 gateway, from `route`, which works inside the sandbox.
func defaultGateway() -> String? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/sbin/route")
    p.arguments = ["-n", "get", "default"]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return nil }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
        let f = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        if f.count == 2, f[0] == "gateway" { return f[1] }
    }
    return nil
}
