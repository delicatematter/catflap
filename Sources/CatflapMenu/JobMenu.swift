import AppKit
import CatflapCore

/// A running job's submenu: its details, then Show Log and Stop Job. Stop Job
/// is the only way the menu stops a job.
@MainActor final class JobMenu: NSMenu {
    static let showLog = "Show Log"
    static let stopJob = "Stop Job"

    let id: UUID
    /// Its row left the menu.
    private var gone = false
    /// A job is stopped once.
    private var stopped = false
    private let act: (StatusMenu.Command) -> Void

    init(_ row: MenuModel.VMRow, hasLog: Bool, act: @escaping (StatusMenu.Command) -> Void) {
        id = row.id
        self.act = act
        super.init(title: "")
        autoenablesItems = false
        update(row, hasLog: hasLog)
    }

    @available(*, unavailable) required init(coder: NSCoder) { fatalError() }

    /// Updates the titles in place, so an open submenu keeps its highlight. When
    /// the number of lines changes, only the lines above the separator come or go.
    func update(_ row: MenuModel.VMRow, hasLog: Bool) {
        if items.isEmpty { build(hasLog: hasLog) }
        let count = items.count - 3
        if row.details.count < count { for _ in row.details.count..<count { removeItem(at: row.details.count) } }
        if row.details.count > count {
            for i in count..<row.details.count {
                let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
                item.isEnabled = false
                insertItem(item, at: i)
            }
        }
        for (item, line) in zip(items, row.details) { item.title = line }
        items[items.count - 2].isEnabled = !gone && hasLog
    }

    private func build(hasLog: Bool) {
        addItem(.separator())
        let log = NSMenuItem(title: Self.showLog, action: #selector(showLog), keyEquivalent: "")
        log.target = self
        log.isEnabled = !gone && hasLog
        addItem(log)
        let stop = NSMenuItem(title: Self.stopJob, action: #selector(stopJob), keyEquivalent: "")
        stop.target = self
        stop.isEnabled = !gone && !stopped
        addItem(stop)
    }

    /// The job's row is gone.
    func end() {
        gone = true
        for item in items { item.isEnabled = false }
    }

    @objc private func showLog() { act(.logs(id)) }

    @objc private func stopJob() {
        guard !gone, !stopped else { return }
        stopped = true
        items.last?.isEnabled = false
        act(.stop(id))
    }
}
