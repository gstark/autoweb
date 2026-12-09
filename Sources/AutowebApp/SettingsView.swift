import AppKit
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

    /// nil follows the Mac's own setting.
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

/// Window-level look. The owner stores it; the Settings tab only edits it.
struct SettingsAppearance: Equatable {
    static let chromeScaleRange: ClosedRange<Double> = 0.85...1.60
    static let chromeScaleStep: Double = 0.05

    var theme: SettingsTheme = .system
    /// Scale factor for browser chrome (sidebar, Dashboard, toolbars, overlays); 1.0 is default.
    var chromeScale: Double = 1.0

    static func clampedChromeScale(_ value: Double) -> Double {
        guard value.isFinite else { return 1.0 }
        let clamped = min(max(value, chromeScaleRange.lowerBound), chromeScaleRange.upperBound)
        return (clamped / chromeScaleStep).rounded() * chromeScaleStep
    }
}

private struct ChromeScaleKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1.0
}

extension EnvironmentValues {
    var chromeScale: CGFloat {
        get { self[ChromeScaleKey.self] }
        set { self[ChromeScaleKey.self] = newValue }
    }
}

/// Maps a chrome scale factor to the closest native AppKit/SwiftUI control size for segmented pickers and buttons.
func chromeControlSize(for scale: CGFloat) -> ControlSize {
    if scale < 0.95 { return .small }
    if scale >= 1.20 { return .large }
    return .regular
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
    /// Sets the global value for a key, or clears it (back to the default) with nil. false when the value was refused.
    let onSetConfig: (ConfigKey, String?) -> Bool
    /// Removes the extension with this id.
    let onRemoveExtension: (String) -> Void
    /// Deletes the passkey with this id from this profile.
    let onDeletePasskey: (String, String) -> Void
    let onClose: () -> Void
    /// Room above the header for the window's see-through title bar; the background still reaches the top.
    var topInset: CGFloat = 0

    /// Every key except `proxy`: a proxy can carry a password from `--secret-cmd`, and a text field here would show it.
    /// The CLI sets the global proxy (`autoweb config set proxy <url> --global`).
    static let editableGlobalKeys: [ConfigKey] = [
        .autoplay, .backForwardCache, .images, .backgroundAudio, .unload, .unloadMinutes, .closeUnusedDays, .adblock,
    ]

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Form { content }
                .formStyle(.grouped)
        }
        .padding(.top, topInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .onExitCommand(perform: onClose)
    }

    private var header: some View {
        let scale = CGFloat(appearance.chromeScale)
        return HStack {
            Picker("Section", selection: $section) {
                ForEach(SettingsSection.allCases, id: \.self) { item in
                    Label(item.title, systemImage: item.symbol).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .controlSize(chromeControlSize(for: scale))
            Spacer()
            Button("Done", action: onClose)
                .controlSize(chromeControlSize(for: scale))
                .keyboardShortcut(.cancelAction)
        }
        .font(.system(size: (13 * scale).rounded()))
        .padding(.horizontal, 16).padding(.vertical, (10 * scale).rounded())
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
            ForEach(Self.editableGlobalKeys, id: \.self) { key in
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
        Section {
            Picker("Theme", selection: $appearance.theme) {
                ForEach(SettingsTheme.allCases) { Text($0.rawValue.capitalized).tag($0) }
            }
            LabeledContent {
                HStack(spacing: 10) {
                    Slider(
                        value: $appearance.chromeScale,
                        in: SettingsAppearance.chromeScaleRange,
                        step: SettingsAppearance.chromeScaleStep
                    )
                    .frame(width: 180)
                    Text("\(Int((appearance.chromeScale * 100).rounded()))%")
                        .monospacedDigit()
                        .frame(width: 44, alignment: .trailing)
                    if abs(appearance.chromeScale - 1.0) > 0.001 {
                        Button("Reset") { appearance.chromeScale = 1.0 }
                    }
                }
            } label: {
                Text("Chrome size")
                Text("Text, icons, and buttons in the sidebar, Dashboard, and toolbars.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Appearance")
        } footer: {
            Text("Web page zoom is controlled separately with ⌘+ and ⌘-.").foregroundStyle(.secondary)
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
    let set: (String?) -> Bool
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
            Picker("", selection: Binding(get: { value?.boolValue }, set: { _ = set($0.map { $0 ? "on" : "off" }) })) {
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
                    .onSubmit(submit)
                if value != nil {
                    Button("Reset") { _ = set(nil) }
                }
            }
            .onAppear { draft = value?.displayValue ?? "" }
            .onChange(of: value) { draft = value?.displayValue ?? "" }
        }
    }

    /// A refused value goes back to the stored one at once, so the field never shows text that is not in effect.
    private func submit() {
        let trimmed = draft.trimmingCharacters(in: .whitespaces)
        if !set(trimmed.isEmpty ? nil : trimmed) {
            draft = value?.displayValue ?? ""
        } else if trimmed.isEmpty {
            draft = ""
        } else if let normalized = try? ConfigValue.validate(key: key, rawValue: trimmed).displayValue {
            draft = normalized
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
