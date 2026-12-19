import AppKit
import CoreServices
import CatflapCore
import ServiceManagement
import SwiftUI

/// Start at Login, by `SMAppService.mainApp`.
struct LoginItem: LoginSwitch {
    var state: LoginState {
        switch SMAppService.mainApp.status {
        case .enabled: .on
        case .requiresApproval: .approve
        default: .off
        }
    }

    func set(_ on: Bool) throws {
        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        if state == .approve { SMAppService.openSystemSettingsLoginItems() }
    }
}

/// The menu bar app: no Dock icon, no main window.
@MainActor public func runMenuBarApp() -> Never {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
    exit(0)
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    private var bar: MenuBar<ContinuousClock>?
    private var status: StatusMenu?
    private let windows = Windows()
    private var quitting = false
    private var quitDone = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let relaunched = RelaunchNote.inContainer().take()
        Task {
            // One copy only: a second one, however started, does nothing. A
            // relaunched copy first waits up to 30 s for the one that started it.
            for _ in 0..<150 where relaunched != nil && othersRunning() {
                try? await Task.sleep(for: .milliseconds(200))
            }
            if !staysAsTheOneCopy(Self.copy(.current), others: others().map(Self.copy)) { exit(0) }
            launch(relaunchedAt: relaunched.flatMap { $0.afterLoss ? $0.at : nil })
        }
    }

    private func others() -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != getpid() && !$0.isTerminated }
    }

    private func othersRunning() -> Bool { !others().isEmpty }

    private static func copy(_ app: NSRunningApplication) -> (pid: Int32, launched: Date) {
        (app.processIdentifier, app.launchDate ?? .distantPast)
    }

    private func launch(relaunchedAt: Date?) {
        let supervisor = Supervisor.bundled()
        supervisor.sweep()
        let token = GitHubCredential()
        let bar = MenuBar(
            .init(
                supervisor: supervisor, clock: ContinuousClock(), check: { try await supervisor.check() },
                makeScheduler: { try makeScheduler($0, cap: $1, token: token, log: $2) },
                loadSetup: { try SetupScript.load($0, from: Supervisor.bundledSetupScripts) },
                settingsFile: .inContainer(), token: token, login: LoginItem(), relaunch: { [weak self] in self?.relaunch(afterLoss: $0) },
                relaunchedAt: relaunchedAt))
        let status = StatusMenu(model: { bar.model() }, logs: { bar.logs.entries }) { [weak self] in self?.handle($0) }
        bar.changed = { status.refresh() }
        self.bar = bar
        self.status = status
        bar.start()
    }

    /// This copy's exit ends its VM host and VMs; the new copy waits for it.
    private func relaunch(afterLoss: Bool) {
        let note = RelaunchNote.inContainer()
        try? note.write(afterLoss: afterLoss, at: Date())
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { app, error in
            let opened = error == nil && app != nil
            Task { @MainActor [weak self] in
                guard let self, let bar = self.bar else { return }
                switch bar.relaunchOpened(opened) {
                case .endThisCopy:
                    self.quitDone = true
                    NSApp.terminate(nil)
                case .endNewCopy: app?.terminate()
                case .stay: _ = note.take()
                }
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let bar, !quitDone else { return .terminateNow }
        let reason = NSAppleEventManager.shared().currentAppleEvent?
            .attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))?.enumCodeValue
        if !quitWaits(reason: reason) { return .terminateNow }
        // Not `terminateLater`: AppKit waits for that reply in a run loop mode
        // that runs no main actor work, and the quit needs the main actor.
        if !quitting {
            quitting = true
            bar.willQuit()
            // VMs get 15 seconds to stop; any still running end with the process.
            Task {
                await bar.quit(within: .seconds(15))
                quitDone = true
                NSApp.terminate(nil)
            }
        }
        return .terminateCancel
    }

    private func handle(_ command: StatusMenu.Command) {
        guard let bar else { return }
        switch command {
        case .pause(let on): bar.setPaused(on)
        case .stop(let id): bar.stop(id)
        case .startAtLogin(let on): bar.setStartsAtLogin(on)
        case .checkIsolation: bar.recheck()
        case .menuOpen(let open): bar.menuOpen(open)
        case .logs(let id): windows.show("Logs", LogsView(entries: { bar.logs.entries }, selected: id))
        case .settings:
            windows.show(
                "Settings",
                SettingsView(
                    save: { try bar.save($0) }, setToken: { try bar.setToken($0) }, removeToken: { try bar.removeToken() },
                    tokenIsSet: { bar.tokenIsSet }, form: SettingsForm(bar.settings), problem: bar.settingsProblem))
        case .quit: NSApp.terminate(nil)
        }
    }
}
