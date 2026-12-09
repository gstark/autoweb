import AutowebCore
import Foundation

/// The ad and tracker filters every workspace with `adblock` on shares: the built-in list, plus the lists
/// `adblock update` downloaded into `<root>/adblock/`. Read on first use, so a launch never waits on a large list.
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

    init(folder: URL) {
        self.folder = folder
    }

    var filter: FilterList {
        if let compiled { return compiled }
        reload()
        return compiled!
    }

    /// Compiles the built-in list and every `.txt` in the folder. A list that cannot be read is skipped.
    func reload() {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasSuffix(".txt") }.sorted()
        var texts = [FilterList.defaultRules]
        listFiles = []
        for name in names {
            guard let data = FileManager.default.contents(atPath: folder.appendingPathComponent(name).path) else { continue }
            texts.append(String(decoding: data, as: UTF8.self))
            listFiles.append(name)
        }
        compiled = FilterList(lists: texts)
    }

    /// Downloads each source list and keeps it 0600. Returns one line per list; a list that fails keeps its old copy.
    func update() async -> (lines: [String], anyUpdated: Bool) {
        var lines: [String] = []
        var updated = false
        for source in Self.sources {
            do {
                var request = URLRequest(url: source.url, timeoutInterval: 60)
                request.setValue("autoweb", forHTTPHeaderField: "User-Agent")
                let (data, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                    throw Failure("HTTP \(http.statusCode)")
                }
                guard data.count <= Self.maximumBytes else { throw Failure("the list is larger than \(Self.maximumBytes >> 20) MB") }
                let text = String(decoding: data, as: UTF8.self)
                // An EasyList file starts with its `[Adblock Plus 2.0]` header; anything else is not a filter list.
                guard text.hasPrefix("[Adblock") else { throw Failure("the download is not an Adblock filter list") }
                try PrivateFile.createDirectory(folder)
                try PrivateFile.write(data, toPath: folder.appendingPathComponent(source.file).path)
                lines.append("- \(source.file): \(data.count) bytes from \(source.url.host ?? "")")
                updated = true
            } catch {
                lines.append("- \(source.file): not updated (\(error.localizedDescription)); the copy before stays")
            }
        }
        reload()
        return (lines, updated)
    }
}

extension Browser {
    /// Gives each loaded tab the filters when `adblock` resolves to on for its workspace, and takes them away when off.
    func syncAdBlock() async {
        for workspace in model.workspaces {
            let filter = effectiveConfig(for: workspace).adblock ? adBlocker.filter : nil
            for session in workspace.tabs.compactMap({ $0.isAttached ? $0.session : nil }) {
                try? await session.cdp.fetch.setAdFilter(filter)
            }
        }
    }

    func adblock(_ request: Request) async throws -> Response {
        if request.command == "adblock update" {
            let (lines, updated) = await adBlocker.update()
            await syncAdBlock()
            let counts = "\(adBlocker.filter.ruleCount) rules, \(adBlocker.filter.exceptionCount) exceptions"
            guard updated else {
                return .failure("could not download any filter list; \(counts) stay active",
                                sections: [Section("Lists", lines.joined(separator: "\n"), format: .lines)])
            }
            return Response(ok: true, sections: [.result("filter lists updated: \(counts)"),
                                                 Section("Lists", lines.joined(separator: "\n"), format: .lines)])
        }
        let workspace = model.workspace(named: request.workspace)
        let profile = request.profile ?? workspace?.profileName
        let on = profiles.config.hierarchy().effective(workspace: request.workspace, profile: profile).adblock
        let filter = adBlocker.filter
        var fields = [
            "- Workspace: \(request.workspace)",
            "- Rules: \(filter.ruleCount)",
            "- Exceptions: \(filter.exceptionCount)",
            "- Lists: " + (["built-in"] + adBlocker.listFiles).joined(separator: ", "),
        ]
        // An unloaded tab blocked nothing since it unloaded; reading it must not wake it.
        if let tab = workspace?.currentTab { fields.append("- Blocked in tab \(tab.id): \(tab.session?.blockedAdCount ?? 0)") }
        if !on { fields.append("- Note: turn it on with autoweb -w \(request.workspace) config set adblock on") }
        return Response(ok: true, sections: [.result(on ? "on" : "off"), Section("Adblock", fields.joined(separator: "\n"), format: .fields)])
    }
}
