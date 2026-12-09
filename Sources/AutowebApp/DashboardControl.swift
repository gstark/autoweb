import AutowebCore
import Foundation

/// Dashboard tile projection and the `dashboard` CLI command.
extension Browser {
    /// Every open tab as the Dashboard draws it, in sidebar order.
    func dashboardTiles() -> [DashboardTileData] {
        model.workspaces.flatMap { workspace in
            workspace.tabs.map { tab in
                DashboardTileData(
                    id: tab.id, workspaceName: workspace.name, profileLabel: workspace.profileLabel,
                    title: tab.title, url: tab.url, isDisplayed: tab.id == model.displayedTabID,
                    isWorking: workspace.isWorking && tab.id == workspace.currentTabID, askMessage: tab.askMessage,
                    isUnloaded: tab.isUnloaded, isMuted: tab.isMuted, lastCommand: tab.lastCommand, lastCommandAt: tab.lastCommandAt,
                    thumbnail: thumbnails[tab.id])
            }
        }
    }

    /// While the Dashboard can be seen: new pictures for the stale tabs among `ids` (every stale tab when nil). A tab
    /// still loading gets a follow-up chain, since a picture now would show half a page.
    func refreshStaleThumbnails(_ ids: Set<Int>? = nil) {
        guard model.isDashboardOpen, thumbnails.isVisible else { return }
        let wanted = ids ?? thumbnails.staleTabIDs
        let tabs = model.allTabs.filter { wanted.contains($0.id) && $0.isAttached && !$0.isClosed }
        var settled: [Tab] = []
        for tab in tabs {
            if tab.isLoading { thumbnails.scheduleCapture(for: tab) } else { settled.append(tab) }
        }
        guard !settled.isEmpty else { return }
        Task {
            await withTaskGroup(of: Void.self) { group in
                for tab in settled {
                    group.addTask { await self.thumbnails.capture(tab: tab) }
                }
            }
        }
    }

    /// `dashboard` opens the grid, `--hide` closes it, `-o` draws it offscreen into a PNG. None of them moves the
    /// window or activates the app.
    func dashboard(_ request: Request) async throws -> Response {
        if request.options["hide"] != nil {
            guard request.options["out"] == nil else { throw Failure("use either --hide or -o, not both") }
            let wasOpen = model.isDashboardOpen
            if wasOpen { model.modal = .none }
            return Response(ok: true, sections: [.bare(wasOpen ? "closed the Dashboard" : "the Dashboard was not open")])
        }
        if let out = request.options["out"] {
            _ = try PrivateFile.validateTarget(out)
            // A fresh picture of every tab; a tab that cannot give one keeps its last picture or none.
            let tabs = model.allTabs.filter { $0.isAttached && !$0.isClosed }
            await withTaskGroup(of: Void.self) { group in
                for tab in tabs {
                    group.addTask { await self.thumbnails.capture(tab: tab) }
                }
            }
            let tiles = dashboardTiles()
            guard let png = DashboardExporter.renderPNG(tiles: tiles, columns: model.dashboardColumns,
                                                         theme: model.appearance.theme,
                                                         chromeScale: model.appearance.chromeScale) else {
                throw Failure("could not draw the Dashboard")
            }
            try PrivateFile.write(png, toPath: out)
            let pictures = tiles.filter { $0.thumbnail != nil }.count
            let fields = ["- Tiles: \(tiles.count)", "- Pictures: \(pictures)", "- Bytes: \(png.count)"]
            return Response(ok: true, sections: [.result(out), Section("Dashboard", fields.joined(separator: "\n"), format: .fields, context: true)],
                            artifactPath: out)
        }
        model.modal = .dashboard
        refreshStaleThumbnails()
        let tiles = dashboardTiles()
        let lines = tiles.map { tile in
            let title = tile.title.isEmpty ? "(untitled)" : tile.title
            let last = tile.lastCommand.map { ", last command \($0)" } ?? ""
            return "- tab \(tile.id) in \(tile.workspaceName): \(title) <\(tile.url)>\(last)"
        }
        return Response(ok: true, sections: [
            .bare("the Dashboard is open with \(tiles.count) tile(s)"),
            Section("Tiles", lines.isEmpty ? "no tabs are open" : lines.joined(separator: "\n"), format: .lines),
        ])
    }
}
