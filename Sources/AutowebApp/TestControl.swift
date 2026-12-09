import AppKit
import CEFBridge

// The CLI socket does not exist yet, so the selftest drives profiles through distributed notifications. Any local
// process can post one, so production builds must never listen: start(...) does nothing unless the bundle ID ends
// with .test.
//
// userInfo["command"] is one line:
//   open <id> <persistent:name|ephemeral:name> <url>   adds an inactive browser to the window
//   show <id>                                          makes that browser the visible one (main is an id)
//   proxy <persistent:name|ephemeral:name> <server|direct>
//   cdp <id> <method> [<json params>]                  runs a DevTools method through CEF's in-process agent
// Each command writes one stderr line: "autoweb: control <line> ok" or "autoweb: control <line> error=<message>".
final class TestControl: NSObject {
    private let window: NSWindow
    private let profiles: ProfileStore
    private var views: [String: AWBrowserView]

    private init(window: NSWindow, mainView: AWBrowserView, profiles: ProfileStore) {
        self.window = window
        self.profiles = profiles
        self.views = ["main": mainView]
    }

    static func start(window: NSWindow, mainView: AWBrowserView, profiles: ProfileStore) -> TestControl? {
        guard let bundleID = Bundle.main.bundleIdentifier, bundleID.hasSuffix(".test") else {
            return nil
        }
        let control = TestControl(window: window, mainView: mainView, profiles: profiles)
        // A background app otherwise gets distributed notifications late or coalesced.
        DistributedNotificationCenter.default().addObserver(
            control, selector: #selector(received(_:)), name: Notification.Name("\(bundleID).control"), object: nil,
            suspensionBehavior: .deliverImmediately)
        return control
    }

    @objc private func received(_ notification: Notification) {
        let line = (notification.userInfo?["command"] as? String) ?? ""
        let result: String
        do {
            try run(line)
            result = "ok"
        } catch {
            result = "error=\(error)"
        }
        FileHandle.standardError.write(Data("autoweb: control \(line) \(result)\n".utf8))
    }

    private func run(_ line: String) throws {
        let head = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true).map(String.init)
        if head.first == "cdp", head.count == 3 || head.count == 4 {
            try cdp(id: head[1], method: head[2], paramsJSON: head.count == 4 ? head[3] : nil)
            return
        }
        let words = line.split(separator: " ").map(String.init)
        switch (words.first, words.count) {
        case ("open", 4):
            try open(id: words[1], spec: words[2], url: words[3])
        case ("show", 2):
            try show(id: words[1])
        case ("proxy", 3):
            let profile = try profiles.profile(for: words[1])
            var message: NSString?
            if !profile.setProxyServer(words[2] == "direct" ? nil : words[2], error: &message) {
                throw AutowebError((message as String?) ?? "the proxy was refused")
            }
        default:
            throw AutowebError(
                "unknown command; use open <id> <profile> <url>, show <id>, proxy <profile> <server|direct>, or cdp <id> <method> [<json>]")
        }
    }

    private func open(id: String, spec: String, url: String) throws {
        guard ProfileStore.isValidName(id) else {
            throw AutowebError("a browser id matches [a-z0-9][a-z0-9-]{0,31}, not '\(id)'")
        }
        guard views[id] == nil else {
            throw AutowebError("browser \(id) is already open")
        }
        let profile = try profiles.profile(for: spec)
        guard let content = window.contentView else {
            throw AutowebError("the window has no content view")
        }
        let view = AWBrowserView(frame: content.bounds, url: url, profile: profile)
        content.addSubview(view)
        views[id] = view
    }

    private func show(id: String) throws {
        guard let shown = views[id] else {
            throw AutowebError("no browser \(id)")
        }
        for (_, view) in views where view !== shown {
            view.isActive = false
        }
        shown.isActive = true
    }

    private func cdp(id: String, method: String, paramsJSON: String?) throws {
        guard let view = views[id] else {
            throw AutowebError("no browser \(id)")
        }
        view.executeDevToolsMethod(method, paramsJSON: paramsJSON) { ok, resultJSON in
            let compact = resultJSON
                .replacingOccurrences(of: "\r", with: "")
                .replacingOccurrences(of: "\n", with: "")
            FileHandle.standardError.write(
                Data("autoweb: cdp-result browser=\(id) method=\(method) ok=\(ok ? "true" : "false") result=\(compact)\n".utf8))
        }
    }
}
