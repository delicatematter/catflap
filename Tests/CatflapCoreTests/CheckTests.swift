import Foundation
import Testing

@testable import CatflapCore

@Suite struct CheckTests {
    let passing = """
        probe local mac-if1:1234 refused
        probe local mac-if1:4321 refused
        probe local gateway:53/udp no-answer
        probe public github.com:443 open
        probe public 1.1.1.1:443 open
        """

    func report(
        _ text: String, listeners: Int = 2, outcome: Outcome = .exited(0), leftovers: [String] = []
    ) -> CheckReport {
        CheckReport(
            probes: CheckReport.parse(text), expectedListenerProbes: listeners, outcome: outcome, startSeconds: 0.1,
            leftovers: leftovers)
    }

    @Test func passesWhenNothingLocalAnswersAndTwoPublicHostsConnect() {
        let r = report(passing)
        #expect(r.probes.count == 5)
        #expect(r.listenerProbes == 2)
        #expect(r.passed)
    }

    @Test func failsWhenAnythingLocalAnswersOrCannotBeTold() {
        for line in [
            "mac-if1:22 open", "mac-if1:22 timeout", "mac-if1.nip.io:22 unresolved", "gateway:53/udp answer",
        ] {
            #expect(!report(passing + "\nprobe local \(line)").passed, "\(line)")
        }
    }

    @Test func failsWithoutTwoPublicHosts() {
        #expect(!report(passing.replacingOccurrences(of: "probe public 1.1.1.1:443 open", with: "")).passed)
        #expect(!report(passing.replacingOccurrences(of: "1.1.1.1:443 open", with: "1.1.1.1:443 timeout")).passed)
    }

    @Test func failsWithoutAListenerOfTheMacToProbe() {
        let noListeners = passing.replacingOccurrences(of: "probe local mac-if1:1234 refused\n", with: "")
            .replacingOccurrences(of: "probe local mac-if1:4321 refused\n", with: "")
        #expect(!report(noListeners, listeners: 0).passed)
        #expect(!report(passing, listeners: 3).passed, "a listener probe the VM did not run")
    }

    @Test func failsWhenTheProbeVMDidNotFinishOrLeftSomething() {
        #expect(!report(passing, outcome: .timedOut).passed)
        #expect(!report(passing, outcome: .exited(125)).passed)
        #expect(!report(passing, leftovers: ["catflap-x"]).passed)
    }

    @Test func ignoresLinesThatAreNotProbes() {
        #expect(report("probe local x\nprobe other a b\nhello").probes.isEmpty)
    }

    @Test func findsAListenerOnTheMac() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var sa = sockaddr_in()
        sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sa.sin_family = sa_family_t(AF_INET)
        sa.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &sa) { p in
            try p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                try #require(bind(fd, $0, len) == 0 && listen(fd, 8) == 0 && getsockname(fd, $0, &len) == 0)
            }
        }
        let port = UInt16(bigEndian: sa.sin_port)
        #expect(listeningPorts(on: ["127.0.0.1"]).contains(port))
    }
}

@Suite struct ConsoleParserTests {
    @Test func takesTheFinalExitLineOutEvenWhenSplitAcrossReads() {
        var p = ConsoleParser()
        var out = p.feed(Data("a\r\nb\ncatflap-ex".utf8))
        out += p.feed(Data("it 3\r\n".utf8))
        out += p.finish()
        #expect(String(decoding: out, as: UTF8.self) == "a\nb\n")
        #expect(p.exitCode == 3)
    }

    @Test func anExitLineWithOutputAfterItIsTheJobsOwnOutput() {
        var p = ConsoleParser()
        var out = p.feed(Data("catflap-exit 0\nmore\ncatflap-exit 9\n".utf8))
        out += p.finish()
        #expect(String(decoding: out, as: UTF8.self) == "catflap-exit 0\nmore\n")
        #expect(p.exitCode == 9)
    }

    @Test func aLineThatOnlyLooksLikeTheExitLineIsOutput() {
        var p = ConsoleParser()
        var out = p.feed(Data("catflap-exit soon\n".utf8))
        out += p.finish()
        #expect(String(decoding: out, as: UTF8.self) == "catflap-exit soon\n")
        #expect(p.exitCode == nil)
    }

    @Test func aMultiMegabyteLineIsPassedOnNotHeld() {
        var p = ConsoleParser()
        let chunk = Data(repeating: UInt8(ascii: "x"), count: 64 * 1024)
        var shown = 0
        for i in 1...64 {
            shown += p.feed(chunk).count
            #expect(shown >= i * chunk.count - 128 * 1024, "held more than 128 KB")
        }
        shown += p.feed(Data("\ncatflap-exit 0\n".utf8)).count
        shown += p.finish().count
        #expect(shown == 64 * chunk.count + 1)
        #expect(p.exitCode == 0)
    }
}
