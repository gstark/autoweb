import AppKit
import AutowebCore
import SwiftUI

/// The activity drawer over the bottom right of the content area: the displayed workspace's recent agent commands,
/// newest first, with status, time, duration and any error. Only the person opens it (View → Activity Log, ⇧⌘L, or
/// the sidebar footer); no agent command shows it.
struct ActivityDrawerView: View {
    let model: BrowserModel
    let onClose: () -> Void
    @Environment(\.chromeScale) private var scale

    /// The workspace of the displayed tab, else the only open workspace.
    private var workspace: Workspace? {
        model.displayedTab?.workspace ?? (model.workspaces.count == 1 ? model.workspaces.first : nil)
    }

    var body: some View {
        let workspace = workspace
        let entries = workspace.map { Array($0.activity.entries.reversed()) } ?? []
        VStack(spacing: 0) {
            header(workspace, count: entries.count)
            Divider()
            if let workspace, !entries.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(entries) { entry in
                            ActivityRow(entry: entry, workspace: workspace.name)
                            Divider().opacity(0.5)
                        }
                    }
                }
            } else {
                Text(workspace == nil ? "Show a tab to see its workspace's commands" : "No commands yet")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .font(.system(size: (12 * scale).rounded()))
        .frame(width: (420 * scale).rounded(), height: (300 * scale).rounded())
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10 * scale, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10 * scale, style: .continuous).strokeBorder(.separator))
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
        .padding(4)
    }

    private func header(_ workspace: Workspace?, count: Int) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "list.bullet.rectangle").foregroundStyle(.secondary)
            Text("Activity").fontWeight(.semibold)
            if let workspace {
                Text(workspace.name).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if let workspace {
                Button("Clear") { workspace.activity.clear() }
                    .buttonStyle(.borderless)
                    .disabled(count == 0)
                    .help("Forget this workspace's recorded commands")
            }
            Button(action: onClose) { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .help("Close (⇧⌘L)")
        }
        .padding(.horizontal, 10 * scale)
        .frame(height: (32 * scale).rounded())
    }
}

private struct ActivityRow: View {
    let entry: WorkspaceActivityEntry
    let workspace: String
    @Environment(\.chromeScale) private var scale

    private static let time: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle()
                .fill(entry.ok ? Color.green : Color.red)
                .frame(width: (7 * scale).rounded(), height: (7 * scale).rounded())
                .accessibilityLabel(entry.ok ? "ok" : "error")
            Text(Self.time.string(from: entry.timestamp))
                .monospacedDigit().foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.summary)
                    .font(.system(size: (12 * scale).rounded(), design: .monospaced))
                    .lineLimit(2).truncationMode(.tail)
                    .textSelection(.enabled)
                if let error = entry.error {
                    Text(error).foregroundStyle(.red).lineLimit(3).textSelection(.enabled)
                }
            }
            Spacer(minLength: 0)
            Text("\(entry.durationMs) ms").monospacedDigit().foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10 * scale).padding(.vertical, 5 * scale)
        .contentShape(Rectangle())
        .contextMenu {
            Button("Copy Command") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("autoweb -w \(workspace) \(entry.summary)", forType: .string)
            }
            if let error = entry.error {
                Button("Copy Error") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(error, forType: .string)
                }
            }
        }
    }
}
