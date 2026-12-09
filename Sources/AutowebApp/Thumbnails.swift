import AppKit
import AutowebCore
import Foundation
import Observation

/// The dashboard's tab pictures. Taken on events, never on a timer: after an agent's command, then again at 0.2, 1, 3,
/// 10 and 25 s for a page that renders late, and only while the window can be seen. Tabs of a named persistent profile
/// keep their picture in `<root>/thumbnails/<key>.jpg` (0600), so the dashboard shows them after a relaunch before they
/// load. An ephemeral workspace keeps its pictures in memory only.
@Observable @MainActor
final class ThumbnailStore {
    static let followUps: [Double] = [0.2, 1, 3, 10, 25]

    private(set) var images: [Int: NSImage] = [:]

    @ObservationIgnored let folder: URL
    /// Writes and deletes run in order, off the main actor.
    @ObservationIgnored private let diskQueue = DispatchQueue(label: "autoweb.thumbnails", qos: .utility)
    @ObservationIgnored private var schedules: [Int: Task<Void, Never>] = [:]
    @ObservationIgnored private var isVisible = false

    init(root: URL = Autoweb.root) {
        folder = root.appendingPathComponent("thumbnails")
    }

    subscript(tabID: Int) -> NSImage? { images[tabID] }

    /// The file name of a tab's picture, relative to the thumbnails folder (`SavedTab.thumbnailFile`).
    static func fileName(for tab: Tab) -> String { "\(tab.id).jpg" }

    func fileURL(named name: String) -> URL { folder.appendingPathComponent(name) }

    // MARK: Capture

    /// Takes one picture of the tab now. A picture that fails (tab closed, dialog open, page busy) is skipped quietly.
    func capture(tab: Tab, quality: Int = 70) async {
        guard !tab.isClosed, tab.isAttached, !tab.isFrozen else { return }
        guard let reply = try? await tab.cdp.send("Page.captureScreenshot", ["format": "jpeg", "quality": quality], timeout: .seconds(5)),
              let encoded = reply["data"] as? String,
              let data = Data(base64Encoded: encoded),
              let image = NSImage(data: data) else { return }
        // The tab closed while the picture was taken: its file is already gone and must stay so.
        guard !tab.isClosed else { return }
        images[tab.id] = image
        if tab.workspace?.profileName != nil { save(data, name: Self.fileName(for: tab)) }
    }

    /// After an agent's command on the tab: a picture now and at each follow-up, while the window can be seen. A newer
    /// command on the same tab replaces the chain; closing the tab or hiding the window cancels it.
    func scheduleCapture(for tab: Tab) {
        schedules[tab.id]?.cancel()
        let id = tab.id
        schedules[id] = Task { @MainActor [weak self, weak tab] in
            var waited = 0.0
            for at in Self.followUps {
                try? await Task.sleep(for: .seconds(at - waited))
                waited = at
                guard !Task.isCancelled, let self, let tab, !tab.isClosed else { return }
                // A load still running gives half a page; the next follow-up gets the finished one.
                if self.isVisible, !tab.isLoading { await self.capture(tab: tab) }
            }
            if !Task.isCancelled { self?.schedules[id] = nil }
        }
    }

    /// Hiding the window cancels every pending picture; showing it again waits for the next command.
    func setVisible(_ visible: Bool) {
        isVisible = visible
        guard !visible else { return }
        cancelAll()
    }

    // MARK: Lifecycle

    /// For a closed tab: drops its picture and cancels its chain. `deleteFile` also removes the saved picture.
    func forget(tabID: Int, deleteFile: Bool) {
        schedules.removeValue(forKey: tabID)?.cancel()
        images[tabID] = nil
        if deleteFile { remove(name: "\(tabID).jpg") }
    }

    /// At launch, before the restored tabs load: the saved picture of a persistent tab.
    func loadSaved(tabID: Int, fileName: String) {
        guard images[tabID] == nil, let image = NSImage(contentsOf: fileURL(named: fileName)) else { return }
        images[tabID] = image
    }

    /// At launch, after the tabs are restored: deletes every `.jpg` whose key (the name without `.jpg`) is not kept.
    func pruneOrphans(keeping keys: Set<String>) {
        let folder = folder
        diskQueue.async {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
            for name in names where name.hasSuffix(".jpg") && !keys.contains(String(name.dropLast(4))) {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            }
        }
    }

    /// Waits for writes and deletes already queued, at quit.
    func flush() async {
        await withCheckedContinuation { done in diskQueue.async { done.resume() } }
    }

    private func cancelAll() {
        for task in schedules.values { task.cancel() }
        schedules = [:]
    }

    // MARK: Disk

    private func save(_ data: Data, name: String) {
        let folder = folder
        diskQueue.async {
            // A picture of a logged-in page: 0700 folder, 0600 file, like the rest of the root.
            try? PrivateFile.createDirectory(folder)
            try? PrivateFile.write(data, toPath: folder.appendingPathComponent(name).path)
        }
    }

    private func remove(name: String) {
        let file = fileURL(named: name)
        diskQueue.async { try? FileManager.default.removeItem(at: file) }
    }
}
