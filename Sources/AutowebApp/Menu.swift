import AppKit

/// The menu bar. Each window command targets MainWindow directly, so it works whatever holds the keyboard; the Edit
/// items go through the responder chain, so pages, the palette and the bars' fields copy and paste as usual.
@MainActor
enum MainMenu {
    static func install(for main: MainWindow) {
        let bar = MenuBar()

        let app = submenu(bar, "Autoweb")
        app.addItem(withTitle: "About Autoweb", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        item(app, "Settings…", #selector(MainWindow.showSettings(_:)), ",", main)
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Autoweb", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let others = app.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        others.keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        // AWApplication.terminate: closes every browser first, so CEF shuts down cleanly.
        app.addItem(withTitle: "Quit Autoweb", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let file = submenu(bar, "File")
        item(file, "New Tab", #selector(MainWindow.newTab(_:)), "t", main)
        item(file, "New Workspace…", #selector(MainWindow.newWorkspace(_:)), "n", main, [.command, .shift])
        item(file, "Open Location…", #selector(MainWindow.openLocation(_:)), "l", main)
        file.addItem(.separator())
        item(file, "Close Tab", #selector(MainWindow.closeTab(_:)), "w", main)

        let edit = submenu(bar, "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z").keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        item(edit, "Find…", #selector(MainWindow.showFind(_:)), "f", main)
        item(edit, "Find Next", #selector(MainWindow.findNext(_:)), "g", main)
        item(edit, "Find Previous", #selector(MainWindow.findPrevious(_:)), "g", main, [.command, .shift])
        edit.addItem(.separator())
        item(edit, "Autofill with 1Password…", #selector(MainWindow.autofillWithOnePassword(_:)), "\\", main)

        let view = submenu(bar, "View")
        item(view, "Toggle Sidebar", #selector(MainWindow.toggleSidebar(_:)), "s", main)
        item(view, "Dashboard", #selector(MainWindow.toggleDashboard(_:)), "d", main)
        view.addItem(.separator())
        item(view, "Zoom In", #selector(MainWindow.zoomIn(_:)), "+", main)
        // ⌘= is ⌘+ without Shift on most layouts.
        let zoomInEquals = item(view, "Zoom In", #selector(MainWindow.zoomIn(_:)), "=", main)
        zoomInEquals.isHidden = true
        zoomInEquals.allowsKeyEquivalentWhenHidden = true
        item(view, "Zoom Out", #selector(MainWindow.zoomOut(_:)), "-", main)
        item(view, "Actual Size", #selector(MainWindow.actualSize(_:)), "0", main)
        view.addItem(.separator())
        item(view, "Reload Page", #selector(MainWindow.reloadPage(_:)), "r", main)
        item(view, "Back", #selector(MainWindow.goBack(_:)), "[", main)
        item(view, "Forward", #selector(MainWindow.goForward(_:)), "]", main)

        let window = submenu(bar, "Window")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(.separator())
        item(window, "Show Browser", #selector(MainWindow.showForPerson(_:)), "0", main, [.command, .shift])
        item(window, "Tab Switcher", #selector(MainWindow.switchTab(_:)), "k", main)
        // The window's key monitor takes ⌃⇥ first, to pick on letting go of ⌃; a click here opens the same list.
        item(window, "Recent Tabs", #selector(MainWindow.showRecentTabs(_:)), "\t", main, [.control])
        item(window, "Show Previous Tab", #selector(MainWindow.showPreviousTab(_:)), "[", main, [.command, .shift])
        item(window, "Show Next Tab", #selector(MainWindow.showNextTab(_:)), "]", main, [.command, .shift])
        window.addItem(.separator())
        for number in 1...9 {
            let title = number == 9 ? "Show Last Tab" : "Show Tab \(number)"
            item(window, title, #selector(MainWindow.showTabNumber(_:)), "\(number)", main).tag = number
        }

        NSApp.mainMenu = bar
        NSApp.windowsMenu = window
    }

    /// Drops the keys agents send, which Chrome hands back when the page leaves them alone (AgentKeys).
    private final class MenuBar: NSMenu {
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            // AppKit calls menus on the main thread.
            MainActor.assumeIsolated { AgentKeys.owns } || super.performKeyEquivalent(with: event)
        }
    }

    private static func submenu(_ bar: NSMenu, _ title: String) -> NSMenu {
        let menu = NSMenu(title: title)
        bar.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
        return menu
    }

    @discardableResult
    private static func item(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String, _ target: AnyObject,
                             _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = target
        return item
    }
}
