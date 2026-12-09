import AppKit
import SwiftUI

/// From the window's top edge: back, forward, reload and new tab beside the traffic lights, the displayed tab's
/// address, then every workspace with its tabs.
struct SidebarView: View {
    let model: BrowserModel
    let window: MainWindow

    var body: some View {
        VStack(spacing: 0) {
            controls
            HStack(spacing: 4) {
                AddressPill(model: model) { window.openAddressPalette(newTab: false) }
                OnePasswordButton(tab: model.displayedTab) { window.autofillWithOnePassword(nil) }
            }
            .padding(.horizontal, 10).padding(.bottom, 8)
            if let problem = model.workspacesProblem {
                WorkspacesWarning(text: problem) { model.workspacesProblem = nil }
                    .padding(.horizontal, 10).padding(.bottom, 8)
            }
            tabList
            UsageFooter(usage: window.usage, model: model) { window.toggleDashboard(nil) }
        }
        .ignoresSafeArea(.container, edges: .top)
    }

    private var controls: some View {
        let tab = model.displayedTab
        return HStack(spacing: 2) {
            Spacer(minLength: 0)
            NavButton(symbol: "chevron.left", help: "Back (⌘[)", enabled: tab?.canGoBack == true) { window.goBack(nil) }
            NavButton(symbol: "chevron.right", help: "Forward (⌘])", enabled: tab?.canGoForward == true) { window.goForward(nil) }
            NavButton(symbol: "arrow.clockwise", help: "Reload (⌘R)", enabled: tab != nil) { window.reloadPage(nil) }
            NavButton(symbol: "plus", help: "New Tab (⌘T)", enabled: true) { window.newTab(nil) }
        }
        // Clear of the traffic lights, in the title bar's band.
        .padding(.leading, 78).padding(.trailing, 8)
        .frame(height: 38)
    }

    private var tabList: some View {
        List(selection: Binding(
            get: { model.displayedTabID },
            set: { id in
                // Only a click changes the selection; an agent's display already set it.
                if let id, id != model.displayedTabID { window.show(id) }
            })) {
            ForEach(model.workspaces, id: \.name) { workspace in
                Section {
                    ForEach(workspace.tabs, id: \.id) { tab in
                        TabRow(tab: tab, working: workspace.isWorking && tab.id == workspace.currentTabID) {
                            window.browser?.personClose(tab)
                        }
                        .tag(tab.id)
                        .contextMenu {
                            Button("Close Tab") { window.browser?.personClose(tab) }
                            Button("New Tab in \(workspace.name)") { window.openAddressPalette(newTab: true, in: workspace) }
                        }
                    }
                } header: {
                    WorkspaceHeader(workspace: workspace, window: window)
                }
            }
        }
        .listStyle(.sidebar)
        .environment(\.defaultMinListRowHeight, 22)
    }
}

/// Autoweb's CPU and memory, with the breakdown per process group on hover, and the Dashboard's button.
private struct UsageFooter: View {
    let usage: UsageSampler
    let model: BrowserModel
    let toggleDashboard: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "gauge.with.dots.needle.33percent").foregroundStyle(.secondary)
            Text(usage.summary ?? "Measuring…")
                .monospacedDigit().lineLimit(1).foregroundStyle(.secondary)
                .help(usage.tooltip ?? "CPU and memory of Autoweb and its helper processes")
            Spacer(minLength: 0)
            Button(action: toggleDashboard) {
                Image(systemName: "square.grid.2x2").symbolVariant(model.dashboardOpen ? .fill : .none)
            }
            .buttonStyle(.borderless)
            .help("Dashboard (⌘D)")
        }
        .font(.system(size: 11))
        .padding(.horizontal, 12).frame(height: 30)
    }
}

private struct NavButton: View {
    let symbol: String
    let help: String
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium)).frame(width: 26, height: 24)
        }
        .buttonStyle(.borderless)
        .disabled(!enabled)
        .help(help)
    }
}

/// The displayed tab's address; a click opens the address palette, as ⌘L does.
private struct AddressPill: View {
    let model: BrowserModel
    let open: () -> Void

    var body: some View {
        let url = model.displayedTab?.url ?? ""
        let shown = url == "about:blank" ? "" : url
        Button(action: open) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                Text(shown.isEmpty ? "Search or enter address" : Self.short(shown))
                    .foregroundStyle(shown.isEmpty ? .secondary : .primary)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).frame(height: 28)
            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(shown.isEmpty ? "Open an address (⌘L)" : shown)
    }

    /// The host and path, without the scheme or a trailing slash.
    static func short(_ url: String) -> String {
        guard let components = URLComponents(string: url), let host = components.host, !host.isEmpty else { return url }
        let path = components.path == "/" ? "" : components.path
        return host + path
    }
}

/// Opens the 1Password picker for the displayed tab, as ⌘\ does. It turns orange when the page asks for a sign-in,
/// so the person finds it when an agent did not hand the sign-in over with `autoweb ask`.
private struct OnePasswordButton: View {
    let tab: Tab?
    let open: () -> Void

    var body: some View {
        let signIn = tab?.loginVerdict.isRequired == true
        Button(action: open) {
            Image(systemName: "key.fill")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(signIn ? Color.white : Color.secondary)
                .frame(width: 28, height: 28)
                .background(signIn ? Color.orange : Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(tab == nil)
        .help(signIn ? "This page asks for a sign-in. Fill a login from 1Password (⌘\\)"
                     : "Fill a login from 1Password (⌘\\)")
        .accessibilityLabel("1Password")
    }
}

private struct WorkspaceHeader: View {
    let workspace: Workspace
    let window: MainWindow

    var body: some View {
        HStack(spacing: 6) {
            Label(workspace.name, systemImage: "square.stack").labelStyle(.titleAndIcon)
                .font(.system(size: 12, weight: .semibold))
            Spacer(minLength: 8)
            ProfileBadge(profileName: workspace.profileName)
        }
        .contextMenu {
            Button("New Tab") { window.openAddressPalette(newTab: true, in: workspace) }
            Button("Close Workspace") { window.browser?.personCloseWorkspace(workspace) }
        }
    }
}

/// `ephemeral` for a workspace's own in-memory profile, else the shared named profile.
private struct ProfileBadge: View {
    let profileName: String?

    var body: some View {
        Text(profileName ?? "ephemeral")
            .font(.system(size: 10, weight: .medium))
            .padding(.horizontal, 6).padding(.vertical, 1)
            .foregroundStyle(profileName == nil ? Color.secondary : Color.accentColor)
            .background((profileName == nil ? Color.secondary : Color.accentColor).opacity(0.14), in: Capsule())
            .help(profileName.map { "Profile \($0): logins shared with every workspace that uses it" }
                ?? "In-memory profile: nothing is kept after the workspace closes")
    }
}

private struct TabRow: View {
    let tab: Tab
    /// An agent's command runs on this tab's workspace, and this is the tab the agent drives.
    let working: Bool
    let close: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 0) {
                Text(title).lineLimit(1).truncationMode(.tail)
                if !tab.title.isEmpty, !tab.url.isEmpty, tab.url != "about:blank" {
                    Text(AddressPill.short(tab.url)).font(.caption2).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
            ActivityDot(asking: tab.askMessage, working: working)
            ZStack {
                if hovering {
                    Button(action: close) { Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)) }
                        .buttonStyle(.borderless)
                        .help("Close Tab (⌘W)")
                }
            }
            .frame(width: 14)
        }
        .onHover { hovering = $0 }
    }

    private var title: String {
        if !tab.title.isEmpty { return tab.title }
        return tab.url.isEmpty || tab.url == "about:blank" ? "New Tab" : AddressPill.short(tab.url)
    }
}

/// Orange while the agent waits for the person (`ask`), green while its command runs.
private struct ActivityDot: View {
    let asking: String?
    let working: Bool

    var body: some View {
        if let asking {
            Circle().fill(Color.orange).frame(width: 7, height: 7).help("The agent asks you: \(asking)")
        } else if working {
            Circle().fill(Color.green).frame(width: 7, height: 7).help("An agent command is running")
        }
    }
}

/// ⇧⌘N's sheet. `create` returns an error message, or nil once the workspace is open.
struct NewWorkspaceForm: View {
    let create: (String, String?) -> String?
    let cancel: () -> Void
    @State private var name: String
    @State private var profile = ""
    @State private var error: String?

    init(name: String, create: @escaping (String, String?) -> String?, cancel: @escaping () -> Void) {
        _name = State(initialValue: name)
        self.create = create
        self.cancel = cancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("New Workspace").font(.headline)
            TextField("Name", text: $name)
            TextField("Profile (empty: ephemeral)", text: $profile)
            Text("A named profile keeps its logins and is shared with every workspace that uses it.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let error {
                Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
                Button("Create", action: submit).keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(16)
        .frame(width: 340)
    }

    private func submit() {
        let profile = profile.trimmingCharacters(in: .whitespaces)
        error = create(name.trimmingCharacters(in: .whitespaces), profile.isEmpty ? nil : profile)
    }
}

/// workspaces.json could not be read at launch. A note in the sidebar, never an alert: an alert would take focus.
private struct WorkspacesWarning: View {
    let text: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
            Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(action: dismiss) { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .help("Hide this note")
        }
        .padding(8)
        .background(.yellow.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }
}
