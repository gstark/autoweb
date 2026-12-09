import AppKit
import AutowebCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// The person clicked the Dock icon or opened the app again while its window was hidden.
    var onReopen: (() -> Void)?
    /// Another app handed over an `autoweb://` link (Info.plist registers the scheme).
    var onOpenLink: ((DeepLink) -> Void)?

    // AWApplication.terminate: closes the browsers, and the message loop ends after the last one.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { onReopen?() }
        return true
    }

    /// A link that does not parse (another scheme, an unknown section) is ignored.
    func application(_ application: NSApplication, open urls: [URL]) {
        for link in urls.compactMap(DeepLink.parse) { onOpenLink?(link) }
    }
}
