import AppKit
import AutowebCore
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers

/// The dashboard's tab pictures. Taken on events, never on a timer: after an agent's command, then again at 0.2, 1, 3,
/// 10 and 25 s for a page that renders late, and only while the window can be seen. Tabs of a named persistent profile
/// keep their picture in `<root>/thumbnails/<key>.jpg` (0600), so the dashboard shows them after a relaunch before they
/// load. An ephemeral workspace keeps its pictures in memory only.
///
/// A CDP screenshot is the full window size at device scale, several MB once decoded. Decoding it, scaling it to a
/// tile and encoding the file all run off the main actor, so a Dashboard with many tabs never stalls a frame.
@Observable @MainActor
final class ThumbnailStore {
    static let followUps: [Double] = [0.2, 1, 3, 10, 25]
    /// A Dashboard tile is at most about 320 pt wide; 640 px keeps it sharp on a Retina display.
    nonisolated static let maxPixelWidth = 640

    private(set) var images: [Int: NSImage] = [:]
    /// Whether some of the window can be seen. Follow-up chains run only then.
    @ObservationIgnored private(set) var isVisible = false
    /// Tabs whose picture is older than their page: a command or a navigation happened while no picture could be
    /// taken, or before the follow-up chain finished. Showing the window again catches them up.
    @ObservationIgnored private(set) var staleTabIDs: Set<Int> = []
    /// Called when the window comes back into view with stale tabs.
    @ObservationIgnored var onBecameVisible: ((Set<Int>) -> Void)?

    @ObservationIgnored let folder: URL
    /// Writes and deletes run in order, off the main actor.
    @ObservationIgnored private let diskQueue = DispatchQueue(label: "autoweb.thumbnails", qos: .utility)
    @ObservationIgnored private var schedules: [Int: Task<Void, Never>] = [:]
    /// Bumped each time a tab's picture is set or dropped, so a saved picture read late never replaces a newer one.
    @ObservationIgnored private var generation: [Int: Int] = [:]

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
        guard let session = tab.liveSession else { return }
        guard let data = try? await session.cdp.captureScreenshot(format: "jpeg", quality: quality, timeout: .seconds(5)),
              !tab.isClosed else { return }
        guard let picture = await Task.detached(priority: .utility, operation: { Self.decodeThumbnail(data) }).value else { return }
        // The tab closed while the picture was taken: its file is already gone and must stay so.
        guard !tab.isClosed else { return }
        generation[tab.id, default: 0] += 1
        staleTabIDs.remove(tab.id)
        images[tab.id] = Self.image(picture)
        if tab.workspace?.profileName != nil { save(picture, original: data, name: Self.fileName(for: tab)) }
    }

    /// After an agent's command on the tab: a picture now and at each follow-up, while the window can be seen. A newer
    /// command on the same tab replaces the chain; closing the tab or hiding the window cancels it. While the window
    /// is hidden the tab is only marked stale: a sleeping chain would wake 5 times for pictures it may not take.
    func scheduleCapture(for tab: Tab) {
        let id = tab.id
        staleTabIDs.insert(id)
        schedules.removeValue(forKey: id)?.cancel()
        guard isVisible else { return }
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

    /// Hiding the window cancels every pending picture and keeps those tabs stale; showing it again reports the stale
    /// tabs to `onBecameVisible`.
    func setVisible(_ visible: Bool) {
        let wasVisible = isVisible
        isVisible = visible
        if !visible {
            staleTabIDs.formUnion(schedules.keys)
            cancelAll()
        } else if !wasVisible, !staleTabIDs.isEmpty {
            onBecameVisible?(staleTabIDs)
        }
    }

    // MARK: Lifecycle

    /// For a closed tab: drops its picture and cancels its chain. `deleteFile` also removes the saved picture.
    func forget(tabID: Int, deleteFile: Bool) {
        schedules.removeValue(forKey: tabID)?.cancel()
        staleTabIDs.remove(tabID)
        images[tabID] = nil
        generation[tabID, default: 0] += 1
        if deleteFile { remove(name: "\(tabID).jpg") }
    }

    /// At launch, before the restored tabs load: the saved picture of a persistent tab. Read and decoded on the disk
    /// queue; a picture taken or a tab closed in the meantime wins.
    func loadSaved(tabID: Int, fileName: String) {
        let expected = generation[tabID] ?? 0
        let file = fileURL(named: fileName)
        diskQueue.async { [weak self] in
            guard let data = FileManager.default.contents(atPath: file.path),
                  let picture = ThumbnailStore.decodeThumbnail(data) else { return }
            Task { @MainActor in
                guard let self, (self.generation[tabID] ?? 0) == expected, self.images[tabID] == nil else { return }
                self.images[tabID] = Self.image(picture)
            }
        }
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

    /// Saves the scaled picture, or the screenshot as taken when it cannot be encoded.
    private func save(_ picture: CGImage, original: Data, name: String) {
        let folder = folder
        diskQueue.async {
            let data = Self.encodeJPEG(picture) ?? original
            // A picture of a logged-in page: 0700 folder, 0600 file, like the rest of the root.
            try? PrivateFile.createDirectory(folder)
            try? PrivateFile.write(data, toPath: folder.appendingPathComponent(name).path)
        }
    }

    private func remove(name: String) {
        let file = fileURL(named: name)
        diskQueue.async { try? FileManager.default.removeItem(at: file) }
    }

    // MARK: Image work, off the main actor

    /// Decodes the JPEG straight to at most `maxPixelWidth` on its long side. ImageIO scales while it decodes, so the
    /// full-size bitmap never exists; ShouldCacheImmediately decodes here rather than on the main actor's first draw.
    nonisolated static func decodeThumbnail(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelWidth,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    nonisolated static func encodeJPEG(_ picture: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, picture, [kCGImageDestinationLossyCompressionQuality: 0.75] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// One image pixel per point: the tile scales it to fit, and the pixel size is what keeps it sharp.
    private static func image(_ picture: CGImage) -> NSImage {
        NSImage(cgImage: picture, size: NSSize(width: picture.width, height: picture.height))
    }
}
