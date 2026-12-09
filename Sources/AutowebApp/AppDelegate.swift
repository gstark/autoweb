import AppKit
import AutowebCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// The person clicked the Dock icon or opened the app again while its window was hidden.
    var onReopen: (() -> Void)?
    /// Another app handed over an `autoweb://` link (Info.plist registers the scheme).
    var onOpenLink: ((DeepLink) -> Void)?

    /// Only the spike window of the CDP selftests quits when it closes. The main window's close button only hides it,
    /// so AppKit sees "the last window closed" when the person closes the About panel while the window is hidden;
    /// quitting then would end every agent's workspace.
    var terminateAfterLastWindowClosed = false

    // AWApplication.terminate: closes the browsers, and the message loop ends after the last one.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        terminateAfterLastWindowClosed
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
