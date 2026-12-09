import AutowebCore
import SwiftUI

/// An unpacked extension that the person configured, as the Extensions section lists it.
struct SettingsExtensionItem: Identifiable, Equatable {
    var id: String
    var name: String
    var version: String?
    var path: String
}

/// A stored virtual passkey, without its private key.
struct SettingsPasskeyItem: Identifiable, Equatable {
    var id: String
    var profile: String
    var rpId: String
    var userName: String
    var createdAt: Date

    init(id: String, profile: String, rpId: String, userName: String, createdAt: Date) {
        self.id = id
        self.profile = profile
        self.rpId = rpId
        self.userName = userName
        self.createdAt = createdAt
    }

    init(_ passkey: StoredPasskey) {
        self.init(id: passkey.id, profile: passkey.profile, rpId: passkey.rpId,
                  userName: passkey.userName, createdAt: passkey.createdAt)
    }
}

enum SettingsTheme: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: Self { self }
}

enum SettingsSidebarSide: String, CaseIterable, Identifiable {
    case left, right
    var id: Self { self }
}

enum SettingsDashboardDensity: String, CaseIterable, Identifiable {
    case compact, regular, spacious
    var id: Self { self }
}

/// Window-level look. The owner stores it; the Settings tab only edits it.
struct SettingsAppearance: Equatable {
    var theme: SettingsTheme = .system
    var sidebarSide: SettingsSidebarSide = .left
    var dashboardDensity: SettingsDashboardDensity = .regular
}

/// What the Settings tab shows. A key missing from `globalValues` uses its built-in default.
struct SettingsState: Equatable {
    var globalValues: [ConfigKey: ConfigValue] = [:]
    var extensions: [SettingsExtensionItem] = []
    var passkeys: [SettingsPasskeyItem] = []
}

/// The native Settings tab (`⌘,`, `autoweb://settings[/<section>]`). It holds no data of its own: every change goes
/// out through a callback, and the owner sends back a new `state`.
struct SettingsView: View {
    @Binding var section: SettingsSection
    @Binding var appearance: SettingsAppearance
    let state: SettingsState
    /// Sets the global value for a key, or clears it (back to the default) with nil.
    let onSetConfig: (ConfigKey, String?) -> Void
    /// Removes the extension with this id.
    let onRemoveExtension: (String) -> Void
    /// Deletes the passkey with this id from this profile.
    let onDeletePasskey: (String, String) -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Form { content }
                .formStyle(.grouped)
        }
        .frame(minWidth: 520, minHeight: 420)
        .onExitCommand(perform: onClose)
    }

    private var header: some View {
        HStack {
            Picker("Section", selection: $section) {
                ForEach(SettingsSection.allCases, id: \.self) { item in
                    Label(item.title, systemImage: item.symbol).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Spacer()
            Button("Done", action: onClose).keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    @ViewBuilder private var content: some View {
        switch section {
        case .general: general
        case .appearance: appearanceSection
        case .extensions: extensions
        case .passkeys: passkeys
        }
    }

    // MARK: General

    private var general: some View {
        Section {
            ForEach(ConfigKey.allCases, id: \.self) { key in
                ConfigRow(key: key, value: state.globalValues[key]) { onSetConfig(key, $0) }
            }
        } header: {
            Text("Global defaults")
        } footer: {
            Text("A profile or a workspace can override these values.").foregroundStyle(.secondary)
        }
    }

    // MARK: Appearance

    private var appearanceSection: some View {
        Section("Appearance") {
            Picker("Theme", selection: $appearance.theme) {
                ForEach(SettingsTheme.allCases) { Text($0.rawValue.capitalized).tag($0) }
            }
            Picker("Sidebar", selection: $appearance.sidebarSide) {
                ForEach(SettingsSidebarSide.allCases) { Text($0.rawValue.capitalized).tag($0) }
            }
            Picker("Dashboard density", selection: $appearance.dashboardDensity) {
                ForEach(SettingsDashboardDensity.allCases) { Text($0.rawValue.capitalized).tag($0) }
            }
        }
    }

    // MARK: Extensions

    @ViewBuilder private var extensions: some View {
        Section("Unpacked extensions") {
            if state.extensions.isEmpty {
                Text("No extensions configured.").foregroundStyle(.secondary)
            }
            ForEach(state.extensions) { item in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(item.name)
                            if let version = item.version { Text(version).foregroundStyle(.secondary) }
                        }
                        Text(item.path).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    Button("Remove", role: .destructive) { onRemoveExtension(item.id) }
                }
            }
        }
    }

    // MARK: Passkeys

    @ViewBuilder private var passkeys: some View {
        Section("Virtual passkeys") {
            if state.passkeys.isEmpty {
                Text("No passkeys stored.").foregroundStyle(.secondary)
            }
            ForEach(state.passkeys) { item in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.rpId)
                        Text("\(item.userName) · \(item.profile) · \(item.createdAt.formatted(date: .abbreviated, time: .omitted))")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Button("Delete", role: .destructive) { onDeletePasskey(item.id, item.profile) }
                }
            }
        }
    }
}

/// One global config key. "Default" clears the global value, so the built-in default applies.
private struct ConfigRow: View {
    let key: ConfigKey
    let value: ConfigValue?
    let set: (String?) -> Void
    @State private var draft = ""

    var body: some View {
        LabeledContent {
            control
        } label: {
            Text(key.rawValue)
            Text(key.meaning(for: value ?? key.defaultValue)).font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var control: some View {
        switch key.valueKind {
        case .toggle:
            Picker("", selection: Binding(get: { value?.boolValue }, set: { set($0.map { $0 ? "on" : "off" }) })) {
                Text("Default (\(key.defaultDisplayValue))").tag(Bool?.none)
                Text("On").tag(Bool?.some(true))
                Text("Off").tag(Bool?.some(false))
            }
            .labelsHidden().fixedSize()
        case .integer, .proxy:
            HStack(spacing: 6) {
                TextField(key.defaultDisplayValue, text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: key.valueKind == .proxy ? 200 : 70)
                    .multilineTextAlignment(key.valueKind == .proxy ? .leading : .trailing)
                    .onSubmit { set(draft.trimmingCharacters(in: .whitespaces).isEmpty ? nil : draft) }
                if value != nil {
                    Button("Reset") { set(nil) }
                }
            }
            .onAppear { draft = value?.displayValue ?? "" }
            .onChange(of: value) { draft = value?.displayValue ?? "" }
        }
    }
}

extension SettingsSection {
    var title: String {
        switch self {
        case .general: "General"
        case .appearance: "Appearance"
        case .extensions: "Extensions"
        case .passkeys: "Passkeys"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .appearance: "paintbrush"
        case .extensions: "puzzlepiece.extension"
        case .passkeys: "person.badge.key"
        }
    }
}
