import AutowebCore
import Foundation

/// `<root>/workspaces.json`: the open workspaces and tabs, saved one second after a change and once more at quit.
/// Restored tabs stay unloaded (no browser, no renderer) until they are shown or an agent's command needs them.
extension Browser {
    /// The active-running clock and each tab's last use on it, beside workspaces.json.
    private struct ActivityFile: Codable {
        var accumulatedSeconds: TimeInterval
        var tabMarks: [String: TimeInterval]
    }

    private var activityFile: URL? {
        workspacesFile?.deletingLastPathComponent().appending(path: "activity.json")
    }

    /// Reads workspaces.json and adds its workspaces with unloaded tabs. Returns the thumbnail keys the restored tabs
    /// still use, so the rest can be deleted.
    func restoreWorkspaces() -> Set<String> {
        guard let file = workspacesFile else { return [] }
        let marks = loadActivity()
        let state: SavedState
        switch SavedWorkspacesStore.load(from: file, logsFolder: logsFolder) {
        case .missing:
            return []
        case .corrupt(let path, let reason):
            savingPaused = true
            model.workspacesProblem = "workspaces.json could not be read (\(reason)). It was kept at \(path). "
                + "Workspaces are not saved until Autoweb restarts."
            return []
        case .loaded(let loaded):
            state = loaded
        }
        restoring = true
        defer { restoring = false }
        var keep: Set<String> = []
        var usedIDs: Set<Int> = []
        for saved in state.workspaces {
            guard model.workspace(named: saved.name) == nil,
                  let workspace = try? createWorkspace(name: saved.name, profileName: saved.profileName) else { continue }
            let effective = effectiveConfig(for: workspace)
            for savedTab in saved.tabs {
                // A hand-edited file can repeat an id; the tab still comes back, with a new number.
                let id = usedIDs.contains(savedTab.id) || savedTab.id < 1 ? nil : savedTab.id
                let tab = add(nil, url: savedTab.url, to: workspace, after: nil, id: id, title: savedTab.title)
                usedIDs.insert(tab.id)
                tab.lastUsedAt = savedTab.lastUsedAt ?? Date()
                tab.lastActiveMark = marks[String(savedTab.id)] ?? activeClock.elapsed()
                tab.isMuted = !effective.backgroundAudio
                if workspace.profileName != nil {
                    tab.savedSessionStorage = savedTab.sessionStorage
                    if let name = savedTab.thumbnailFile, name == ThumbnailStore.fileName(for: tab) {
                        tab.savedThumbnailFile = name
                        thumbnails.loadSaved(tabID: tab.id, fileName: name)
                        keep.insert(String(name.dropLast(4)))
                    }
                }
                if savedTab.id == saved.currentTabID { workspace.currentTabID = tab.id }
            }
            if workspace.currentTabID == nil { workspace.currentTabID = workspace.tabs.first?.id }
            if workspace.tabs.isEmpty { model.remove(workspace) }
        }
        return keep
    }

    /// Saves one second after the last change, so a burst of changes writes the file once without CDP stalls.
    /// `sessionStorage` is captured separately on tab unload, periodic sweep, and graceful quit.
    func scheduleSave() {
        guard workspacesFile != nil, !savingPaused, !restoring, !quitting else { return }
        saveTask?.cancel()
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, !Task.isCancelled, !self.quitting else { return }
            self.saveNow()
        }
    }

    /// Writes workspaces.json and the activity file now.
    func saveNow() {
        guard let file = workspacesFile, !savingPaused else { return }
        do {
            try SavedWorkspacesStore.save(savedState(), to: file)
        } catch {
            FileHandle.standardError.write(Data("autoweb: could not save workspaces: \(error)\n".utf8))
        }
        saveActivity()
    }

    /// At quit, before terminate closes the tabs: the last save, and nothing more after it.
    func prepareForQuit() {
        guard !quitting else { return }
        saveTask?.cancel()
        periodicStorageCapture?.cancel()
        periodicStorageCapture = nil
        saveNow()
        quitting = true
        sweepTimer?.invalidate()
        sweepTimer = nil
        memoryPressure?.cancel()
        memoryPressure = nil
    }

    private func savedState() -> SavedState {
        let workspaces = model.workspaces.map { workspace in
            SavedWorkspace(
                name: workspace.name, profileName: workspace.profileName,
                tabs: workspace.tabs.filter { !$0.isClosed }.map { tab in
                    // Only a named profile's tabs keep their picture and their sessionStorage across a relaunch.
                    let named = workspace.profileName != nil
                    let hasPicture = thumbnails[tab.id] != nil || tab.savedThumbnailFile != nil
                    let storage = named ? tab.savedSessionStorage.flatMap { $0.isEmpty ? nil : $0 } : nil
                    return SavedTab(id: tab.id, url: tab.url, title: tab.title, sessionStorage: storage,
                                    thumbnailFile: named && hasPicture ? ThumbnailStore.fileName(for: tab) : nil,
                                    lastUsedAt: tab.lastUsedAt)
                },
                currentTabID: workspace.currentTabID)
        }
        return SavedState(displayedTabID: model.displayedTabID, workspaces: workspaces)
    }

    /// Reads one loaded named-profile tab's sessionStorage for its origin. A frozen, closed or busy tab keeps what it had.
    func captureSessionStorage(for tab: Tab) async {
        guard tab.workspace?.profileName != nil,
              let session = tab.liveSession, session.dialog == nil,
              Tab.webOrigin(of: tab.url) != nil else { return }
        guard let json = try? await session.cdp.evaluate(
            "JSON.stringify(Object.fromEntries(Object.entries(window.sessionStorage)))", timeout: .seconds(2)),
              let items = try? JSONDecoder().decode([String: String].self, from: Data(json.utf8)) else { return }
        tab.savedSessionStorage = items
    }

    /// Reads every loaded named-profile tab's sessionStorage concurrently so stalled tabs do not serialize timeouts.
    func captureSessionStorage() async {
        let tabs = model.workspaces.filter { $0.profileName != nil }.flatMap(\.tabs)
            .filter { $0.liveSession.map { $0.dialog == nil } == true && Tab.webOrigin(of: $0.url) != nil }
        guard !tabs.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for tab in tabs {
                group.addTask { await self.captureSessionStorage(for: tab) }
            }
        }
    }

    private func loadActivity() -> [String: TimeInterval] {
        guard let url = activityFile, let data = FileManager.default.contents(atPath: url.path),
              let saved = try? JSONDecoder().decode(ActivityFile.self, from: data) else { return [:] }
        activeClock = .resumed(from: saved.accumulatedSeconds)
        return saved.tabMarks
    }

    private func saveActivity() {
        guard let url = activityFile else { return }
        var marks: [String: TimeInterval] = [:]
        for tab in model.allTabs { marks[String(tab.id)] = tab.lastActiveMark }
        let file = ActivityFile(accumulatedSeconds: activeClock.elapsed(), tabMarks: marks)
        guard let data = try? JSONEncoder().encode(file) else { return }
        try? PrivateFile.write(data, toPath: url.path)
    }
}
