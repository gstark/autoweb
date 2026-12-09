import Foundation

/// The tab's `Page.addScriptToEvaluateOnNewDocument` scripts by name, one script per name. Calls run one at a time,
/// so two callers that replace the same script never leave two copies in the page.
@MainActor
final class DocumentScriptRegistry {
    private unowned let cdp: CDP
    /// The page's identifier of each installed script.
    private var ids: [String: String] = [:]
    /// Page.enable ran in this DevTools session.
    private var pageEnabled = false
    /// The last call; each call waits for it.
    private var tail: Task<Void, Never>?
    /// Counts DevTools sessions: a call begun before `reset()` must not record an id of the old session.
    private var generation = 0

    init(cdp: CDP) {
        self.cdp = cdp
    }

    /// The script named `key` is installed.
    func contains(_ key: String) -> Bool {
        ids[key] != nil
    }

    /// Replaces the script named `key` with `source` (nil removes it), then runs `live` in the document loaded now.
    /// Throws when the old script stays because the page refused to remove it, or the page refused the new one.
    func set(key: String, source: String?, live: String? = nil) async throws {
        try await serialized {
            try await self.removeNow(key)
            if let source {
                let generation = self.generation
                if !self.pageEnabled {
                    _ = try await self.cdp.send("Page.enable", timeout: .seconds(5))
                    if generation == self.generation { self.pageEnabled = true }
                }
                let reply = try await self.cdp.send("Page.addScriptToEvaluateOnNewDocument", ["source": source],
                                                    as: AddedScript.self, timeout: .seconds(5))
                if generation == self.generation { self.ids[key] = reply.identifier }
            }
            if let live { _ = try? await self.cdp.send("Runtime.evaluate", ["expression": live], timeout: .seconds(5)) }
        }
    }

    /// Removes the script named `key`. When the page refuses (a JavaScript dialog holds it), the script stays known,
    /// and a later call can try again. Returns whether the script is gone.
    @discardableResult
    func remove(key: String) async -> Bool {
        (try? await serialized { try await self.removeNow(key) }) != nil
    }

    /// The DevTools session ended, and its scripts with it.
    func reset() {
        generation += 1
        ids = [:]
        pageEnabled = false
        tail = nil
    }

    private func removeNow(_ key: String) async throws {
        guard let id = ids[key] else { return }
        _ = try await cdp.send("Page.removeScriptToEvaluateOnNewDocument", ["identifier": id], timeout: .seconds(5))
        if ids[key] == id { ids[key] = nil }
    }

    private func serialized(_ body: @escaping @MainActor () async throws -> Void) async throws {
        let previous = tail
        let task = Task { @MainActor in
            await previous?.value
            try await body()
        }
        tail = Task { _ = try? await task.value }
        try await task.value
    }
}

private struct AddedScript: Decodable {
    let identifier: String
}
