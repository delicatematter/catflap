import AppKit
import CatflapCore

/// The status item and its menu, drawn from a `MenuModel`.
@MainActor public final class StatusMenu: NSObject, NSMenuDelegate {
    public enum Command {
        case pause(Bool), stop(UUID), startAtLogin(Bool), notifications(Bool), checkIsolation, logs(UUID), settings, quit
        case menuOpen(Bool)
    }

    /// Nil in tests, which draw no status bar.
    let item: NSStatusItem?
    let menu = NSMenu()
    private let model: () -> MenuModel
    private let logs: () -> [LogBook.Entry]
    private let act: (Command) -> Void
    private var shown: MenuModel?
    private var keys: [String] = []
    private var timer: Timer?
    private var isOpen = false
    /// Job rows whose details show below them, until the menu closes.
    private var open: Set<UUID> = []

    public init(
        model: @escaping () -> MenuModel, logs: @escaping () -> [LogBook.Entry], inStatusBar: Bool = true,
        act: @escaping (Command) -> Void
    ) {
        self.model = model
        self.logs = logs
        self.act = act
        item = inStatusBar ? NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength) : nil
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        item?.menu = menu
        item?.button?.imagePosition = .imageLeft
        item?.button?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        refresh()
    }

    /// Shows the model now: the glyph always, the items if the menu is open.
    public func refresh() {
        let m = model()
        if m.glyph != shown?.glyph {
            item?.button?.image = Glyph.image(m.glyph)
            if case .cat(let n) = m.glyph { item?.button?.title = "\(n)" } else { item?.button?.title = "" }
            item?.button?.setAccessibilityLabel("Catflap \(m.word.rawValue)")
        }
        shown = m
        if isOpen || menu.items.isEmpty { fill(m) }
    }

    // MARK: NSMenuDelegate

    public func menuNeedsUpdate(_ menu: NSMenu) { fill(model()) }

    public func menuWillOpen(_ menu: NSMenu) {
        isOpen = true
        // Run times tick while the menu is open.
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        act(.menuOpen(true))
    }

    public func menuDidClose(_ menu: NSMenu) {
        act(.menuOpen(false))
        isOpen = false
        open = []
        timer?.invalidate()
        timer = nil
        highlight(nil)
    }

    public func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) { highlight(item) }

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

    static func entries(_ m: MenuModel, open: Set<UUID>) -> [Entry] {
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
            for v in m.vms {
                out.append(.row(.vm(v)))
                if open.contains(v.id) { out += v.details.enumerated().map { .row(.detail(v.id, $0, $1)) } }
            }
            if let t = m.totals { out += [.separator, .row(.totals(t))] }
            out.append(.separator)
        }
        if !m.recent.isEmpty {
            out += [.row(.section("Recent"))] + m.recent.map { .row(.recent($0)) } + [.separator]
        }
        return out + actions(m.actions)
    }

    /// The entries' keys, repeats numbered so each names one item.
    static func keys(_ list: [Entry]) -> [String] {
        var seen: [String: Int] = [:]
        return list.map {
            let n = seen[$0.key, default: 0]
            seen[$0.key] = n + 1
            return n == 0 ? $0.key : "\($0.key) #\(n)"
        }
    }

    /// Opens or folds a job row's details. The menu stays open.
    func toggle(_ id: UUID) {
        if open.remove(id) == nil { open.insert(id) }
        fill(model())
    }

    /// Makes `menu`'s items match `list`: an item whose key stays keeps its
    /// identity, so a submenu open on it stays open; the others come and go.
    static func reconcile(_ menu: NSMenu, from old: [String], to list: [Entry], make: (Entry) -> NSMenuItem) {
        let new = keys(list)
        var kept: [String: NSMenuItem] = [:]
        for (key, item) in zip(old, menu.items) {
            if new.contains(key) {
                kept[key] = item
            } else {
                // A submenu left open on a row that goes must not act on it.
                (item.submenu as? JobMenu)?.end()
                menu.removeItem(item)
            }
        }
        for (i, (key, entry)) in zip(new, list).enumerated() {
            let item = kept[key] ?? make(entry)
            if i < menu.items.count, menu.items[i] === item { continue }
            if item.menu != nil { menu.removeItem(item) }
            menu.insertItem(item, at: i)
        }
    }

    /// Updates the items in place, so an open menu keeps its highlight; rows
    /// that come or go are added or removed alone.
    private func fill(_ m: MenuModel) {
        let list = Self.entries(m, open: open)
        let entries = logs()
        let logged = Set(entries.map(\.id))
        let new = Self.keys(list)
        if new != keys {
            Self.reconcile(menu, from: keys, to: list) { entry in
                switch entry {
                case .separator:
                    return .separator()
                case .row(let r):
                    return Self.item(r, logged: logged, act: { [weak self] in self?.act($0) }, toggle: { [weak self] in self?.toggle($0) })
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
                    return item
                }
            }
            keys = new
        }
        for (entry, item) in zip(list, menu.items) {
            switch entry {
            case .row(let r):
                (item.view as? RowView)?.row = r
                if case .vm(let v) = r { (item.submenu as? JobMenu)?.update(hasLog: logged.contains(v.id)) }
            case .action(let a): configure(item, a, entries)
            case .separator: break
            }
        }
    }

    /// A drawn row's item. A click on a job row only opens or folds its
    /// details; Check Isolation, Start at Login and Notifications are actions.
    static func item(
        _ r: RowView.Row, logged: Set<UUID>, act: @escaping (Command) -> Void, toggle: @escaping (UUID) -> Void = { _ in }
    ) -> NSMenuItem {
        let item = NSMenuItem()
        item.view = RowView(
            r,
            press: { row in
                switch row {
                case .check: act(.checkIsolation)
                case .login(let on, _): act(.startAtLogin(!on))
                case .notifications(let on): act(.notifications(!on))
                case .vm(let v): toggle(v.id)
                default: break
                }
            })
        switch r {
        case .vm(let v):
            item.isEnabled = v.stoppable
            if v.stoppable { item.submenu = JobMenu(v.id, hasLog: logged.contains(v.id), act: act) }
        case .check, .login, .notifications: item.isEnabled = true
        default: item.isEnabled = false
        }
        return item
    }

    private func configure(_ item: NSMenuItem, _ a: MenuModel.Action, _ entries: [LogBook.Entry]) {
        switch a {
        case .logs:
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
