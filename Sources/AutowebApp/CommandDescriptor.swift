import AutowebCore

/// How Browser runs one command: whether it waits in the workspace's queue, whether it needs the current tab's page,
/// and what happens around it. One table, so a command that only reads state cannot wake an unloaded tab, answer a
/// dialog the agent still has to see, or make the Dashboard think the tab was used.
struct CommandDescriptor {
    enum Execution: Equatable {
        /// Runs at once, beside the workspace's queue: it reads or changes app, profile or config state, or closes
        /// workspaces. It never waits behind a long command.
        case immediate
        /// Runs in the workspace's queue, one at a time, in arrival order.
        case queued(tab: TabRequirement)
    }

    enum TabRequirement: Equatable {
        /// Leaves the workspace's current tab as it is: unloaded stays unloaded, frozen stays frozen.
        case none
        /// Loads and thaws the current tab before the command runs.
        case loaded
    }

    enum LoginProbe: Equatable {
        case none
        /// The reply is a page the agent goes on to read or act on.
        case always
        /// Only when the command moved the tab to another page.
        case onMove
    }

    let execution: Execution
    /// Answers dialogs nobody answered first: a dialog holds its page, and every DevTools call on it, until then.
    let dismissDialogs: Bool
    /// The Dashboard shows the command as the tab's last one, with a fresh picture.
    let recordDashboardUse: Bool
    /// The page ran with the agent's input, so a site may have made or used a WebAuthn credential.
    let syncPasskeysAfter: Bool
    let loginProbe: LoginProbe
}

enum CommandDescriptors {
    static func descriptor(for command: String) -> CommandDescriptor? {
        table[command]
    }

    /// Stops the app at launch when a command in `CommandRegistry` has no descriptor, or a descriptor names no command.
    static func verifyCoverage() {
        let described = Set(table.keys)
        let registered = Set(CommandRegistry.commands.map(\.name))
        precondition(described == registered,
                     "CommandDescriptors.table is out of step with CommandRegistry: missing \(registered.subtracting(described).sorted()), "
                         + "unknown \(described.subtracting(registered).sorted())")
    }

    private static let immediate = CommandDescriptor(
        execution: .immediate, dismissDialogs: false, recordDashboardUse: false, syncPasskeysAfter: false, loginProbe: .none)

    /// A command on the current tab's page.
    private static func page(syncPasskeys: Bool = false, probe: CommandDescriptor.LoginProbe = .none) -> CommandDescriptor {
        CommandDescriptor(execution: .queued(tab: .loaded), dismissDialogs: true, recordDashboardUse: true,
                          syncPasskeysAfter: syncPasskeys, loginProbe: probe)
    }

    /// A command that keeps the workspace's order but leaves its current tab as it is.
    private static func workspace(dismissDialogs: Bool = false, recordUse: Bool = false, syncPasskeys: Bool = false,
                                  probe: CommandDescriptor.LoginProbe = .none) -> CommandDescriptor {
        CommandDescriptor(execution: .queued(tab: .none), dismissDialogs: dismissDialogs, recordDashboardUse: recordUse,
                          syncPasskeysAfter: syncPasskeys, loginProbe: probe)
    }

    /// A duplicate key here stops the app at launch, as a missing one does in `verifyCoverage`.
    static let table: [String: CommandDescriptor] = [
        // Navigation
        "open": page(syncPasskeys: true, probe: .always),
        "goto": page(syncPasskeys: true, probe: .always),
        "back": page(syncPasskeys: true, probe: .always),
        "forward": page(syncPasskeys: true, probe: .always),
        "reload": page(syncPasskeys: true, probe: .always),
        "history": page(),

        // Reading
        "snapshot": page(probe: .always),
        "find": page(),
        "markdown": page(),
        "forms": page(),
        "tables": page(),
        "links": page(),
        "eval": page(syncPasskeys: true, probe: .onMove),

        // Input
        "click": page(syncPasskeys: true, probe: .onMove),
        "check": page(syncPasskeys: true),
        "uncheck": page(syncPasskeys: true),
        "hover": page(),
        "drag": page(),
        "fill": page(syncPasskeys: true),
        "select": page(syncPasskeys: true),
        "type": page(syncPasskeys: true),
        "press": page(syncPasskeys: true, probe: .onMove),
        "scroll": page(),
        "highlight": page(),
        "mouse move": page(),
        "mouse down": page(),
        "mouse up": page(syncPasskeys: true),
        "mouse click": page(syncPasskeys: true),
        "mouse wheel": page(),
        "key down": page(),
        "key up": page(syncPasskeys: true),
        "key press": page(syncPasskeys: true),
        "wait": page(syncPasskeys: true, probe: .onMove),
        "upload": page(),
        "download": page(),
        "ask": page(syncPasskeys: true),

        // Page output and state
        "screenshot": page(),
        "pdf": page(),
        "viewport get": page(),
        "viewport resize": page(),
        "viewport emulate": page(),
        "permissions grant": page(),
        "permissions reset": page(),
        "net list": page(),
        "net show": page(),
        "net export": page(),
        "net clear": page(),
        "net mock": page(),
        "net mocks": page(),
        "net unmock": page(),
        "console list": page(),
        "console clear": page(),
        "cookie list": page(),
        "cookie get": page(),
        "cookie set": page(),
        "cookie delete": page(),
        "cookie clear": page(),
        "storage list": page(),
        "storage get": page(),
        "storage set": page(),
        "storage delete": page(),
        "storage clear": page(),
        "state save": page(),
        "state load": page(),
        "cdp call": page(syncPasskeys: true),
        "video start": page(),

        // Dialogs: an unloaded tab has none, and answering one is the command's own job.
        "dialog accept": workspace(recordUse: true, syncPasskeys: true),
        "dialog dismiss": workspace(recordUse: true, syncPasskeys: true),
        "dialog status": workspace(recordUse: true),

        // Tabs and the window
        "tab new": workspace(recordUse: true, probe: .always),
        // The current tab loads first: its sessionStorage is what the new tab gets.
        "tab clone": page(probe: .always),
        "tab list": workspace(),
        "tab select": workspace(recordUse: true),
        "tab close": workspace(recordUse: true),
        "show": workspace(recordUse: true),
        "clipboard get": workspace(),
        "clipboard set": workspace(),
        // Holds the workspace's queue for every step; each step loads the tab and records its own use.
        "batch": workspace(),

        // Workspace devices: they reach only loaded tabs, and a tab that loads later gets them when it starts.
        "geo set": workspace(dismissDialogs: true),
        "geo clear": workspace(dismissDialogs: true),
        "media set": workspace(dismissDialogs: true),
        "media clear": workspace(dismissDialogs: true),
        "video pause": workspace(),
        "video resume": workspace(),
        "video stop": workspace(),

        // Reads and app state
        "geo get": immediate,
        "media get": immediate,
        "video status": immediate,
        "adblock status": immediate,
        "adblock update": immediate,
        "passkey list": immediate,
        "passkey delete": immediate,
        "version": immediate,
        "help": immediate,
        "dashboard": immediate,
        // Reads the workspace's activity log; it never waits behind a running command or wakes a tab.
        "log": immediate,
        "close": immediate,
        "quit": immediate,
        "ws list": immediate,
        "ws status": immediate,
        "ws close": immediate,
        "ws close-all": immediate,
        "profile list": immediate,
        "profile delete": immediate,
        "profile proxy set": immediate,
        "profile proxy unset": immediate,
        "cdp url": immediate,
        "cdp targets": immediate,
        "ext list": immediate,
        "ext load": immediate,
        "ext remove": immediate,
        "config get": immediate,
        "config set": immediate,
        "config unset": immediate,
        "config list": immediate,

        // The CLI runs these itself; the app only says so.
        "install cli": immediate,
        "install skill": immediate,
        "update check": immediate,
        "update install": immediate,
        "serve start": immediate,
        "serve install": immediate,
        "serve uninstall": immediate,
        "serve status": immediate,
        "mcp": immediate,
    ]
}
