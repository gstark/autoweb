import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// The person clicked the Dock icon or opened the app again while its window was hidden.
    var onReopen: (() -> Void)?

    // AWApplication.terminate: closes the browsers, and the message loop ends after the last one.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { onReopen?() }
        return true
    }
}
