import AppKit
import CatflapCore
import CatflapMenu
import SwiftUI

/// The schedulers, the caps and the token. Save saves all of it and restarts
/// the schedulers if they or the token changed; running VMs go on.
struct SettingsView: View {
    var save: (SettingsForm) async throws -> Void
    var canSave: (SettingsForm) -> Bool
    var isolation: () -> Isolation
    var tokenStored: () -> Bool
    var hasXcode = false

    @State var form: SettingsForm
    @State var problem: String?
    @State private var notAToken = false
    /// Set at the press, before the model's save starts, so a second press cannot start a second save.
    @State private var saving = false
    @State private var shownIsolation = Isolation(rows: [], checking: true)
    @FocusState private var focus: Field?

    enum Field: Hashable {
        case organization(UUID)
        case token
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("GitHub") {
                    Grid(alignment: .leading) {
                        ForEach($form.github) { $g in
                            GridRow {
                                title("Org")
                                EntryFields {
                                    TextField("Org", text: $g.organization)
                                        .focused($focus, equals: .organization(g.id))
                                    Text("Name")
                                    HStack {
                                        TextField("Name", text: $g.name)
                                        if form.isDuplicate(g.id) { Text("Duplicate").fixedSize() }
                                    }
                                }
                            }
                            GridRow {
                                title("Group")
                                HStack {
                                    TextField("Group", text: $g.group, prompt: Text(GitHubTarget.defaultGroup))
                                    if !g.groupIsValid { Text("Not a group").fixedSize() }
                                }
                            }
                        }
                        GridRow {
                            title("Token")
                            HStack {
                                SecureField("Token", text: $form.token.text, prompt: Text("Paste token"))
                                    .focused($focus, equals: .token)
                                if notAToken { Text("Not a token").fixedSize() }
                                ControlGroup {
                                    Button("Remove", systemImage: "minus") { form.removeLast() }
                                        .disabled(!form.canRemove)
                                    Button("Add", systemImage: "plus") { focus = .organization(form.add()) }
                                }
                                .labelStyle(.iconOnly)
                                .fixedSize()
                            }
                        }
                    }
                    .labelsHidden()
                }
                Section("Caps") {
                    halves {
                        Grid(alignment: .leading) {
                            cap("CPUs per VM", $form.cpus, nil)
                            cap("Memory per VM", $form.memoryGiB, "GB")
                            cap("Disk per VM", $form.diskGiB, "GB")
                        }
                    } right: {
                        Grid(alignment: .leading) {
                            cap("VMs at once", $form.maxVMs, nil)
                            cap("Job timeout", $form.jobLimitMinutes, "min")
                            cap("Start timeout", $form.startLimitMinutes, "min")
                        }
                    }
                }
                Section("Linux") {
                    Grid(alignment: .leading) { accepts(.linux) }
                }
                Section("macOS") {
                    Grid(alignment: .leading) {
                        GridRow {
                            HStack {
                                Toggle(MacBase.runsHere ? "macOS guests" : "macOS guests (needs macOS 27)", isOn: $form.macOS)
                                    .toggleStyle(.checkbox).disabled(!MacBase.runsHere && !form.macOS)
                                Text(form.runnerName(.macOS))
                            }
                            .gridCellColumns(2)
                        }
                        accepts(.macOS)
                    }
                    Grid(alignment: .leading) {
                        GridRow {
                            HStack {
                                Toggle("GPU runner", isOn: $form.macOSGPU).toggleStyle(.checkbox).disabled(!form.macOS)
                                Text(form.runnerName(.macOSGPU)).lineLimit(1).truncationMode(.middle)
                                Text("Weaker isolation").foregroundStyle(.secondary).fixedSize()
                            }
                            .gridCellColumns(2)
                        }
                        accepts(.macOSGPU)
                    }
                    Toggle("Xcode", isOn: $form.macOSXcode).toggleStyle(.checkbox).disabled(!form.macOS || !hasXcode)
                }
                Section {
                    if shownIsolation.rows.isEmpty {
                        Text("Checking")
                    } else {
                        let right = shownIsolation.rows.dropFirst()
                        halves {
                            Grid(alignment: .leading) {
                                ForEach(shownIsolation.rows.prefix(1), id: \.name) { line($0, indent: false) }
                                ForEach(shownIsolation.rows.first?.sub ?? [], id: \.name) { line($0, indent: true) }
                            }
                        } right: {
                            // A check that could not run has only Mac, and its line takes the full width.
                            if !right.isEmpty {
                                Grid(alignment: .leading) {
                                    ForEach(right, id: \.name) { line($0, indent: false) }
                                }
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("Isolation")
                        if shownIsolation.checking { ProgressView().controlSize(.small) }
                    }
                }
            }
            .formStyle(.grouped)
            .textFieldStyle(.roundedBorder)
            HStack {
                if let problem { Text(problem) }
                Spacer()
                Button("Save") {
                    let typed = form
                    saving = true
                    Task {
                        defer { saving = false }
                        do {
                            // The window closes on a save that worked; a reopened one reads what is saved.
                            try await save(typed)
                        } catch is NotAToken {
                            notAToken = true
                            focus = .token
                        } catch {
                            notAToken = false
                            problem = "\(error)"
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(saving || !canSave(form))
            }
            // In line with the grouped boxes, which the system insets 20 points.
            .padding([.horizontal, .bottom], 20)
        }
        // A hand-hosted form gets no width from the system. All of it shows
        // where the screen has room; on a smaller one it scrolls.
        .frame(width: 480)
        .frame(maxHeight: min(960, (NSScreen.main?.visibleFrame.height ?? 820) - 60))
        .onChange(of: focus) {
            if focus == .token { form.token.focus() } else { form.token.blur() }
        }
        .onAppear {
            shownIsolation = isolation()
            focus = form.github.first.map { .organization($0.id) }
        }
        // A check from the menu may end while the window is open.
        // The token's keychain read may answer while the window is open too.
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            shownIsolation = isolation()
            if form.token.stored != tokenStored() { form.token.stored = tokenStored() }
        }
    }

    /// Every field title in the form, so each takes the widest one's width
    /// and every field starts at one x.
    private static let titles = ["Org", "Group", "Token", "Accepts"]

    private func title(_ text: String) -> some View {
        ZStack(alignment: .leading) {
            ForEach(Self.titles, id: \.self) { Text($0).hidden() }
            Text(text)
        }
    }

    /// The labels `guest`'s scale sets accept, apart by spaces.
    private func accepts(_ guest: Guest) -> some View {
        let on = form.runs(guest)
        return GridRow {
            title("Accepts").foregroundStyle(on ? .primary : .secondary)
            HStack {
                TextField("Accepts", text: $form[labels: guest]).labelsHidden().disabled(!on)
                if !form.labelsAreValid(guest) { Text("Not a label").fixedSize() }
            }
        }
    }

    /// Two equal halves of the section's box, so Caps and Isolation share one middle line.
    private func halves(@ViewBuilder _ left: () -> some View, @ViewBuilder right: () -> some View) -> some View {
        HStack(alignment: .top, spacing: 20) {
            left().frame(maxWidth: .infinity, alignment: .leading)
            right().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Label, field, unit: three grid cells, so fields line up with or without a unit.
    private func cap(_ title: String, _ value: Binding<Int>, _ unit: String?) -> some View {
        GridRow {
            Text(title)
            TextField(title, value: value, format: .number.grouping(.never))
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .frame(width: 50)
            Text(unit ?? "").foregroundStyle(.secondary)
        }
    }

    /// Mark, name, word: the word takes what is left of its half, wraps onto
    /// a second line, and is cut in the middle only past that.
    private func line(_ row: Isolation.Row, indent: Bool) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Image(systemName: row.ok ? "checkmark.circle.fill" : "xmark.circle.fill").foregroundStyle(row.ok ? .green : .red)
            Text(row.name).padding(.leading, indent ? 16 : 0).fixedSize()
            Text(row.value).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Org field, Name label, Name field across the whole width: the two
/// fields share what the label leaves, three fifths to Org.
private struct EntryFields: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let height = subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0
        let ideal = subviews.map { $0.sizeThatFits(.unspecified).width }.reduce(0, +) + gaps(subviews)
        return CGSize(width: proposal.width ?? ideal, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let label = subviews[1].sizeThatFits(.unspecified).width
        let free = max(0, bounds.width - label - gaps(subviews))
        let widths = [free * 3 / 5, label, free * 2 / 5]
        var x = bounds.minX
        for (i, view) in subviews.enumerated() {
            view.place(
                at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
                proposal: ProposedViewSize(width: widths[i], height: bounds.height))
            x += widths[i] + (i + 1 < subviews.count ? gap(subviews, i) : 0)
        }
    }

    private func gap(_ subviews: Subviews, _ i: Int) -> CGFloat {
        subviews[i].spacing.distance(to: subviews[i + 1].spacing, along: .horizontal)
    }

    private func gaps(_ subviews: Subviews) -> CGFloat {
        subviews.indices.dropLast().map { gap(subviews, $0) }.reduce(0, +)
    }
}

/// The last console lines of one VM, from memory.
struct LogsView: View {
    var entries: () -> [LogBook.Entry]
    @State var selected: UUID?
    @State private var shown: [LogBook.Entry] = []

    var body: some View {
        let entry = shown.first { $0.id == selected } ?? shown.first
        VStack(spacing: 0) {
            Picker("VM", selection: $selected) {
                ForEach(shown) { e in
                    Text(e.label.isEmpty ? "VM" : e.label).tag(Optional(e.id))
                }
            }
            .labelsHidden()
            .padding(8)
            ScrollViewReader { scroll in
                ScrollView {
                    Text(entry?.lines.joined(separator: "\n") ?? "")
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                    Color.clear.frame(height: 1).id("end")
                }
                .onChange(of: entry?.lines.count) { scroll.scrollTo("end") }
            }
        }
        .frame(minWidth: 560, minHeight: 360)
        .onAppear(perform: reload)
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in reload() }
    }

    private func reload() {
        shown = entries()
        if selected == nil { selected = shown.first?.id }
    }
}

/// One window per kind, made on first use and kept. Its view goes when it
/// closes, so a typed token does not stay in memory.
@MainActor public final class Windows: NSObject, NSWindowDelegate {
    private var all: [String: NSWindow] = [:]

    public override init() {}

    public func windowWillClose(_ notification: Notification) {
        (notification.object as? NSWindow)?.contentViewController = nil
    }

    /// Made or reused, with a fresh view, not shown. A window that is not
    /// resizable takes its view's size.
    func window<V: View>(_ title: String, _ view: V, resizable: Bool) -> NSWindow {
        let window = all[title] ?? NSWindow(
            contentRect: .zero, styleMask: resizable ? [.titled, .closable, .resizable] : [.titled, .closable],
            backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.delegate = self
        let host = NSHostingController(rootView: view)
        if !resizable { host.sizingOptions = [.preferredContentSize] }
        window.contentViewController = host
        if !resizable { window.setContentSize(host.view.fittingSize) }
        all[title] = window
        return window
    }

    func show<V: View>(_ title: String, _ view: V) { present(window(title, view, resizable: true)) }

    /// The Settings window for `bar`, as the menu opens it.
    public func settings<C>(_ bar: MenuBar<C>) -> NSWindow {
        let window = window("Settings", SettingsView.of(bar), resizable: false)
        window.level = .floating
        bar.closeSettings = { [weak window] in window?.close() }
        return window
    }

    public func showSettings<C>(_ bar: MenuBar<C>) { present(settings(bar)) }

    private func present(_ window: NSWindow) {
        window.center()
        // Deprecated, but the cooperative `activate()` is refused to an
        // accessory app while another app is frontmost; this still forces it.
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        // In front even if activation comes late.
        window.orderFrontRegardless()
    }
}

extension SettingsView {
    static func of<C>(_ bar: MenuBar<C>) -> SettingsView {
        SettingsView(
            save: { try await bar.save($0) }, canSave: { bar.canSave($0) },
            isolation: { bar.isolation }, tokenStored: { bar.tokenIsSet }, hasXcode: bar.macHasXcode,
            form: bar.form(), problem: bar.settingsProblem)
    }
}
