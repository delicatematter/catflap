import AppKit
import CatflapCore

/// A row of the menu that shows values: drawn here, laid out as the mockup
/// (`design/menu.html`). Most actions are standard menu items.
final class RowView: NSView {
    enum Row: Equatable {
        case header(MenuModel.Word)
        /// Under the state: why a scheduler is not connected.
        case problem(String)
        case vm(MenuModel.VMRow)
        case totals(MenuModel.Totals)
        case section(String)
        case recent(MenuModel.RecentRow)
        case checkLine(String)
        /// Check Isolation and its last result: a custom row, so the word sits
        /// flush right like the mockup's, past the key equivalents' column.
        case check(MenuModel.CheckWord)
        /// Start at Login, with a word if it failed or waits for approval.
        case login(on: Bool, word: String?)
        /// Notifications, with a check mark when on.
        case notifications(on: Bool)

        /// Same key, same row: its view is updated in place, so an open menu keeps its highlight.
        var key: String {
            switch self {
            case .header: "header"
            case .problem: "problem"
            case .vm(let r): "vm \(r.id)"
            case .totals: "totals"
            case .section(let s): "section \(s)"
            case .recent(let r): "recent \(r.id)"
            case .checkLine(let l): "check \(l)"
            case .check: "check isolation"
            case .login: "login"
            case .notifications: "notifications"
            }
        }
    }

    static let width: CGFloat = 340
    /// Where text starts, in line with the standard items' titles.
    static let textX: CGFloat = 30
    /// In line with the key equivalents.
    static let right: CGFloat = width - 17

    var row: Row { didSet { if row != oldValue { needsDisplay = true } } }
    /// The pointer is on this row.
    var hot = false {
        didSet {
            guard hot != oldValue else { return }
            stopButton?.isHidden = !hot
            needsDisplay = true
        }
    }
    private var stopButton: NSButton?
    private let press: ((Row) -> Void)?

    init(_ row: Row, stop: ((UUID) -> Void)? = nil, press: ((Row) -> Void)? = nil) {
        self.row = row
        self.press = press
        let height: CGFloat = if case .section = row { 20 } else { 22 }
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: height))
        if case .vm(let r) = row, r.stoppable, let stop {
            let button = StopButton { [weak self] in
                if case .vm(let r) = self?.row { stop(r.id) }
            }
            button.frame = NSRect(x: Self.right - 40, y: 3, width: 40, height: 16)
            button.isHidden = true
            addSubview(button)
            stopButton = button
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func mouseUp(with event: NSEvent) {
        switch row {
        case .check, .login, .notifications: break
        default: return super.mouseUp(with: event)
        }
        enclosingMenuItem?.menu?.cancelTracking()
        press?(row)
    }

    override func draw(_ dirtyRect: NSRect) {
        let primary: NSColor = hot ? .white : .labelColor.withAlphaComponent(1)
        let secondary: NSColor = hot ? .white.withAlphaComponent(0.8) : .secondaryLabelColor
        if hot {
            NSColor.controlAccentColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 6, yRadius: 6).fill()
        }
        let body = NSFont.menuFont(ofSize: 13)
        let digits = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        switch row {
        case .header(let word):
            if let icon = NSApp?.applicationIconImage {
                icon.draw(in: NSRect(x: 8, y: 3, width: 16, height: 16))
            }
            text("Catflap", .boldSystemFont(ofSize: 13), primary, x: Self.textX)
            let w = text(word.rawValue, body, secondary, right: Self.right)
            let dot: NSColor? = switch word {
            case .running: .systemGreen
            case .blocked: .systemRed
            case .paused, .checking, .pending, .connecting, .waiting: nil
            }
            if let dot {
                dot.setFill()
                NSBezierPath(ovalIn: NSRect(x: Self.right - w - 12, y: 7.5, width: 7, height: 7)).fill()
            }
        case .problem(let line):
            text(line, .systemFont(ofSize: 11), secondary, right: Self.right, maxWidth: Self.right - Self.textX)
        case .vm(let r) where r.word != nil:
            text(r.label, body, primary, x: Self.textX, maxWidth: Self.right - 90 - Self.textX)
            // Under the pointer the Stop button takes its place.
            if let word = r.word, !(hot && r.stoppable) { text(word.rawValue, body, secondary, right: Self.right) }
        case .vm(let r):
            // Room for `12.5/16 GB` and the meter with `15.9/16`, and the label as wide as with given amounts.
            let memLeft = Self.right - 68
            let cpuRight = memLeft - 10
            let timeRight = cpuRight - 76
            text(r.label, body, primary, x: Self.textX, maxWidth: timeRight - 44 - Self.textX)
            text(r.time, digits, primary, right: timeRight)
            amount(r.cpu, digits, primary, right: cpuRight, meterWidth: 22)
            if !hot { amount(r.memory, digits, primary, right: Self.right, meterWidth: nil) }
        case .totals(let t):
            let half = (Self.right - Self.textX) / 2
            amount(t.cpu, digits, secondary, left: Self.textX)
            amount(t.memory, digits, secondary, left: Self.textX + half)
        case .section(let title):
            text(title, .systemFont(ofSize: 11, weight: .semibold), secondary, x: 19, y: 4)
        case .recent(let r):
            mark(r.mark)
            let durLeft = Self.right - 58
            let noteRight = durLeft - 10
            text(r.label, body, primary, x: Self.textX, maxWidth: noteRight - 64 - Self.textX)
            if let note = r.note {
                text(note, body, r.mark == .failed ? (hot ? .white : .systemRed) : secondary, right: noteRight)
            }
            text(r.duration, digits, primary, right: Self.right)
        case .check(let word):
            text(MenuModel.Action.checkIsolation.rawValue, body, primary, x: Self.textX)
            let color: NSColor = switch word {
            case .passed: .systemGreen
            case .failed: .systemRed
            case .checking: .secondaryLabelColor
            }
            text(word.rawValue, body, hot ? .white : color, right: Self.right)
        case .login(let on, let word):
            if on { checkMark(primary) }
            text(MenuModel.Action.startAtLogin.rawValue, body, primary, x: Self.textX)
            if let word { text(word, body, hot ? .white : word == "Failed" ? .systemRed : secondary, right: Self.right) }
        case .notifications(let on):
            if on { checkMark(primary) }
            text(MenuModel.Action.notifications.rawValue, body, primary, x: Self.textX)
        case .checkLine(let line):
            let mono = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
            text(line, mono, secondary, x: Self.textX, maxWidth: Self.right - Self.textX)
        }
    }

    private func checkMark(_ color: NSColor) {
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            .applying(.init(paletteColors: [color]))
        if let image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        {
            let s = image.size
            image.draw(
                in: NSRect(x: 16 - s.width / 2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height))
        }
    }

    /// Draws `s` vertically centered; returns its width.
    @discardableResult
    private func text(
        _ s: String, _ font: NSFont, _ color: NSColor, x: CGFloat? = nil, right: CGFloat? = nil, y: CGFloat? = nil,
        maxWidth: CGFloat = .greatestFiniteMagnitude
    ) -> CGFloat {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let a = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
        let size = a.size()
        let w = min(ceil(size.width), maxWidth)
        let left = x ?? ((right ?? 0) - w)
        a.draw(with: NSRect(x: left, y: y ?? (bounds.height - size.height) / 2, width: w, height: size.height),
               options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        return w
    }

    /// A value with its meter before it, if it has a fraction.
    private func amount(
        _ a: MenuModel.Amount, _ font: NSFont, _ color: NSColor, right: CGFloat, meterWidth: CGFloat?
    ) {
        let w = text(a.text, font, color, right: right)
        if let f = a.fraction, let meterWidth {
            meter(f, NSRect(x: right - w - 5 - meterWidth, y: 9, width: meterWidth, height: 4), color)
        }
    }

    private func amount(_ a: MenuModel.Amount, _ font: NSFont, _ color: NSColor, left: CGFloat) {
        var x = left
        if let f = a.fraction {
            meter(f, NSRect(x: x, y: 9.5, width: 30, height: 3), color)
            x += 36
        }
        text(a.text, font, color, x: x)
    }

    private func meter(_ fraction: Double, _ r: NSRect, _ color: NSColor) {
        color.withAlphaComponent(0.25).setFill()
        NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2).fill()
        color.setFill()
        let filled = NSRect(x: r.minX, y: r.minY, width: r.width * min(max(fraction, 0), 1), height: r.height)
        NSBezierPath(roundedRect: filled, xRadius: r.height / 2, yRadius: r.height / 2).fill()
    }

    private func mark(_ mark: MenuModel.Mark) {
        let (name, color): (String, NSColor) = switch mark {
        case .passed: ("checkmark", .systemGreen)
        case .failed: ("xmark", .systemRed)
        case .stopped: ("minus", .secondaryLabelColor)
        }
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .bold)
            .applying(.init(paletteColors: [hot ? .white : color]))
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        else { return }
        let s = image.size
        image.draw(in: NSRect(x: 16 - s.width / 2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height))
    }
}

/// The Stop pill a VM row shows under the pointer.
private final class StopButton: NSButton {
    private let onPress: () -> Void

    init(_ onPress: @escaping () -> Void) {
        self.onPress = onPress
        super.init(frame: .zero)
        isBordered = false
        title = ""
        target = self
        action = #selector(press)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    @objc private func press() { onPress() }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.withAlphaComponent(0.25).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
        let a = NSAttributedString(
            string: "Stop", attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.white])
        let s = a.size()
        a.draw(at: NSPoint(x: (bounds.width - s.width) / 2, y: (bounds.height - s.height) / 2))
    }
}
