import AutowebCore
import Foundation

/// snapshot, find, markdown and eval, across the page's frames: same-origin ones through the page's own scripts,
/// cross-origin ones (in the page's process or out of it) each through its own execution context.
extension Browser {
    func snapshot(_ request: Request) async throws -> Response {
        let (workspace, tab) = try currentTab(request)
        let session = try tab.loadedSession()
        let target = request.args.first
        let snapshot = try await snapshotTree(tab, target: target, limit: PageScripts.maxSnapshotLines)
        let key = target ?? ""
        let last = session.snapshots[key]
        // Targets come and go; the whole page's baseline stays.
        if session.snapshots.count > 8 { session.snapshots = session.snapshots.filter { $0.key.isEmpty } }
        session.snapshots[key] = snapshot
        var note: String?
        if request.options["diff"] != nil {
            // Refs last as long as their element, so an unchanged line is the same element; another document is all new.
            if let last, last.doc == snapshot.doc {
                let changes = Snapshot.diff(from: last.tree, to: snapshot.tree) ?? "no changes since the last snapshot"
                return await tabReply([Section("Snapshot", changes)], tab: tab, in: workspace)
            }
            note = "no earlier snapshot of this page, so this is all of it"
        }
        let tree = snapshot.tree.isEmpty ? "(nothing visible)" : snapshot.tree
        return await tabReply([Section("Snapshot", tree)], tab: tab, in: workspace, note: note)
    }

    func find(_ request: Request) async throws -> Response {
        let (workspace, tab) = try currentTab(request)
        let query = request.args[0]
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure("find needs some text (an unset shell variable?)")
        }
        let limit = try Self.maxResults(request, default: 20)
        // The whole page, not the snapshot's first lines.
        let tree = try await snapshotTree(tab, target: nil, limit: 0).tree
        guard let found = Snapshot.find(query, in: tree, max: limit) else {
            throw Failure("nothing on the page matches \(query.debugDescription)")
        }
        let note = "\(found.matches) line\(found.matches == 1 ? "" : "s") match \(query.debugDescription)"
        return await tabReply([Section("Matches", found.tree)], tab: tab, in: workspace, note: note)
    }

    func markdown(_ request: Request) async throws -> Response {
        let (workspace, tab) = try currentTab(request)
        let session = try tab.loadedSession()
        let all = request.options["all"] != nil
        var frame: FrameHandle?
        var ref: String?
        if let target = request.args.first {
            let located = try await locate(tab, target)
            (frame, ref) = (located.frame, located.ref)
        }
        try await loadDefuddle(tab, in: frame)
        let reply = try await evalPageScript(tab, PageScripts.markdown(target: ref.map { TargetSelector(kind: .ref($0)) }, all: all, refSeed: session.refSeed), as: MarkdownReply.self,
                                             in: frame, ref: ref)
        if let next = reply.next { session.refSeed = max(session.refSeed, next) }
        guard reply.ok, let markdown = reply.markdown else { throw Failure(reply.error ?? "markdown failed") }
        let text = MarkdownCleaner.stripDataURIImages(markdown)
        var notes: [String] = []
        if let target = request.args.first {
            if reply.hidden == true {
                notes.append("\(target) is hidden on the page (an inactive tab panel, a closed menu); show it first")
            } else if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                notes.append("\(target) shows no text yet")
            }
        } else if !all {
            if let huge = reply.huge, huge > 0 {
                notes.append("a very large page (\(huge) elements), so this is all of it; markdown <target> reads one part")
            } else if reply.whole == true {
                notes.append("no article here, so this is the whole page")
            } else if let kept = reply.kept, let shown = reply.shown, shown > 300, kept * 2 < shown {
                notes.append("main content only: \(kept) of \(shown) words on the page; markdown --all for all of it")
            }
        }
        if let dropped = reply.dropped, dropped > 0 {
            notes.append("\(dropped) inline image\(dropped == 1 ? "" : "s") from data: URLs left out")
        }
        let note = notes.isEmpty ? nil : notes.joined(separator: "; ")
        return await tabReply([Section("Markdown", text)], tab: tab, in: workspace, note: note)
    }

    /// forms, tables and links: the page's (or one target's) forms, tables or links as text. Without a target they read
    /// the page and its same-origin frames; a target in a cross-origin frame reads inside that frame.
    func extract(_ request: Request) async throws -> Response {
        let (workspace, tab) = try currentTab(request)
        let session = try tab.loadedSession()
        var frame: FrameHandle?
        var ref: String?
        if let target = request.args.first {
            let located = try await locate(tab, target)
            (frame, ref) = (located.frame, located.ref)
        }
        let target = ref.map { TargetSelector(kind: .ref($0)) }
        let seed = session.refSeed
        let section: Section
        switch request.command {
        case "forms":
            let reply = try await evalPageScript(tab, PageScripts.forms(target: target, refSeed: seed), as: Extraction.FormsReply.self,
                                                 in: frame, ref: ref)
            if let next = reply.next { session.refSeed = max(session.refSeed, next) }
            section = Section("Forms", Extraction.formsText(reply.forms))
        case "tables":
            let reply = try await evalPageScript(tab, PageScripts.tables(target: target, refSeed: seed), as: Extraction.TablesReply.self,
                                                 in: frame, ref: ref)
            if let next = reply.next { session.refSeed = max(session.refSeed, next) }
            section = Section("Tables", Extraction.tablesText(reply.tables))
        default:
            let limit = try Self.maxResults(request, default: 100)
            let reply = try await evalPageScript(tab, PageScripts.links(target: target, refSeed: seed), as: Extraction.LinksReply.self,
                                                 in: frame, ref: ref)
            if let next = reply.next { session.refSeed = max(session.refSeed, next) }
            section = Section("Links", Extraction.linksText(reply.links, limit: limit).text, format: .lines)
        }
        return await tabReply([section], tab: tab, in: workspace)
    }

    func evaluate(_ request: Request) async throws -> Response {
        let (workspace, tab) = try currentTab(request)
        let session = try tab.loadedSession()
        let code = request.args[0]
        var frame: FrameHandle?
        var ref: String?
        if request.args.count > 1 {
            let located = try await locate(tab, request.args[1])
            (frame, ref) = (located.frame, located.ref)
        }
        let seconds = request.timeout.map { max(1, $0 - 1) } ?? 30
        tab.beginLoadWait()
        let reply: EvalReply
        do {
            reply = try await evalPageScript(tab, PageScripts.evaluate(code, target: ref.map { TargetSelector(kind: .ref($0)) }, refSeed: session.refSeed), as: EvalReply.self,
                                             in: frame, ref: ref, timeout: .seconds(seconds))
        } catch let failure as Failure where failure.description.contains("SyntaxError") {
            // The code sits inside parentheses, so statements fail with a parser message that says nothing about why.
            throw Failure(failure.description + "; eval takes one expression or function: put statements in \"() => { ...; return value }\"")
        }
        if let next = reply.next { session.refSeed = max(session.refSeed, next) }
        guard reply.ok, let value = reply.value else { throw Failure(reply.error ?? "the script failed") }
        // `location.href = …` returns before the page goes; the reply must show where it went, not where it was.
        let outcome = await tab.waitForNavigation(startWithin: .milliseconds(150), timeout: .seconds(loadSeconds(request)))
        return await loadResponse(outcome, tab, in: workspace, request, answer: [Section("Result", value, format: .json)])
    }

    // MARK: Trees

    /// The page's tree, or one target's, with every cross-origin frame's tree put in under its iframe.
    func snapshotTree(_ tab: Tab, target: String?, limit: Int) async throws -> (doc: String, tree: String) {
        var frame: FrameHandle?
        var ref: String?
        if let target {
            let located = try await locate(tab, target)
            (frame, ref) = (located.frame, located.ref)
        }
        var paths: [[Int]: FrameHandle]?
        return try await frameTree(tab, ref, in: frame, paths: &paths, expect: nil, limit: limit)
    }

    /// One frame's tree with its cross-origin frames stitched in, one after another so each starts counting refs where
    /// the last stopped. `paths`: every frame by its place in the page, looked up once, when the first one shows.
    /// `expect`: where the frame should be; one that moved since (an iframe added above it) is left out, not misplaced.
    private func frameTree(_ tab: Tab, _ ref: String?, in frame: FrameHandle?, paths: inout [[Int]: FrameHandle]?,
                           expect: [Int]?, limit: Int) async throws -> (doc: String, tree: String) {
        let session = try tab.loadedSession()
        let script = PageScripts.snapshot(target: ref.map { TargetSelector(kind: .ref($0)) }, limit: limit, refSeed: session.refSeed)
        // A frame that never answers (mid-navigation) costs a few seconds and stays an empty iframe.
        let reply = try await evalPageScript(tab, script, as: SnapshotReply.self, in: frame, ref: ref,
                                             timeout: frame == nil ? .seconds(30) : .seconds(5))
        if let next = reply.next { session.refSeed = max(session.refSeed, next) }
        if let expect, reply.path != expect { throw Failure("the frame moved") }
        if let frame { for ref in reply.refs ?? [] { session.recordFrameRef(ref, in: frame) } }
        guard !reply.frames.isEmpty else { return (reply.doc ?? "", reply.tree) }
        if paths == nil { paths = await framePaths(tab) }
        var lines: [String] = []
        for line in reply.tree.split(separator: "\n", omittingEmptySubsequences: false) {
            let indent = line.prefix { $0 == " " }
            guard line.dropFirst(indent.count).first == "\u{1}", let index = Int(line.dropFirst(indent.count + 1)),
                  reply.frames.indices.contains(index) else {
                lines.append(String(line))
                continue
            }
            guard let path = reply.frames[index].path, let child = paths?[path],
                  let inner = try? await frameTree(tab, nil, in: child, paths: &paths, expect: path, limit: limit).tree,
                  !inner.isEmpty else { continue }
            lines += inner.split(separator: "\n").map { String(indent + $0) }
        }
        return (reply.doc ?? "", lines.joined(separator: "\n"))
    }

    /// Every frame below the page by its place in the frame tree (indexes into `window.frames` from the top).
    private func framePaths(_ tab: Tab) async -> [[Int]: FrameHandle] {
        guard let session = tab.session, let frames = try? await session.cdp.frames(), !frames.isEmpty else { return [:] }
        session.pruneFrameRefs(keeping: Set(frames))
        return await withTaskGroup(of: ([Int], FrameHandle)?.self) { group in
            for frame in frames {
                group.addTask {
                    guard let path = try? await session.cdp.evaluate(PageScripts.framePath(), as: [Int].self, in: frame, timeout: .seconds(2)) else {
                        return nil
                    }
                    return (path, frame)
                }
            }
            var found: [[Int]: FrameHandle] = [:]
            for await item in group {
                if let (path, frame) = item { found[path] = frame }
            }
            return found
        }
    }

    // MARK: Targets

    /// Where a target lives: its frame (nil for the page's own scripts) and a ref there. A ref goes to the frame that
    /// handed it out. Anything else is searched in the page and in every frame its parent's scripts cannot reach, and
    /// must match one element in all of them together.
    func locate(_ tab: Tab, _ target: String) async throws -> (frame: FrameHandle?, ref: String) {
        let session = try tab.loadedSession()
        let selector: TargetSelector
        do {
            selector = try TargetSelector.parse(target)
        } catch let failure as Failure {
            throw PageError.invalidSelector(failure.description)
        }
        if case .ref(let ref) = selector.kind, selector.nth == nil {
            return (session.frameRefs[ref], ref)
        }
        let frames = (try? await session.cdp.frames()) ?? []
        let mainReply: ResolveReply
        let childReplies: [(index: Int, frame: FrameHandle, reply: ResolveReply)]
        if frames.isEmpty {
            mainReply = try await resolve(tab, selector, in: nil)
            childReplies = []
        } else {
            async let main = resolve(tab, selector, in: nil)
            async let children: [(index: Int, frame: FrameHandle, reply: ResolveReply)] = withTaskGroup(
                of: (Int, FrameHandle, ResolveReply)?.self
            ) { group in
                for (index, frame) in frames.enumerated() {
                    group.addTask {
                        // A frame its parent can reach was already searched through the parent.
                        guard (try? await session.cdp.evaluate(Self.foreignFrame, in: frame, timeout: .seconds(2))) == "foreign",
                              let reply = try? await self.resolve(tab, selector, in: frame) else { return nil }
                        return (index, frame, reply)
                    }
                }
                var results: [(Int, FrameHandle, ResolveReply)] = []
                for await item in group {
                    if let item { results.append(item) }
                }
                return results.sorted { $0.0 < $1.0 }
            }
            mainReply = try await main
            childReplies = await children
        }
        var replies: [(frame: FrameHandle?, reply: ResolveReply)] = [(nil, mainReply)]
        replies.append(contentsOf: childReplies.map { ($0.frame, $0.reply) })

        if let ambiguous = replies.first(where: { $0.reply.isAmbiguous }) {
            throw PageError.ambiguousTarget(ambiguous.reply.error ?? "\(target) matches more than one element")
        }
        let found = replies.filter { $0.reply.ok && $0.reply.ref != nil }
        if found.count > 1 {
            let labels = found.prefix(5).map { "\($0.reply.role ?? "element") \(($0.reply.name ?? "").debugDescription) [ref=\($0.reply.ref!)]" }
            throw PageError.ambiguousTarget("\(target) matches \(found.count) elements in different frames: \(labels.joined(separator: "; ")). "
                + "Be more specific or use a ref from snapshot")
        }
        guard let hit = found.first, let ref = hit.reply.ref else {
            let message = replies[0].reply.error ?? "no element matches \(target)"
            throw PageError.fromPageScript(message)
        }
        if let frame = hit.frame { session.recordFrameRef(ref, in: frame) }
        return (hit.frame, ref)
    }

    private func resolve(_ tab: Tab, _ selector: TargetSelector, in frame: FrameHandle?) async throws -> ResolveReply {
        let session = try tab.loadedSession()
        let reply = try await evalPageScript(tab, PageScripts.resolveTarget(selector, refSeed: session.refSeed),
                                             as: ResolveReply.self, in: frame, ref: nil, timeout: .seconds(5))
        if let next = reply.next { session.refSeed = max(session.refSeed, next) }
        return reply
    }

    /// Runs a page script in a frame. Translates CDP frame/context errors into typed `PageError`s at this single boundary.
    func run(_ tab: Tab, _ script: String, in frame: FrameHandle?, ref: String?, timeout: Duration = .seconds(30)) async throws -> String {
        let session = try tab.loadedSession()
        do {
            return try await session.cdp.evaluate(script, in: frame, timeout: timeout)
        } catch let failure as Failure {
            let translated = PageError.fromCDP(failure, hasFrame: frame != nil, ref: ref)
            if case PageError.staleRef = translated, let ref {
                session.removeFrameRef(ref)
            }
            throw translated
        }
    }

    /// Runs a page script that returns JSON text and decodes the reply as `T`.
    func evalPageScript<T: Decodable>(_ tab: Tab, _ script: String, as type: T.Type, in frame: FrameHandle?, ref: String?,
                                      timeout: Duration = .seconds(30)) async throws -> T {
        let json = try await run(tab, script, in: frame, ref: ref, timeout: timeout)
        return try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    /// "foreign" when the frame's parent cannot read it (another origin), so the parent's scripts never searched it.
    private static let foreignFrame = "(() => { try { void window.parent.document.body; return 'reachable'; } catch { return 'foreign'; } })()"

    // MARK: Defuddle

    /// Defuddle goes into a frame the first time markdown reads it. The page's own `exports`, `module` and `define`
    /// are hidden from its UMD wrapper, which would otherwise register with them instead of setting `Defuddle`.
    private func loadDefuddle(_ tab: Tab, in frame: FrameHandle?) async throws {
        let session = try tab.loadedSession()
        if try await session.cdp.evaluate("String(\(PageScripts.isDefuddleLoaded))", in: frame) == "true" { return }
        guard let source = Self.defuddleSource else { throw Failure("defuddle.js is missing from Autoweb.app") }
        let wrapped = "(function (exports, module, define) {\n\(source)\n})();"
        let loaded = try await session.cdp.evaluate(PageScripts.defuddleLoader(wrapped), in: frame)
        guard loaded == "true" else { throw Failure("Defuddle did not load in the page") }
    }

    private static let defuddleSource: String? = Bundle.main.url(forResource: "defuddle", withExtension: "js")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
}

/// What PageScripts.snapshot returns; `refs` only from a frame below the top, whose refs must be routed to it.
private struct SnapshotReply: Decodable {
    struct FrameMark: Decodable {
        let path: [Int]?
        let ref: String
    }

    let tree: String
    let next: Int?
    let doc: String?
    let frames: [FrameMark]
    let refs: [String]?
    let path: [Int]?
}

private struct ResolveReply: Decodable {
    struct Candidate: Decodable {
        let ref: String
    }

    let ok: Bool
    let ref: String?
    let role: String?
    let name: String?
    let error: String?
    let candidates: [Candidate]?
    let next: Int?

    /// Several elements match within one frame; "no element" and stale-ref errors list near misses, not matches.
    var isAmbiguous: Bool {
        guard !ok, let error, !(candidates ?? []).isEmpty else { return false }
        return !error.hasPrefix("no ") && error.contains(" matches ")
    }
}

private struct MarkdownReply: Decodable {
    let ok: Bool
    let markdown: String?
    let error: String?
    let whole: Bool?
    let kept: Int?
    let shown: Int?
    let dropped: Int?
    let huge: Int?
    let hidden: Bool?
    let next: Int?
}

private struct EvalReply: Decodable {
    let ok: Bool
    let value: String?
    let error: String?
    let next: Int?
}
