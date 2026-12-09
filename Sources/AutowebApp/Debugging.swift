import AutowebCore
import CoreFoundation
import Foundation

struct ConsoleEntry {
    @MainActor private(set) static var nextID = 1

    let id: Int
    let level: String
    let text: String
    let source: String?

    @MainActor
    init(level: String, text: String, source: String?) {
        self.id = Self.nextID
        Self.nextID += 1
        self.level = level
        self.text = text
        self.source = source
    }

    var formatted: String {
        if let source, !source.isEmpty {
            return "[\(level)] \(text) (\(source))"
        }
        return "[\(level)] \(text)"
    }
}

extension TabSession {
    func recordConsole(_ method: String, _ params: JSONObject) {
        let entry: ConsoleEntry
        switch method {
        case "Runtime.consoleAPICalled":
            let rawType = (params["type"] as? String ?? "log").lowercased()
            let level = Self.normalizeConsoleLevel(rawType)
            let args = params["args"] as? [JSONObject] ?? []
            let text = args.map(Self.formatRemoteObject).joined(separator: " ")
            var source: String?
            if let stack = params["stackTrace"] as? JSONObject,
               let frames = stack["callFrames"] as? [JSONObject],
               let top = frames.first,
               let url = top["url"] as? String, !url.isEmpty {
                let line = (top["lineNumber"] as? Int).map { $0 + 1 }
                source = line.map { "\(url):\($0)" } ?? url
            }
            entry = ConsoleEntry(level: level, text: text, source: source)
        case "Runtime.exceptionThrown":
            let details = params["exceptionDetails"] as? JSONObject ?? [:]
            let exception = details["exception"] as? JSONObject
            let description = (exception?["description"] as? String)
                ?? (exception.map(Self.formatRemoteObject))
                ?? (details["text"] as? String)
                ?? "Uncaught exception"
            let firstLine = description.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? description
            let prefix = details["text"] as? String
            let text: String
            if let prefix, !prefix.isEmpty, !firstLine.lowercased().hasPrefix(prefix.lowercased()) {
                text = "\(prefix): \(firstLine)"
            } else {
                text = firstLine
            }
            var source: String?
            if let url = details["url"] as? String, !url.isEmpty {
                let line = (details["lineNumber"] as? Int).map { $0 + 1 }
                source = line.map { "\(url):\($0)" } ?? url
            } else if let stack = details["stackTrace"] as? JSONObject,
                      let frames = stack["callFrames"] as? [JSONObject],
                      let top = frames.first,
                      let url = top["url"] as? String, !url.isEmpty {
                let line = (top["lineNumber"] as? Int).map { $0 + 1 }
                source = line.map { "\(url):\($0)" } ?? url
            }
            entry = ConsoleEntry(level: "error", text: text, source: source)
        default:
            return
        }

        consoleMessages.append(entry)
        if entry.level == "error" {
            unreadConsoleErrors += 1
        }
    }

    var nextConsoleID: Int { ConsoleEntry.nextID }

    func hasConsoleMessage(since startID: Int, containing text: String) -> Bool {
        for entry in consoleMessages.reversed() {
            if entry.id < startID { return false }
            if entry.formatted.contains(text) { return true }
        }
        return false
    }

    private static func normalizeConsoleLevel(_ type: String) -> String {
        switch type {
        case "warning", "warn": return "warning"
        case "error", "assert": return "error"
        case "info": return "info"
        case "debug": return "debug"
        default: return "log"
        }
    }

    private static func formatRemoteObject(_ obj: JSONObject) -> String {
        let type = obj["type"] as? String ?? ""
        if type == "undefined" { return "undefined" }
        if obj["subtype"] as? String == "null" { return "null" }
        if type == "string", let str = obj["value"] as? String { return str }
        if let value = obj["value"] {
            if let number = value as? NSNumber {
                if CFGetTypeID(number) == CFBooleanGetTypeID() {
                    return number.boolValue ? "true" : "false"
                }
                return number.stringValue
            }
            if let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]) {
                return String(decoding: data, as: UTF8.self)
            }
        }
        if let unserializable = obj["unserializableValue"] as? String { return unserializable }
        if let preview = obj["preview"] as? JSONObject,
           let props = preview["properties"] as? [JSONObject], !props.isEmpty {
            let subtype = preview["subtype"] as? String
            let rendered = props.map { prop -> String in
                let name = prop["name"] as? String ?? ""
                let val = prop["value"] as? String ?? (prop["type"] as? String ?? "")
                return subtype == "array" ? val : "\(name): \(val)"
            }.joined(separator: ", ")
            let suffix = (preview["overflow"] as? Bool == true) ? ", …" : ""
            return subtype == "array" ? "[\(rendered)\(suffix)]" : "{\(rendered)\(suffix)}"
        }
        if let description = obj["description"] as? String { return description }
        return type.isEmpty ? "undefined" : "[\(type)]"
    }
}

/// `console list` and `console clear`.
extension Browser {
    private static let consoleLevels: [String: String] = [
        "log": "log",
        "info": "info",
        "warning": "warning",
        "warn": "warning",
        "error": "error",
        "debug": "debug",
    ]

    func console(_ request: Request) async throws -> Response {
        let (workspace, tab) = try currentTab(request)
        let session = try tab.loadedSession()
        try await session.cdp.start()

        switch request.command {
        case "console clear":
            let count = session.consoleMessages.count
            session.consoleMessages.removeAll()
            session.unreadConsoleErrors = 0
            return await tabReply("cleared \(count) console message\(count == 1 ? "" : "s")", tab: tab, in: workspace)

        case "console list":
            var filterLevel: String?
            if let raw = request.args.first {
                guard let normalized = Self.consoleLevels[raw.lowercased()] else {
                    throw Failure("unknown console level '\(raw)'; use log, info, warning, error, or debug")
                }
                filterLevel = normalized
            }
            let limit = try Self.maxResults(request, default: 200)
            let filtered = filterLevel.map { level in session.consoleMessages.filter { $0.level == level } }
                ?? Array(session.consoleMessages)
            let emptyText = filterLevel.map { "(no \($0) console messages)" } ?? "(no console messages)"
            let body = CappedLog<ConsoleEntry>.formatList(
                entries: filtered,
                limit: limit,
                itemName: "message",
                emptyText: emptyText,
                render: \.formatted
            )
            session.unreadConsoleErrors = 0
            if request.options["clear"] != nil {
                session.consoleMessages.removeAll()
            }
            return await tabReply([Section("Console", body, format: .lines)], tab: tab, in: workspace)

        default:
            throw Failure("unknown console command '\(request.command)'")
        }
    }
}
