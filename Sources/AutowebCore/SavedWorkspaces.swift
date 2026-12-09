import Darwin
import Foundation

/// One tab in `<root>/workspaces.json`. Restored lazily: only the displayed tab loads at launch, so the rest keep
/// their title, thumbnail and last use for the sidebar until the person opens them.
public struct SavedTab: Codable, Equatable, Sendable {
    public var id: Int
    public var url: String
    public var title: String
    /// sessionStorage key-value pairs for the origin of `url`. Kept 0600 like the rest of the file: it can hold tokens.
    public var sessionStorage: [String: String]?
    /// File name of the tab's thumbnail picture, relative to the thumbnails folder.
    public var thumbnailFile: String?
    public var lastUsedAt: Date?

    public init(id: Int, url: String, title: String, sessionStorage: [String: String]? = nil,
                thumbnailFile: String? = nil, lastUsedAt: Date? = nil) {
        self.id = id
        self.url = url
        self.title = title
        self.sessionStorage = sessionStorage
        self.thumbnailFile = thumbnailFile
        self.lastUsedAt = lastUsedAt
    }
}

public struct SavedWorkspace: Codable, Equatable, Sendable {
    public var name: String
    public var profileName: String?
    public var tabs: [SavedTab]
    public var currentTabID: Int?
    /// Workspace-level settings; nil when empty.
    public var config: [String: String]?

    public init(name: String, profileName: String? = nil, tabs: [SavedTab], currentTabID: Int? = nil,
                config: [String: String]? = nil) {
        self.name = name
        self.profileName = profileName
        self.tabs = tabs
        self.currentTabID = currentTabID
        self.config = config
    }
}

public struct SavedState: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var displayedTabID: Int?
    public var workspaces: [SavedWorkspace]

    public init(version: Int = SavedState.currentVersion, displayedTabID: Int? = nil, workspaces: [SavedWorkspace]) {
        self.version = version
        self.displayedTabID = displayedTabID
        self.workspaces = workspaces
    }
}

/// Reads and writes `<root>/workspaces.json`. A file that exists but cannot be read or decoded is moved aside to
/// `workspaces.json.bad-<time>` (never over an earlier backup) and noted in `<logs>/workspaces.log`. The app then
/// pauses saving for the run and shows an alert, so a bad file never costs the person their workspaces.
public enum SavedWorkspacesStore {
    public enum LoadResult: Equatable, Sendable {
        case missing
        case loaded(SavedState)
        /// `quarantinedPath` is the backup's path, or the original path when the file could not be moved aside
        /// (the reason then says so).
        case corrupt(quarantinedPath: String, reason: String)
    }

    public static let logFileName = "workspaces.log"

    public static func load(from file: URL, logsFolder: URL, now: Date = Date()) -> LoadResult {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch {
            // A broken symlink also fails with ENOENT on open; lstat tells a missing file from a link on disk.
            var st = stat()
            if lstat(file.path, &st) != 0 && errno == ENOENT { return .missing }
            return quarantine(file, reason: "unreadable: \(error.localizedDescription)", logsFolder: logsFolder, now: now)
        }
        let state: SavedState
        do {
            state = try decoder().decode(SavedState.self, from: data)
        } catch {
            return quarantine(file, reason: describe(error), logsFolder: logsFolder, now: now)
        }
        // A newer app's file is kept aside rather than rewritten in a format it may not read back.
        guard state.version == SavedState.currentVersion else {
            return quarantine(file, reason: "unsupported version \(state.version)", logsFolder: logsFolder, now: now)
        }
        return .loaded(state)
    }

    /// Atomic 0600 write with sorted keys, so a crash mid-write never leaves a partial file and diffs stay stable.
    public static func save(_ state: SavedState, to file: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data: Data
        do {
            data = try encoder.encode(state)
        } catch {
            throw Failure("could not encode workspaces: \(error.localizedDescription)")
        }
        try PrivateFile.write(data, toPath: file.path)
    }

    /// JavaScript for `Page.addScriptToEvaluateOnNewDocument` that puts `items` into `window.sessionStorage` before
    /// page scripts run. It runs only in the top frame, only when `origin` (if given) matches, and never replaces a
    /// key the page already set, so a reload in the same tab keeps the page's own changes.
    public static func sessionStorageRestoreScript(_ items: [String: String], origin: String? = nil) -> String {
        // JSON.parse, not an object literal: a literal treats a "__proto__" key as the prototype and drops it.
        let itemsJSON = jsLiteral(jsLiteral(items))
        let originJSON = origin.map { jsLiteral($0) } ?? "null"
        return """
        (function () {
          try {
            if (window.top !== window) return;
            var origin = \(originJSON);
            if (origin !== null && window.location.origin !== origin) return;
            var items = JSON.parse(\(itemsJSON));
            var store = window.sessionStorage;
            for (var key in items) {
              if (Object.prototype.hasOwnProperty.call(items, key) && store.getItem(key) === null) {
                store.setItem(key, items[key]);
              }
            }
          } catch (e) {}
        })();
        """
    }

    // MARK: - Private

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// JSON is a JS expression once U+2028 and U+2029 are escaped (older engines reject them in string literals).
    private static func jsLiteral<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = (try? encoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? "null"
        return json
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    private static func quarantine(_ file: URL, reason: String, logsFolder: URL, now: Date) -> LoadResult {
        let moved = moveAside(file, now: now)
        let fullReason = moved == nil ? "\(reason); could not move the file aside" : reason
        let path = moved?.path ?? file.path
        appendLog("\(timestamp(now)) \(file.lastPathComponent) is corrupt (\(fullReason)); kept at \(path)\n",
                  logsFolder: logsFolder)
        return .corrupt(quarantinedPath: path, reason: fullReason)
    }

    private static func moveAside(_ file: URL, now: Date) -> URL? {
        let stamp = timestamp(now).replacingOccurrences(of: ":", with: "-")
        let folder = file.deletingLastPathComponent()
        let base = "\(file.lastPathComponent).bad-\(stamp)"
        for attempt in 0..<100 {
            let candidate = folder.appendingPathComponent(attempt == 0 ? base : "\(base)-\(attempt)")
            // RENAME_EXCL is atomic and never replaces an earlier backup.
            if renamex_np(file.path, candidate.path, UInt32(RENAME_EXCL)) == 0 { return candidate }
            if errno == EEXIST { continue }
            if errno == ENOTSUP {
                var st = stat()
                if lstat(candidate.path, &st) == 0 { continue }
                if rename(file.path, candidate.path) == 0 { return candidate }
            }
            return nil
        }
        return nil
    }

    /// Appends one line to `<logsFolder>/workspaces.log`, created 0600. Never follows a planted symlink. Logging is
    /// best effort: a failure here must not hide the corrupt-file alert.
    private static func appendLog(_ line: String, logsFolder: URL) {
        guard (try? PrivateFile.createDirectory(logsFolder)) != nil else { return }
        let path = logsFolder.appendingPathComponent(logFileName).path
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return }
        fchmod(fd, 0o600)
        let bytes = Array(line.utf8)
        _ = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
    }

    private static func timestamp(_ date: Date) -> String {
        date.ISO8601Format()
    }

    /// Names the failing field without printing any decoded value, since URLs and sessionStorage can carry tokens.
    private static func describe(_ error: Error) -> String {
        guard let decoding = error as? DecodingError else { return error.localizedDescription }
        switch decoding {
        case .typeMismatch(_, let context):
            let path = formatPath(context.codingPath)
            return path.isEmpty ? "wrong type" : "wrong type at \(path)"
        case .valueNotFound(_, let context):
            let path = formatPath(context.codingPath)
            return path.isEmpty ? "missing value" : "missing value at \(path)"
        case .keyNotFound(let key, let context):
            return "missing key \(formatPath(context.codingPath + [key]))"
        case .dataCorrupted(let context):
            let path = formatPath(context.codingPath)
            return path.isEmpty ? "invalid JSON" : "invalid value at \(path)"
        @unknown default:
            return "could not decode"
        }
    }

    private static func formatPath(_ keys: [CodingKey]) -> String {
        var out = ""
        for key in keys {
            if let index = key.intValue {
                out += "[\(index)]"
            } else {
                if !out.isEmpty { out += "." }
                out += key.stringValue
            }
        }
        return out
    }
}
