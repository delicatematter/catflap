import AppKit

/// An accessory app has no main menu unless it makes one, and AppKit finds
/// the key equivalents for Cut, Copy, Paste, Select All and Undo only in the
/// main menu. Without it Cmd+V did nothing in Settings. The menu bar never
/// shows this menu; only its key equivalents are used.
@MainActor public func installMainMenu(_ app: NSApplication) {
    let edit = NSMenu(title: "Edit")
    edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
    edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
    edit.addItem(.separator())
    edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

    // AppKit takes the first item as the application menu.
    let main = NSMenu()
    let appItem = NSMenuItem(title: "Catflap", action: nil, keyEquivalent: "")
    appItem.submenu = NSMenu(title: "Catflap")
    main.addItem(appItem)
    let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
    editItem.submenu = edit
    main.addItem(editItem)
    app.mainMenu = main
}
