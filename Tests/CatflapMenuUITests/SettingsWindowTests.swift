import AppKit
import Foundation
import Testing

@testable import CatflapCore
@testable import CatflapMenuUI
@testable import CatflapShared

/// The parts of a menu bar these tests do not touch: each throws or answers empty.
private struct NoHost: VMHost {
    func boot(_ id: UUID, _ request: VMRequest, network: FileHandle, console: FileHandle) async throws -> Booted {
        throw CatflapError("no host here")
    }
    func wait(_ id: UUID) async throws -> Bool { true }
    func requestStop(_ id: UUID) async throws -> Bool { false }
    func finish(_ id: UUID, keepBase: Bool) async throws -> Bool { false }
    func leftovers() async throws -> [String] { [] }
    func probe() async throws -> [Probe] { [] }
    func usage() async throws -> [UUID: VMUsage] { [:] }
    func ping() async throws {}
    func abandon() {}
    func macState() async throws -> MacState { MacState() }
    func macReceive(build: String, size: Int64, from: FileHandle) async throws {}
    func macReceiveXcode(build: String, version: String, from: FileHandle) async throws {}
    func macKeep(base: String?, image: String?) async throws {}
}

private final class NoToken: TokenStore, @unchecked Sendable {
    func token() throws -> String? { nil }
    func set(_ input: Data) throws {}
    func remove() throws -> Bool { false }
}

private struct NoLogin: LoginSwitch {
    var state: LoginState { .off }
    func set(_ on: Bool) throws {}
}

private struct NoNotifier: JobNotifier {
    func permission() async -> NotificationPermission { .allowed }
    func ask() async throws -> Bool { true }
    func post(_ body: String) async throws {}
    func openSettings() {}
}

@MainActor private struct Bar {
    let root = FileManager.default.temporaryDirectory.appending(path: "catflap-ui-test-\(UUID().uuidString)")
    let bar: MenuBar<ContinuousClock>

    init() throws {
        let file = SettingsFile(url: root.appending(path: "settings.json"))
        try file.save(Settings(image: "alpine:3", command: ["true"], cpus: 3, memoryGiB: 5, diskGiB: 1, maxVMs: 2))
        bar = MenuBar(
            .init(
                supervisor: Supervisor(host: NoHost(), relay: root, hostBundle: root, grace: { try await Task.sleep(for: $0) }),
                clock: ContinuousClock(), check: { throw CatflapError("no check here") },
                makeScheduler: { _, _, _, _, _, _ in throw CatflapError("no scheduler here") },
                loadSetup: { _ in throw CatflapError("no setup scripts here") }, settingsFile: file, token: NoToken(),
                login: NoLogin(), notifier: NoNotifier(), relaunch: { _ in }, hostCores: 16))
    }

    func shutDown() async {
        await bar.quit(within: .seconds(30))
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor @Suite(.serialized) struct SettingsWindowTests {
    @Test func theSettingsWindowOpensAtOneWidthAsTallAsItsContent() async throws {
        let b = try Bar()
        let window = Windows().settings(b.bar)
        let content = try #require(window.contentView)
        #expect(content.frame.width == 480)
        #expect(abs(content.frame.height - content.fittingSize.height) < 1, "the window rounds to whole points")
        #expect(content.frame.height <= 760, "past that the form scrolls")
        #expect(!window.styleMask.contains(.resizable))
        #expect(window.level == .floating, "above other windows until closed")
        window.close()
        await b.shutDown()
    }

    @Test func theSettingsWindowClosesWhenASaveWorks() async throws {
        let b = try Bar()
        let window = Windows().settings(b.bar)
        var form = b.bar.form()
        form.cpus = 2
        try await b.bar.save(form)
        #expect(window.contentViewController == nil, "a closed window drops its view")
        await b.shutDown()
    }
}
