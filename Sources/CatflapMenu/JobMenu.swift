import AppKit
import CatflapCore

/// A starting or running job's submenu: Show Log and Stop Job. Stop Job is the
/// only way the menu stops a job. Its details open below the row instead.
@MainActor final class JobMenu: NSMenu {
    static let showLog = "Show Log"
    static let stopJob = "Stop Job"

    let id: UUID
    /// Its row left the menu.
    private var gone = false
    /// A job is stopped once.
    private var stopped = false
    private let act: (StatusMenu.Command) -> Void
    private let log: NSMenuItem
    private let stop: NSMenuItem

    init(_ id: UUID, hasLog: Bool, act: @escaping (StatusMenu.Command) -> Void) {
        self.id = id
        self.act = act
        log = NSMenuItem(title: Self.showLog, action: #selector(showLog), keyEquivalent: "")
        stop = NSMenuItem(title: Self.stopJob, action: #selector(stopJob), keyEquivalent: "")
        super.init(title: "")
        autoenablesItems = false
        for item in [log, stop] {
            item.target = self
            addItem(item)
        }
        update(hasLog: hasLog)
    }

    @available(*, unavailable) required init(coder: NSCoder) { fatalError() }

    func update(hasLog: Bool) {
        log.isEnabled = !gone && hasLog
        stop.isEnabled = !gone && !stopped
    }

    /// The job's row is gone.
    func end() {
        gone = true
        update(hasLog: false)
    }

    @objc private func showLog() { act(.logs(id)) }

    @objc private func stopJob() {
        guard !gone, !stopped else { return }
        stopped = true
        stop.isEnabled = false
        act(.stop(id))
    }
}
