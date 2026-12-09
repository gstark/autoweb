import AutowebCore
import Foundation

/// The ad and tracker filters every workspace with `adblock` on shares: the built-in list, plus the lists
/// `adblock update` downloaded into `<root>/adblock/`. Read on first use, so a launch never waits on a large list.
/// EasyList and EasyPrivacy compile to tens of thousands of rules, which takes long enough to drop frames, so the
/// reading and compiling run off the main actor.
@MainActor
final class AdBlocker {
    /// What `adblock update` downloads, and the file each one is kept in.
    static let sources: [(file: String, url: URL)] = [
        ("easylist.txt", URL(string: "https://easylist.to/easylist/easylist.txt")!),
        ("easyprivacy.txt", URL(string: "https://easylist.to/easylist/easyprivacy.txt")!),
    ]
    /// A filter list larger than this is refused: EasyList is about 2 MB.
    static let maximumBytes = 32 << 20

    let folder: URL
    private var compiled: FilterList?
    /// The downloaded lists the filters came from, by file name.
    private(set) var listFiles: [String] = []
    /// The compile in flight; every caller that needs the filters while it runs waits on the same one.
    private var compilationTask: Task<(filter: FilterList, files: [String]), Never>?
    /// Counts reloads, so an older compile that finishes after a newer one started does not replace its result.
    private var generation = 0

    init(folder: URL) {
        self.folder = folder
    }

    /// The filters if they are compiled already. Never starts a compile.
    var cachedFilter: FilterList? { compiled }

    /// The filters, compiled on first use. During a later reload the filters before it stay in use until it ends.
    func filter() async -> FilterList {
        if let compiled { return compiled }
        if let compilationTask { return await compilationTask.value.filter }
        return await reload()
    }

    /// Compiles the built-in list and every `.txt` in the folder again. A list that cannot be read is skipped.
    @discardableResult
    func reload() async -> FilterList {
        generation += 1
        let mine = generation
        let folder = folder
        let task = Task.detached(priority: .utility) { () -> (filter: FilterList, files: [String]) in
            var texts = [FilterList.defaultRules]
            var files: [String] = []
            for name in Self.listNames(in: folder) {
                guard let data = FileManager.default.contents(atPath: folder.appendingPathComponent(name).path) else { continue }
                texts.append(String(decoding: data, as: UTF8.self))
                files.append(name)
            }
            return (FilterList(lists: texts), files)
        }
        compilationTask = task
        let result = await task.value
        // A newer reload started while this one ran: its result is the one to keep.
        guard mine == generation else {
            if let compilationTask { return await compilationTask.value.filter }
            return await filter()
        }
        compiled = result.filter
        listFiles = result.files
        compilationTask = nil
        return result.filter
    }

    /// The downloaded list files in the folder, without reading or compiling them.
    func diskListFiles() async -> [String] {
        let folder = folder
        return await Task.detached(priority: .utility) { Self.listNames(in: folder) }.value
    }

    private nonisolated static func listNames(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".txt") }.sorted()
    }

    /// Downloads each source list and keeps it 0600. Returns one line per list; a list that fails keeps its old copy.
    func update() async -> (lines: [String], anyUpdated: Bool) {
        var lines: [String] = []
        var updated = false
        for source in Self.sources {
            do {
                var request = URLRequest(url: source.url, timeoutInterval: 60)
                request.setValue("autoweb", forHTTPHeaderField: "User-Agent")
                let data = try await BoundedHTTPDownload.fetch(request: request, maxBytes: Self.maximumBytes)
                let text = String(decoding: data, as: UTF8.self)
                // An EasyList file starts with its `[Adblock Plus 2.0]` header; anything else is not a filter list.
                guard text.hasPrefix("[Adblock") else { throw Failure("the download is not an Adblock filter list") }
                try PrivateFile.createDirectory(folder)
                try PrivateFile.write(data, toPath: folder.appendingPathComponent(source.file).path)
                lines.append("- \(source.file): \(data.count) bytes from \(source.url.host ?? "")")
                updated = true
            } catch {
                let reason = (error as? Failure)?.description ?? error.localizedDescription
                lines.append("- \(source.file): not updated (\(reason)); the copy before stays")
            }
        }
        // Nothing new on disk means nothing new to compile.
        if updated { await reload() }
        return (lines, updated)
    }
}

extension Browser {
    /// Gives each loaded tab the filters when `adblock` resolves to on for its workspace, and takes them away when off.
    func syncAdBlock() async {
        for workspace in model.workspaces {
            let filter = effectiveConfig(for: workspace).adblock ? await adBlocker.filter() : nil
            for session in workspace.tabs.compactMap({ $0.isAttached ? $0.session : nil }) {
                try? await session.cdp.fetch.setAdFilter(filter)
            }
        }
    }

    func adblock(_ request: Request) async throws -> Response {
        if request.command == "adblock update" {
            let (lines, updated) = await adBlocker.update()
            let listSection = Section("Lists", lines.joined(separator: "\n"), format: .lines)
            guard updated else {
                // Compiling EasyList only to print its counts would cost seconds for nothing: report what is loaded.
                let active = adBlocker.cachedFilter.map { "\($0.ruleCount) rules, \($0.exceptionCount) exceptions stay active" }
                    ?? "existing lists stay active"
                return .failure("could not download any filter list; \(active)", sections: [listSection])
            }
            await syncAdBlock()
            let filter = await adBlocker.filter()
            let counts = "\(filter.ruleCount) rules, \(filter.exceptionCount) exceptions"
            return Response(ok: true, sections: [.result("filter lists updated: \(counts)"), listSection])
        }
        let workspace = model.workspace(named: request.workspace)
        let profile = request.profile ?? workspace?.profileName
        let on = config.hierarchy().effective(workspace: request.workspace, profile: profile).adblock
        var fields = ["- Workspace: \(request.workspace)"]
        // Off and never compiled: status must not pay for a compile that nothing will use.
        if let filter = on ? await adBlocker.filter() : adBlocker.cachedFilter {
            fields += [
                "- Rules: \(filter.ruleCount)",
                "- Exceptions: \(filter.exceptionCount)",
                "- Lists: " + (["built-in"] + adBlocker.listFiles).joined(separator: ", "),
            ]
        } else {
            fields += [
                "- Rules: not loaded (adblock is off)",
                "- Lists: " + (["built-in"] + (await adBlocker.diskListFiles())).joined(separator: ", "),
            ]
        }
        // An unloaded tab blocked nothing since it unloaded; reading it must not wake it.
        if let tab = workspace?.currentTab { fields.append("- Blocked in tab \(tab.id): \(tab.session?.blockedAdCount ?? 0)") }
        if !on { fields.append("- Note: turn it on with autoweb -w \(request.workspace) config set adblock on") }
        return Response(ok: true, sections: [.result(on ? "on" : "off"), Section("Adblock", fields.joined(separator: "\n"), format: .fields, context: true)])
    }
}
