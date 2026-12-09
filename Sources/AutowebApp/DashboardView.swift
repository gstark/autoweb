import AppKit
import AutowebCore
import SwiftUI

/// One tab as the Dashboard shows it. A value, so the grid also renders offscreen for `autoweb dashboard -o`.
struct DashboardTileData: Identifiable {
    let id: Int
    var workspaceName: String
    var profileLabel: String
    var title: String
    var url: String
    var isDisplayed: Bool
    var isWorking: Bool
    var askMessage: String?
    var isUnloaded: Bool
    var isMuted: Bool
    var lastCommand: String?
    var lastCommandAt: Date?
    var thumbnail: NSImage?
}

/// Every tab as a thumbnail tile. `columns` 0 is a responsive grid, 1...6 a fixed count.
struct DashboardView: View {
    let tiles: [DashboardTileData]
    @Binding var columns: Int
    var usageLine: String?
    var onSelect: (Int) -> Void = { _ in }
    var onClose: (Int) -> Void = { _ in }
    var onToggleMute: (Int) -> Void = { _ in }
    var onDismiss: () -> Void = {}
    /// Room above the header for the window's see-through title bar; the background still reaches the top.
    var topInset: CGFloat = 0

    /// The tile order while the pointer is over the grid, so a tile does not move away just as it is clicked.
    @State private var frozen: [Int]?
    @Environment(\.chromeScale) private var scale

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            grid
        }
        .padding(.top, topInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text("Dashboard").font(.system(size: (13 * scale).rounded(), weight: .semibold))
            Picker("Columns", selection: $columns) {
                Text("Auto").tag(0)
                ForEach(1...6, id: \.self) { Text("\($0)").tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .controlSize(chromeControlSize(for: scale))
            .font(.system(size: (13 * scale).rounded()))
            .help("Columns")
            Spacer(minLength: 8)
            if let usageLine {
                Text(usageLine)
                    .font(.system(size: (11 * scale).rounded()))
                    .foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            }
            // ⌘D is the View menu's toggle, so no shortcut here.
            Button("Close", action: onDismiss)
                .controlSize(chromeControlSize(for: scale))
                .font(.system(size: (13 * scale).rounded()))
                .help("Close the Dashboard (⌘D)")
        }
        .padding(.horizontal, 16).padding(.vertical, (10 * scale).rounded())
    }

    private var grid: some View {
        let ordered = Self.order(tiles, frozen: frozen)
        return ScrollView {
            if ordered.isEmpty {
                Text("No tabs yet").foregroundStyle(.secondary).padding(40)
            }
            LazyVGrid(columns: gridItems, spacing: 18) {
                ForEach(ordered) { tile in
                    DashboardTile(tile: tile, close: { onClose(tile.id) })
                        .contentShape(Rectangle())
                        .onTapGesture { onSelect(tile.id) }
                        .contextMenu {
                            Button("Close Tab") { onClose(tile.id) }
                            Button(tile.isMuted ? "Unmute" : "Mute") { onToggleMute(tile.id) }
                        }
                }
            }
            .padding(16)
            .animation(.default, value: ordered.map(\.id))
        }
        .onHover { inside in frozen = inside ? ordered.map(\.id) : nil }
    }

    /// The caller's order, or the frozen order with new tiles last.
    static func order(_ tiles: [DashboardTileData], frozen: [Int]?) -> [DashboardTileData] {
        guard let frozen else { return tiles }
        let place = Dictionary(frozen.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return tiles.enumerated()
            .sorted { (place[$0.element.id] ?? frozen.count + $0.offset) < (place[$1.element.id] ?? frozen.count + $1.offset) }
            .map(\.element)
    }

    private var gridItems: [GridItem] {
        columns > 0
            ? Array(repeating: GridItem(.flexible(), spacing: 16, alignment: .top), count: min(columns, 6))
            : [GridItem(.adaptive(minimum: 260, maximum: 520), spacing: 16, alignment: .top)]
    }
}

private struct DashboardTile: View {
    let tile: DashboardTileData
    let close: () -> Void
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.chromeScale) private var scale

    var body: some View {
        let dot = (7 * scale).rounded()
        VStack(alignment: .leading, spacing: 6) {
            thumbnail
            HStack(spacing: 6) {
                Text(URLDisplay.tabTitle(title: tile.title, url: tile.url)).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                if tile.isMuted {
                    Image(systemName: "speaker.slash.fill").font(.system(size: (10 * scale).rounded())).foregroundStyle(.secondary)
                        .help("Muted").accessibilityLabel("Muted")
                }
                HStack(spacing: 6) {
                    Label(tile.workspaceName, systemImage: "square.stack").lineLimit(1)
                    Label(tile.profileLabel, systemImage: "person.crop.circle").lineLimit(1)
                }
                .font(.system(size: (10 * scale).rounded())).foregroundStyle(.secondary)
                if tile.isWorking {
                    Circle().fill(Color.green).frame(width: dot, height: dot).help("An agent command is running")
                }
            }
            .font(.system(size: (13 * scale).rounded()))
            if let last = tile.lastCommand {
                HStack(spacing: 0) {
                    Text(last)
                    if let at = tile.lastCommandAt {
                        Text(" · ")
                        Text(at, style: .relative)
                        Text(" ago")
                    }
                }
                .font(.system(size: (10 * scale).rounded())).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .onHover { hovering = $0 }
    }

    private var thumbnail: some View {
        let badgeSide = (28 * scale).rounded()
        return Color(nsColor: .textBackgroundColor)
            .aspectRatio(16 / 10, contentMode: .fit)
            .overlay(alignment: .top) {
                if let image = tile.thumbnail {
                    // A white page glares on the dark Dashboard: dimmed there, full brightness while pointed at.
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                        .opacity(colorScheme == .dark && !hovering ? 0.85 : 1)
                        .animation(.easeOut(duration: 0.15), value: hovering)
                } else {
                    Image(systemName: "globe").font(.system(size: (26 * scale).rounded())).foregroundStyle(.tertiary).frame(maxHeight: .infinity)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8)
                .strokeBorder(tile.isDisplayed ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: tile.isDisplayed ? 2 : 1))
            .overlay(alignment: .bottom) {
                if let ask = tile.askMessage {
                    HStack(spacing: 6) {
                        Text("ask").font(.system(size: (10 * scale).rounded(), weight: .semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Color.orange, in: Capsule())
                        Text(ask).lineLimit(2)
                    }
                    .font(.system(size: (11 * scale).rounded()))
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule()).padding(8)
                    .help("The agent asks you: \(ask)")
                }
            }
            .overlay(alignment: .topLeading) {
                if tile.isUnloaded {
                    Image(systemName: "moon.zzz").font(.system(size: (13 * scale).rounded())).foregroundStyle(.secondary)
                        .frame(width: badgeSide, height: badgeSide).background(.regularMaterial, in: Circle()).padding(6)
                        .help("Not loaded, to save memory: loads when opened")
                        .accessibilityLabel("Not loaded")
                }
            }
            .overlay(alignment: .topTrailing) {
                if hovering {
                    Button(action: close) {
                        Image(systemName: "xmark").font(.system(size: (13 * scale).rounded(), weight: .semibold))
                            .frame(width: badgeSide, height: badgeSide)
                            .background(.regularMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Close Tab")
                    .padding(6)
                }
            }
    }
}

/// `autoweb dashboard -o grid.png`: the grid drawn offscreen from the view tree, so no Screen Recording permission.
enum DashboardExporter {
    @MainActor
    static func renderPNG(tiles: [DashboardTileData], columns: Int, theme: SettingsTheme = .system,
                          chromeScale: Double = 1.0, width: CGFloat = 1280, height: CGFloat = 820) -> Data? {
        let rect = NSRect(x: 0, y: 0, width: width, height: height)
        let view = NSHostingView(rootView: DashboardView(tiles: tiles, columns: .constant(columns), usageLine: nil)
            .environment(\.chromeScale, CGFloat(chromeScale))
            .frame(width: width, height: height)
            .preferredColorScheme(theme.colorScheme))
        view.frame = rect
        // Offscreen, the view is in no window, so it takes the theme only from here; the dynamic colors resolve
        // against the drawing appearance.
        view.appearance = theme.nsAppearance
        var bitmap: NSBitmapImageRep?
        (theme.nsAppearance ?? NSApp.effectiveAppearance).performAsCurrentDrawingAppearance {
            view.layoutSubtreeIfNeeded()
            bitmap = view.bitmapImageRepForCachingDisplay(in: rect)
            if let bitmap { view.cacheDisplay(in: rect, to: bitmap) }
        }
        return bitmap?.representation(using: .png, properties: [:])
    }
}
