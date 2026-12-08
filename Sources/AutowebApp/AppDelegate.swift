import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    // AWApplication.terminate: closes the browsers, and the message loop ends after the last one.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}
