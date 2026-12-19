import AppKit
import CatflapCore
import SwiftUI

/// The schedulers, the caps and the token. Saving restarts the schedulers;
/// running VMs go on.
struct SettingsView: View {
    var save: (SettingsForm) async throws -> Void
    var setToken: (Data) throws -> Void
    var removeToken: () throws -> Void
    var tokenIsSet: () -> Bool

    @State var form: SettingsForm
    @State var problem: String?
    @State private var token = ""
    @State private var tokenSet = false

    var body: some View {
        Form {
            Section("GitHub") {
                ForEach($form.github) { $g in
                    HStack {
                        TextField("Address", text: $g.url, prompt: Text(verbatim: "https://github.com/OWNER/REPO"))
                        TextField("Name", text: $g.name, prompt: Text("runs-on label")).frame(width: 140)
                        Button {
                            form.github.removeAll { $0.id == g.id }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                    }
                    .labelsHidden()
                }
                Button("Add GitHub") { form.github.append(.init()) }
                LabeledContent("Token") {
                    HStack {
                        Text(tokenSet ? "Set" : "Not set").foregroundStyle(.secondary)
                        if tokenSet {
                            Button("Remove") { run { try removeToken() } }
                        }
                    }
                }
                HStack {
                    SecureField("New token", text: $token)
                    Button(tokenSet ? "Replace" : "Add") {
                        // A typo keeps the field and the stored token.
                        guard (try? readGitHubToken(Data(token.utf8))) != nil else {
                            problem = "Not a token"
                            return
                        }
                        run { try setToken(Data(token.utf8)) }
                        if problem == nil { token = "" }
                    }
                    .disabled(token.isEmpty)
                }
            }
            Section("Caps") {
                number("CPUs per VM", $form.cpus)
                number("Memory per VM, GB", $form.memoryGiB)
                number("Disk per VM, GB", $form.diskGiB)
                number("VMs at once", $form.maxVMs)
                number("Job limit, minutes", $form.jobLimitMinutes)
                number("Start limit, minutes", $form.startLimitMinutes)
            }
            HStack {
                if let problem { Text(problem).foregroundStyle(.red).lineLimit(2) }
                Spacer()
                Button("Save") {
                    let form = form
                    Task {
                        do {
                            try await save(form)
                            problem = nil
                        } catch {
                            problem = "\(error)"
                        }
                    }
                }.keyboardShortcut(.defaultAction)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize()
        .onAppear { tokenSet = tokenIsSet() }
    }

    private func number(_ title: String, _ value: Binding<Int>) -> some View {
        TextField(title, value: value, format: .number.grouping(.never)).multilineTextAlignment(.trailing)
    }

    private func run(_ body: () throws -> Void) {
        do {
            try body()
            problem = nil
        } catch {
            problem = "\(error)"
        }
        tokenSet = tokenIsSet()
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
@MainActor final class Windows: NSObject, NSWindowDelegate {
    private var all: [String: NSWindow] = [:]

    func windowWillClose(_ notification: Notification) {
        (notification.object as? NSWindow)?.contentViewController = nil
    }

    func show<V: View>(_ title: String, _ view: V) {
        let window = all[title] ?? NSWindow(
            contentRect: .zero, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentViewController = NSHostingController(rootView: view)
        all[title] = window
        window.center()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}
