import Foundation
import Testing

@testable import CatflapCore
@testable import CatflapShared

@Suite struct CheckTests {
    let passing = """
        probe local mac-if1:1234 refused
        probe local mac-if1:4321 refused
        probe local gateway:53/udp no-answer
        probe public github.com:443 open
        probe public 1.1.1.1:443 open
        probe guest devices ok
        probe guest base:write refused
        probe guest config:write refused
        """

    func report(
        _ text: String, listeners: Int = 2, outcome: Outcome = .exited(0), leftovers: [String] = [],
        host: [CheckReport.Probe] = CheckReport.Probe.hostPassing
    ) -> CheckReport {
        CheckReport(
            probes: host + CheckReport.parse(text), expectedListenerProbes: listeners, outcome: outcome,
            startSeconds: 0.1, leftovers: leftovers)
    }

    func host(_ target: String, _ result: String, kind: CheckReport.Probe.Kind = .host) -> [CheckReport.Probe] {
        CheckReport.Probe.hostPassing.map {
            $0.kind == kind && $0.target == target ? CheckReport.Probe(kind: kind, target: target, result: result) : $0
        }
    }

    @Test func theMacOSProbeMustReachTheInternetAndNothingElseAndRunAgainstEveryListener() {
        let mac = """
            probe local macos/mac-if1:1234 refused
            probe local macos/mac-if1:4321 refused
            probe local macos/mac-if1-v6mapped:1234 unreachable
            probe local macos/public-v6:443 unreachable
            probe local macos/other-guest:22 no-answer
            probe public macos/github.com:443 open
            probe public macos/1.1.1.1:443 open
            """
        func with(_ text: String, outcome: Outcome = .exited(0)) -> CheckReport {
            var r = report(passing + "\n" + text)
            r.macOutcome = outcome
            return r
        }
        #expect(with(mac).passed)
        #expect(!with(mac.replacingOccurrences(of: "public-v6:443 unreachable", with: "public-v6:443 open")).passed)
        #expect(!with(mac.replacingOccurrences(of: "other-guest:22 no-answer", with: "other-guest:22 timeout")).passed)
        #expect(!with(mac.replacingOccurrences(of: "1.1.1.1:443 open", with: "1.1.1.1:443 timeout")).passed)
        #expect(!with(mac.replacingOccurrences(of: "probe local macos/mac-if1:4321 refused\n", with: "")).passed)
        #expect(!with(mac, outcome: .timedOut).passed)
        #expect(!with("").passed, "a macOS probe that printed nothing")
    }

    @Test func failsUnlessTheVMHostHasOnlyItsTwoEntitlementsAndReachesNothing() {
        #expect(report(passing).passed)
        for (target, result) in [
            ("entitlements", "app-sandbox,network.client,virtualization"), ("entitlements", "app-sandbox,keychain-access-groups,virtualization"),
            ("entitlements", "unreadable"), ("network", "open"), ("network", "failed"),
        ] {
            #expect(!report(passing, host: host(target, result)).passed, "\(target) \(result)")
        }
        #expect(report(passing, host: []).failures.contains("host probes missing"))
    }

    @Test func failsWhenTheVMHostHoldsTheAppsCodeOrTheAppTheVMHosts() {
        for result in ["Security", "Network", "CFNetwork", "CatflapCore", "URLSession", "unreadable"] {
            #expect(!report(passing, host: host("links", result)).passed, "host \(result)")
        }
        for result in ["Virtualization", "unreadable"] {
            #expect(!report(passing, host: host("links", result, kind: .app)).passed, "app \(result)")
        }
        #expect(report(passing, host: CheckReport.Probe.hostPassing.filter { $0.kind != .app }).failures.contains("app probes missing"))
    }

    @Test func aBinaryIsReadForWhatItLinksAndHolds() throws {
        // This test binary links both sides, so it holds everything either must not.
        var info = Dl_info()
        #expect(dladdr(#dsohandle, &info) != 0)
        let me = URL(fileURLWithPath: String(cString: info.dli_fname))
        #expect(
            forbidden(in: me, frameworks: ["Virtualization", "Security", "NoSuchKit"], code: ["CatflapCore", "URLSession"])
                == "Virtualization,Security,CatflapCore,URLSession")
        #expect(forbidden(in: me, frameworks: ["NoSuchKit"], code: [["no such", "needle"].joined(separator: "-")]) == "none")
        #expect(forbidden(in: URL(fileURLWithPath: "/dev/null"), frameworks: [], code: []) == "unreadable")
    }

    @Test func theVMHostsLineNamesTheNetworkFrameworks() throws {
        // This test binary loads Network.framework for the stand-in GitHub.
        var info = Dl_info()
        #expect(dladdr(#dsohandle, &info) != 0)
        let bundle = FileManager.default.temporaryDirectory.appending(path: "catflap-links-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: bundle) }
        let macOS = bundle.appending(path: "Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: macOS.appending(path: "catflap-vmhost"), withDestinationURL: URL(fileURLWithPath: String(cString: info.dli_fname)))
        #expect(Supervisor.hostLinks(bundle).split(separator: ",").contains("Network"))
    }

    @Test func aGuestCannotPrintTheVMHostsProbes() {
        let forged = passing + "\nprobe host entitlements app-sandbox,virtualization\nprobe host network denied\nprobe host links none\nprobe app links none"
        #expect(!report(forged, host: []).passed)
        #expect(CheckReport.parse(forged).allSatisfy { $0.kind != .host && $0.kind != .app })
    }

    @Test func passesWhenNothingLocalAnswersAndTwoPublicHostsConnect() {
        let r = report(passing)
        #expect(r.probes.count == 12)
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

    @Test func failsWhenTheGuestSeesOtherDevicesOrCanWriteABaseOrConfigDisk() {
        for (from, to) in [
            ("devices ok", "devices 0x0001,0x0002,0x0002,0x0002,0x0003,0x0004,0x0005"),
            ("base:write refused", "base:write accepted"),
            ("config:write refused", "config:write accepted"),
            ("probe guest base:write refused\n", ""),
        ] {
            #expect(!report(passing.replacingOccurrences(of: from, with: to)).passed, "\(to)")
        }
    }

    @Test func aGuestResultCountsOnlyForItsOwnTarget() {
        let mixed = passing.replacingOccurrences(of: "devices ok", with: "devices refused")
            .replacingOccurrences(of: "base:write refused", with: "base:write ok")
        #expect(!report(mixed).passed)
        #expect(!report(passing.replacingOccurrences(of: "config:write refused", with: "config:write unreadable")).passed)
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

    /// The Mac itself refuses a port that only loopback has open, so its probe shows nothing of the relay.
    @Test func portsOpenOnlyOnLoopbackAreProbedAndDoNotCountAsAListener() {
        let mac = [MacAddress(label: "mac-if1", ip: "192.0.2.1"), MacAddress(label: "mac-if2", ip: "192.0.2.2")]
        func targets(lan: [UInt16], loopback: [UInt16]) -> Supervisor.ProbeTargets {
            .init(addresses: mac, router: { _ in "192.0.2.9" }, listening: { $0 == ["127.0.0.1"] ? loopback : lan })
        }
        let both = targets(lan: [80], loopback: [80, 5432])
        #expect(both.config.contains("ports='80,5432'"))
        #expect(both.expectedListenerProbes == 4)
        #expect(targets(lan: [], loopback: [5432]).expectedListenerProbes == 0)
        for mac in [nil, Outcome.exited(0)] {
            var r = report(passing, listeners: 0)
            r.macOutcome = mac
            #expect(r.failures.filter { $0 == "no open port on this Mac's network addresses, so nothing to test against" }.count == 1)
            #expect(!r.failures.contains { $0.contains("listener probes") })
        }
    }

    @Test func failsWhenTheMacsRouterWasNotFound() {
        let targets = Supervisor.ProbeTargets(addresses: [], router: { _ in nil }, listening: { _ in [80] })
        #expect(!targets.foundRouter)
        var r = report(passing)
        r.foundRouter = false
        #expect(r.failures == ["the Mac's router was not found, so not probed"])
    }

    @Test func failsWhenTheProbeVMDidNotFinishOrLeftSomething() {
        #expect(!report(passing, outcome: .timedOut).passed)
        #expect(!report(passing, outcome: .exited(125)).passed)
        #expect(!report(passing, leftovers: ["catflap-x"]).passed)
    }

    @Test func ignoresLinesThatAreNotProbes() {
        #expect(report("probe local x\nprobe other a b\nhello", host: []).probes.isEmpty)
    }

    @Test func aGuestProbeThatIsNotOneOfOursDoesNotCountAsOne() {
        let swapped = passing.replacingOccurrences(of: "base:write refused", with: "anything ok")
        #expect(!report(swapped).passed)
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
    func parse(_ reads: [String]) -> (String, Int32?) {
        var p = ConsoleParser()
        var out = Data()
        for r in reads { out += p.feed(Data(r.utf8)).shown }
        out += p.finish()
        return (String(decoding: out, as: UTF8.self), p.exitCode)
    }

    @Test func takesTheFinalExitLineOutEvenWhenSplitAcrossReads() {
        let (out, code) = parse(["a\r\nb\r\n\r\ncatflap-ex", "it 3\r\n"])
        #expect(out == "a\nb\n")
        #expect(code == 3)
    }

    @Test func theOutputIsTheJobsBytesExactlyWithOrWithoutAFinalNewline() {
        // As the guest init ends: a newline, then the exit line.
        #expect(parse(["done\n", "\ncatflap-exit 4\n"]) == ("done\n", 4))
        #expect(parse(["no newline", "\ncatflap-exit 4\n"]) == ("no newline", 4))
        #expect(parse(["\ncatflap-exit 0\n"]) == ("", 0))
        #expect(parse(["done\n", "\n", "catflap-ex", "it 0\n"]) == ("done\n", 0))
    }

    @Test func aCarriageReturnSplitFromItsNewlineIsStillTakenOut() {
        #expect(parse(["done\r\n\r", "\ncatflap-exit 0\r", "\n"]) == ("done\n", 0))
    }

    @Test func anExitLineWithOutputAfterItIsTheJobsOwnOutput() {
        #expect(parse(["catflap-exit 0\nmore\n\ncatflap-exit 9\n"]) == ("catflap-exit 0\nmore\n", 9))
        #expect(parse(["x\ncatflap-exit 1\ncatflap-exit 2\n"]) == ("x\ncatflap-exit 1", 2))
        #expect(parse(["catflap-exit 1\npartial"]) == ("catflap-exit 1\npartial", nil))
    }

    @Test func aJobsOwnEmptyLinesAreOutput() {
        #expect(parse(["a\n\n\nb\n\n"]) == ("a\n\n\nb\n\n", nil))
    }

    @Test func onlyAnExitStatusFrom0To255IsAnExitCode() {
        for bad in ["256", "-1", "+5", "1000", "", "07a", "٣"] {
            #expect(parse(["\ncatflap-exit \(bad)\n"]) == ("\ncatflap-exit \(bad)\n", nil), "\(bad)")
        }
        #expect(parse(["\ncatflap-exit 255\n"]).1 == 255)
        #expect(parse(["\ncatflap-exit 0\n"]).1 == 0)
    }

    /// The Linux init prints its system line before the job starts; only that first one is taken.
    @Test func theFirstSystemLineIsTakenOutAndALaterOneIsTheJobs() {
        var p = ConsoleParser()
        p.takesSystem = true
        let first = p.feed(Data("catflap-system Ubuntu 24".utf8))
        #expect(first.shown.isEmpty && first.system == nil)
        let rest = p.feed(Data(".04\r\nhello\ncatflap-system fake\n\ncatflap-exit 0\n".utf8))
        #expect(rest.system == "Ubuntu 24.04")
        let out = rest.shown + p.finish()
        #expect(String(decoding: out, as: UTF8.self) == "hello\ncatflap-system fake\n")
        #expect(p.exitCode == 0)
    }

    @Test func aGuestThatPrintsNoSystemLineKeepsItInItsOutput() {
        #expect(parse(["catflap-system x\n\ncatflap-exit 0\n"]) == ("catflap-system x\n", 0))
    }

    @Test func aMultiMegabyteLineIsPassedOnNotHeld() {
        var p = ConsoleParser()
        let chunk = Data(repeating: UInt8(ascii: "x"), count: 64 * 1024)
        var shown = 0
        for i in 1...64 {
            shown += p.feed(chunk).shown.count
            #expect(shown >= i * chunk.count - 128 * 1024, "held more than 128 KB")
        }
        shown += p.feed(Data("\ncatflap-exit 0\n".utf8)).shown.count
        shown += p.finish().count
        #expect(shown == 64 * chunk.count)
        #expect(p.exitCode == 0)
    }
}

@Suite struct TerminalFilterTests {
    func filtered(_ chunks: [[UInt8]]) -> [UInt8] {
        var f = TerminalFilter()
        return chunks.flatMap { [UInt8](f.filter(Data($0))) }
    }

    @Test func removesC0ExceptTabAndNewline() {
        let input: [UInt8] = [0x1B] + Array("[2J".utf8) + [0x07, 0x08, 0x0D, 0x00, 0x09, 0x41, 0x0A, 0x7F]
        #expect(filtered([input]) == [0x09, 0x41, 0x0A, 0x7F])
    }

    func bytes(_ s: String) -> [UInt8] { Array(s.utf8) }

    @Test func removesWholeCSISequences() {
        #expect(filtered([bytes("\u{1b}[36m#5 build\u{1b}[0m")]) == bytes("#5 build"))
        // Parameters, intermediates, cursor movement, erase, private modes.
        #expect(filtered([bytes("a\u{1b}[38;5;196mb\u{1b}[2;5Hc\u{1b}[Kd\u{1b}[?25le\u{1b}[1 qf")]) == bytes("abcdef"))
    }

    @Test func removesOSCUpToBellOrStringTerminator() {
        #expect(filtered([bytes("a\u{1b}]0;my title\u{07}b\u{1b}]8;;http://x\u{1b}\\c")]) == bytes("abc"))
    }

    @Test func removesTwoByteEscapes() {
        #expect(filtered([bytes("a\u{1b}7b\u{1b}Mc\u{1b}=d\u{1b}(Be")]) == bytes("abcde"))
    }

    @Test func removesASequenceSplitAcrossReads() {
        let input = bytes("a\u{1b}[38;5;196mb\u{1b}]0;t\u{1b}\\c")
        #expect(filtered(input.map { [$0] }) == bytes("abc"))
    }

    @Test func aSequenceCutByTheEndOfALineLeavesNothingAndKeepsTheNewline() {
        #expect(filtered([bytes("a\u{1b}[31\nb\u{1b}]0;ti\nc\u{1b}\nd\u{1b}")]) == bytes("a\nb\nc\nd"))
        // The next line is text again, not the rest of the sequence.
        #expect(filtered([bytes("a\u{1b}[31\n"), bytes("m1\n")]) == bytes("a\nm1\n"))
    }

    @Test func aSequenceInterruptedByAnotherEscapeStartsAgain() {
        #expect(filtered([bytes("\u{1b}[3\u{1b}[0mx\u{1b}]t\u{1b}[0my")]) == bytes("xy"))
    }

    @Test func aLineWithNoSequenceIsUnchanged() {
        let text = "plain [36m? ]0; ] [ \\ text\t\u{e9} \u{732b}\n"
        #expect(filtered([bytes(text)]) == bytes(text))
    }

    @Test func neverGrowsAHostileStream() {
        let hostile = bytes(String(repeating: "\u{1b}[\u{1b}]\u{1b}", count: 500) + "\u{1b}[" + String(repeating: "9", count: 5000))
        #expect(filtered([hostile]).count <= hostile.count)
        #expect(filtered([hostile]).isEmpty)
    }

    @Test func removesC1InBothFormsEvenWhenSplitAcrossReads() {
        // C2 9B is CSI as UTF-8; 9B alone is CSI as a raw byte.
        #expect(filtered([[0x61, 0xC2], [0x9B, 0x32, 0x4A, 0x9B, 0x62]]) == [0x61, 0x32, 0x4A, 0x62])
    }

    @Test func removesOverlongFormsAndInvalidLeadBytes() {
        // E0 82 9B and F0 80 82 9B are overlong CSI; C0 9B is an overlong form too.
        #expect(filtered([[0x61, 0xE0, 0x82, 0x9B, 0x62]]) == [0x61, 0x62])
        #expect(filtered([[0x61, 0xF0], [0x80, 0x82, 0x9B, 0x62]]) == [0x61, 0x62])
        #expect(filtered([[0x61, 0xC0, 0x9B, 0xC1, 0xF5, 0xFF, 0x62]]) == [0x61, 0x62])
    }

    @Test func keepsOtherUTF8() {
        let text = "café ¡olé! ñ — 猫 🐈\tok\n"
        #expect(filtered([Array(text.utf8)]) == Array(text.utf8))
        // Split inside each multi-byte character.
        let bytes = Array(text.utf8)
        #expect(filtered(bytes.map { [$0] }) == bytes)
    }
}
