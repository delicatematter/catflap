import AppKit
import CatflapCore

/// The status item and its menu, drawn from a `MenuModel`.
@MainActor final class StatusMenu: NSObject, NSMenuDelegate {
    enum Command {
        case pause(Bool), stop(UUID), startAtLogin(Bool), notifications(Bool), checkIsolation, logs(UUID), settings, quit
        case menuOpen(Bool)
    }

    let item: NSStatusItem
    let menu = NSMenu()
    private let model: () -> MenuModel
    private let logs: () -> [LogBook.Entry]
    private let act: (Command) -> Void
    private var shown: MenuModel?
    private var keys: [String] = []
    private var timer: Timer?
    private var isOpen = false

    init(model: @escaping () -> MenuModel, logs: @escaping () -> [LogBook.Entry], act: @escaping (Command) -> Void) {
        self.model = model
        self.logs = logs
        self.act = act
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        item.button?.imagePosition = .imageLeft
        item.button?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        refresh()
    }

    /// Shows the model now: the glyph always, the items if the menu is open.
    func refresh() {
        let m = model()
        if m.glyph != shown?.glyph {
            item.button?.image = Glyph.image(m.glyph)
            if case .cat(let n) = m.glyph { item.button?.title = "\(n)" } else { item.button?.title = "" }
            item.button?.setAccessibilityLabel("Catflap \(m.word.rawValue)")
        }
        shown = m
        if isOpen || menu.items.isEmpty { fill(m) }
    }

    // MARK: NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) { fill(model()) }

    func menuWillOpen(_ menu: NSMenu) {
        isOpen = true
        // Run times tick while the menu is open.
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        act(.menuOpen(true))
    }

    func menuDidClose(_ menu: NSMenu) {
        act(.menuOpen(false))
        isOpen = false
        timer?.invalidate()
        timer = nil
        highlight(nil)
    }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) { highlight(item) }

    private func highlight(_ item: NSMenuItem?) {
        for i in menu.items { (i.view as? RowView)?.hot = i === item }
    }

    // MARK: Items

    enum Entry {
        case row(RowView.Row)
        case separator
        case action(MenuModel.Action)

        var key: String {
            switch self {
            case .row(let r): r.key
            case .separator: "separator"
            case .action(let a): a.rawValue
            }
        }
    }

    static func entries(_ m: MenuModel) -> [Entry] {
        var out: [Entry] = [.row(.header(m.word))] + (m.problem.map { [.row(.problem($0))] } ?? []) + [.separator]
        let actions = { (list: [MenuModel.Action]) -> [Entry] in
            list.map {
                switch $0 {
                case .checkIsolation: .row(.check(m.check))
                case .startAtLogin: .row(.login(on: m.startsAtLogin, word: m.loginWord))
                case .notifications: .row(.notifications(on: m.notifies))
                default: .action($0)
                }
            }
        }
        if m.word == .blocked || m.word == .checking {
            out += [.row(.check(m.check))] + m.checkLines.map { .row(.checkLine($0)) } + [.separator]
            return out + actions(m.actions.filter { $0 != .checkIsolation })
        }
        if !m.vms.isEmpty {
            out += m.vms.map { .row(.vm($0)) }
            if let t = m.totals { out += [.separator, .row(.totals(t))] }
            out.append(.separator)
        }
        if !m.recent.isEmpty {
            out += [.row(.section("Recent"))] + m.recent.map { .row(.recent($0)) } + [.separator]
        }
        return out + actions(m.actions)
    }

    /// Updates the items in place when the rows are the same ones, so an open
    /// menu keeps its highlight; otherwise builds them again.
    private func fill(_ m: MenuModel) {
        let list = Self.entries(m)
        if list.map(\.key) == keys {
            for (entry, item) in zip(list, menu.items) {
                switch entry {
                case .row(let r): (item.view as? RowView)?.row = r
                case .action(let a): configure(item, a, m)
                case .separator: break
                }
            }
            return
        }
        menu.removeAllItems()
        for entry in list {
            switch entry {
            case .separator:
                menu.addItem(.separator())
            case .row(let r):
                let item = NSMenuItem()
                item.view = RowView(
                    r, stop: { [weak self] id in self?.act(.stop(id)) },
                    press: { [weak self] row in
                        switch row {
                        case .check: self?.act(.checkIsolation)
                        case .login(let on, _): self?.act(.startAtLogin(!on))
                        case .notifications(let on): self?.act(.notifications(!on))
                        default: break
                        }
                    })
                // A VM row highlights for its Stop button; Check Isolation and Start at Login are actions.
                switch r {
                case .vm(let v): item.isEnabled = v.stoppable
                case .check, .login, .notifications: item.isEnabled = true
                default: item.isEnabled = false
                }
                menu.addItem(item)
            case .action(let a):
                let item = NSMenuItem(title: a.rawValue, action: #selector(choose(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = a.rawValue
                // Keeps the state column, so titles line up with the drawn rows' text.
                item.offStateImage = NSImage(size: NSSize(width: 13, height: 11))
                switch a {
                case .settings: item.keyEquivalent = ","
                case .quit: item.keyEquivalent = "q"
                default: break
                }
                configure(item, a, m)
                menu.addItem(item)
            }
        }
        keys = list.map(\.key)
    }

    private func configure(_ item: NSMenuItem, _ a: MenuModel.Action, _ m: MenuModel) {
        switch a {
        case .logs:
            let entries = logs()
            let sub = NSMenu()
            for e in entries {
                let i = NSMenuItem(title: e.label.isEmpty ? "VM" : e.label, action: #selector(openLogs(_:)), keyEquivalent: "")
                i.target = self
                i.representedObject = e.id
                sub.addItem(i)
            }
            item.submenu = entries.isEmpty ? nil : sub
            item.isEnabled = !entries.isEmpty
        default:
            break
        }
    }

    @objc private func choose(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let a = MenuModel.Action(rawValue: raw) else { return }
        switch a {
        case .pause: act(.pause(true))
        case .resume: act(.pause(false))
        case .settings: act(.settings)
        case .quit: act(.quit)
        case .logs, .checkIsolation, .startAtLogin, .notifications: break
        }
    }

    @objc private func openLogs(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID { act(.logs(id)) }
    }
}
