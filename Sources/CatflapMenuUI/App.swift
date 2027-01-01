import AppKit
import CoreServices
import CatflapCore
import CatflapMenu
import Network
import ServiceManagement
import SystemConfiguration
import SwiftUI
import os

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

/// Each change of the Mac's network path until the stream is dropped.
func networkChanges() -> AsyncStream<Void> {
    AsyncStream(bufferingPolicy: .bufferingNewest(1)) { changes in
        let monitor = NWPathMonitor()
        // The first call tells the path of now, and a later one may repeat it.
        let last = OSAllocatedUnfairLock<NWPath?>(initialState: nil)
        monitor.pathUpdateHandler = { path in
            let old = last.withLock { was in defer { was = path }; return was }
            if let old, old != path { changes.yield() }
        }
        changes.onTermination = { _ in monitor.cancel() }
        monitor.start(queue: .global())
    }
}

/// The menu bar app: no Dock icon, no main window.
@MainActor public func runMenuBarApp() -> Never {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    installMainMenu(app)
    // TERM and INT quit as the menu's Quit does.
    let signals = StopSignals { MainActor.assumeIsolated { NSApp.terminate(nil) } }
    app.run()
    withExtendedLifetime(signals) { exit(0) }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    private var bar: MenuBar<ContinuousClock>?
    private var status: StatusMenu?
    private let windows = Windows()
    private var quitting = false
    private var quitDone = false

    private var runLock: RunLock?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let relaunched = RelaunchNote.inContainer().take()
        Task {
            // One Catflap only: a second one, however started, does nothing.
            // A relaunched copy first waits up to 30 s for the one that started it.
            for attempt in 0..<150 {
                runLock = try? RunLock.take(RunLock.inContainer)
                if runLock != nil || relaunched == nil || attempt == 149 { break }
                try? await Task.sleep(for: .milliseconds(200))
            }
            if runLock == nil { exit(0) }
            launch(relaunchedAt: relaunched.flatMap { $0.afterLoss ? $0.at : nil })
        }
    }

    private func launch(relaunchedAt: Date?) {
        let supervisor = Supervisor.bundled()
        let memory = ScaleSetMemory.inContainer()
        let bar = MenuBar(
            .init(
                supervisor: supervisor, clock: ContinuousClock(), check: { try await supervisor.check(phase: $0) },
                networkChanges: { networkChanges() },
                makeScheduler: { try makeScheduler($0, guest: $1, accepts: $2, slots: $3, memory: memory, token: $4, log: $5) },
                loadSetup: { try SetupScript.load($0, from: Supervisor.bundledSetupScripts) },
                settingsFile: .inContainer(), token: GitHubCredential(), login: LoginItem(), notifier: SystemNotifier(), relaunch: { [weak self] in self?.relaunch(afterLoss: $0) },
                relaunchedAt: relaunchedAt, macBase: .bundled(supervisor), kernel: Supervisor.bundledKernel,
                computerName: SCDynamicStoreCopyComputerName(nil, nil) as String?))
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
        case .notifications(let on): bar.setNotifications(on)
        case .checkIsolation: bar.recheck()
        case .menuOpen(let open): bar.menuOpen(open)
        case .logs(let id): windows.show("Logs", LogsView(entries: { bar.logs.entries }, selected: id))
        case .settings: windows.showSettings(bar)
        case .quit: NSApp.terminate(nil)
        }
    }
}
