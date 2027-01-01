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
        /// One line under a starting or running job's row; the last has space below it.
        case detail(UUID, MenuModel.Detail, last: Bool)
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
            // The height is set when the view is made, so a line that becomes last is a new item.
            case .detail(let id, let d, let last): "detail \(id) \(d.key.rawValue)\(last ? " last" : "")"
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

    static let width: CGFloat = 420
    /// Where text starts, in line with the standard items' titles.
    static let textX: CGFloat = 30
    /// In line with the key equivalents.
    static let right: CGFloat = width - 17
    /// A job row's values end here; the submenu arrow takes the key equivalents' place.
    static let valuesRight: CGFloat = right - 16
    static let digits = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
    /// A running row's room for its name and ref: all but its time.
    static func runningLabelWidth(time: String) -> CGFloat { valuesRight - width(time, digits) - 12 - textX }
    static let detailHeight: CGFloat = 18
    static let detailKeyX: CGFloat = textX + 12
    /// Past the widest key, so the values line up.
    static let detailValueX: CGFloat =
        detailKeyX + (MenuModel.Detail.Key.allCases.map { width($0.rawValue, .menuFont(ofSize: 12)) }.max() ?? 0) + 8

    var row: Row { didSet { if row != oldValue { needsDisplay = true } } }
    /// The pointer is on this row.
    var hot = false { didSet { if hot != oldValue { needsDisplay = true } } }
    private let press: ((Row) -> Void)?

    init(_ row: Row, press: ((Row) -> Void)? = nil) {
        self.row = row
        self.press = press
        let height: CGFloat = switch row {
        case .section: 20
        // Keeps the next job's row apart from this job.
        case .detail(_, _, last: true): Self.detailHeight + 5
        case .detail: Self.detailHeight
        default: 22
        }
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: height))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func mouseUp(with event: NSEvent) {
        switch row {
        case .check, .login, .notifications:
            enclosingMenuItem?.menu?.cancelTracking()
            press?(row)
        default: super.mouseUp(with: event)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let primary: NSColor = hot ? .white : .labelColor.withAlphaComponent(1)
        let secondary: NSColor = hot ? .white.withAlphaComponent(0.8) : .secondaryLabelColor
        if hot {
            NSColor.controlAccentColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 6, yRadius: 6).fill()
        }
        let body = NSFont.menuFont(ofSize: 13)
        let digits = Self.digits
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
            case .paused, .lowOnDisk, .checking, .pending, .connecting, .waiting: nil
            }
            if let dot {
                dot.setFill()
                NSBezierPath(ovalIn: NSRect(x: Self.right - w - 12, y: 7.5, width: 7, height: 7)).fill()
            }
        case .problem(let line):
            text(line, .systemFont(ofSize: 11), secondary, right: Self.right, maxWidth: Self.right - Self.textX)
        case .vm(let r) where r.word != nil:
            if r.stoppable { submenuArrow(primary) }
            let right = r.stoppable ? Self.valuesRight : Self.right
            name(r.label, r.ref, body, primary, secondary, maxWidth: right - 90 - Self.textX)
            if let word = r.word {
                text([word.rawValue, r.time].filter { !$0.isEmpty }.joined(separator: " "), body, secondary, right: right)
            }
        case .vm(let r):
            submenuArrow(primary)
            name(r.label, r.ref, body, primary, secondary, maxWidth: Self.runningLabelWidth(time: r.time))
            text(r.time, digits, primary, right: Self.valuesRight)
        case .detail(_, let d, _):
            let font = NSFont.menuFont(ofSize: 12)
            let y = (Self.detailHeight - NSAttributedString(string: d.value, attributes: [.font: font]).size().height) / 2
            text(d.key.rawValue, font, secondary, x: Self.detailKeyX, y: y)
            if d.amounts.isEmpty {
                text(
                    d.value, font, primary, x: Self.detailValueX, y: y, maxWidth: Self.right - Self.detailValueX,
                    lineBreak: .byTruncatingMiddle)
            }
            // Digits of one width, so a new reading does not move the memory part.
            let numbers = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            var x = Self.detailValueX
            for (i, a) in d.amounts.enumerated() {
                if i > 0 { x += 4 + text("&", font, primary, x: x + 4, y: y) + 4 }
                if let f = a.fraction {
                    meter(f, NSRect(x: x, y: Self.detailHeight / 2 - 2, width: 22, height: 4), primary)
                    x += 27
                }
                x += text(a.text, numbers, primary, x: x, y: y)
            }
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
            name(r.label, r.ref, body, primary, secondary, maxWidth: noteRight - 64 - Self.textX)
            if let note = r.note {
                text(note, body, r.mark == .failed ? (hot ? .white : .systemRed) : secondary, right: noteRight)
            }
            text(r.duration, digits, primary, right: Self.right)
        case .check(let word):
            text(MenuModel.Action.checkIsolation.rawValue, body, primary, x: Self.textX)
            let color: NSColor = switch word {
            case .passed: .systemGreen
            case .failed: .systemRed
            case .checking, .connecting: .secondaryLabelColor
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

    /// AppKit draws no submenu arrow for an item with a view, so the row draws the system's chevron.
    private func submenuArrow(_ color: NSColor) {
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            .applying(.init(paletteColors: [color]))
        guard let image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        else { return }
        let s = image.size
        image.draw(in: NSRect(x: Self.right - s.width, y: (bounds.height - s.height) / 2, width: s.width, height: s.height))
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

    static let refGap: CGFloat = 6

    /// How wide the label and the ref may be in `maxWidth`. The label is cut
    /// first; the ref only when it alone is wider than the row's room.
    static func fit(label: CGFloat, ref: CGFloat?, maxWidth: CGFloat) -> (label: CGFloat, ref: CGFloat) {
        guard let full = ref else { return (min(label, maxWidth), 0) }
        let ref = min(full, maxWidth)
        return (max(0, min(label, maxWidth - ref - refGap)), ref)
    }

    static func width(_ s: String, _ font: NSFont) -> CGFloat {
        ceil(NSAttributedString(string: s, attributes: [.font: font]).size().width)
    }

    /// The label, then the ref in the secondary color right after it.
    private func name(
        _ label: String, _ ref: String?, _ font: NSFont, _ color: NSColor, _ secondary: NSColor, maxWidth: CGFloat
    ) {
        let w = Self.fit(label: Self.width(label, font), ref: ref.map { Self.width($0, font) }, maxWidth: maxWidth)
        let drawn = w.label > 0 ? text(label, font, color, x: Self.textX, maxWidth: w.label) : 0
        if let ref {
            text(
                ref, font, secondary, x: Self.textX + drawn + (drawn > 0 ? Self.refGap : 0), maxWidth: w.ref,
                lineBreak: .byTruncatingMiddle)
        }
    }

    /// Draws `s` vertically centered; returns its width.
    @discardableResult
    private func text(
        _ s: String, _ font: NSFont, _ color: NSColor, x: CGFloat? = nil, right: CGFloat? = nil, y: CGFloat? = nil,
        maxWidth: CGFloat = .greatestFiniteMagnitude, lineBreak: NSLineBreakMode = .byTruncatingTail
    ) -> CGFloat {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = lineBreak
        let a = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
        let size = a.size()
        let w = min(ceil(size.width), maxWidth)
        let left = x ?? ((right ?? 0) - w)
        a.draw(with: NSRect(x: left, y: y ?? (bounds.height - size.height) / 2, width: w, height: size.height),
               options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        return w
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
