import AppKit
import CEFBridge

// CEF needs its CefAppProtocol subclass to be the shared application, so it must exist before anything else
// touches NSApp.
let app = AWApplication.shared
let delegate = AppDelegate()
app.delegate = delegate

let defaultRoot = FileManager.default.homeDirectoryForCurrentUser
    .appending(path: "Library/Application Support/autoweb")
let root = ProcessInfo.processInfo.environment["AUTOWEB_ROOT"].flatMap { $0.isEmpty ? nil : URL(filePath: $0) }
    ?? defaultRoot

let isTestBundle = Bundle.main.bundleIdentifier?.hasSuffix(".test") == true

// A test build sharing the default root would read and write the person's real profile.
if isTestBundle,
   root.resolvingSymlinksInPath().standardizedFileURL == defaultRoot.resolvingSymlinksInPath().standardizedFileURL {
    FileHandle.standardError.write(Data("autoweb: test builds need AUTOWEB_ROOT\n".utf8))
    exit(1)
}

do {
    try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
} catch {
    FileHandle.standardError.write(Data("autoweb: cannot create \(root.path): \(error)\n".utf8))
    exit(1)
}

// Production will expose CDP through its own proxy later, so a raw debugging port must never open outside .test builds.
let cdpPort: Int32 = isTestBundle
    ? (ProcessInfo.processInfo.environment["AUTOWEB_TEST_CDP_PORT"].flatMap(Int32.init) ?? 0)
    : 0

// CEF resolves symlinks in a profile's cache path but not in root_cache_path, and then rejects the profile as
// outside the root (/private/tmp is not under /tmp) and keeps it in memory. A resolved root matches both.
// realpath, because URL.resolvingSymlinksInPath() turns /private/tmp back into /tmp.
let resolvedRoot = realpath(root.path, nil).map { pointer in
    defer { free(pointer) }
    return URL(filePath: String(cString: pointer))
} ?? root
let cefRoot = resolvedRoot.appending(path: "cef")
// Test-only for now: the product's ext load command will decide how extensions are installed per profile. Until then
// the selftest needs a way to load its own extension at startup.
let testExtensionPath: String? = isTestBundle
    ? ProcessInfo.processInfo.environment["AUTOWEB_TEST_LOAD_EXTENSION"].flatMap { $0.isEmpty ? nil : $0 }
    : nil
guard AWCEFRuntime.start(
    rootCachePath: cefRoot.path, remoteDebuggingPort: cdpPort, unpackedExtensionPath: testExtensionPath) else {
    FileHandle.standardError.write(Data("autoweb: CEF failed to start\n".utf8))
    exit(1)
}
let profiles = ProfileStore(cacheRoot: cefRoot)

let window = NSWindow(
    contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
    styleMask: [.titled, .closable, .miniaturizable, .resizable],
    backing: .buffered,
    defer: false)
window.title = "Autoweb"
// Swift holds the window; AppKit must not release it a second time on close.
window.isReleasedWhenClosed = false
window.center()
// The main browser uses CEF's global context.
let mainView = AWBrowserView(frame: window.contentView!.bounds, url: "https://example.com", profile: nil)
window.contentView!.addSubview(mainView)
mainView.isActive = true
// Held in a global because the notification center does not retain its observer.
let testControl = TestControl.start(window: window, mainView: mainView, profiles: profiles)
// orderBack shows the window without making it key or activating the app, so the person keeps their focus.
window.orderBack(nil)

// autoweb quit, pkill, and logout must close browsers and run CefShutdown instead of killing CEF mid-write.
signal(SIGTERM, SIG_IGN)
let sigtermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
sigtermSource.setEventHandler {
    NSApp.terminate(nil)
}
sigtermSource.resume()

AWCEFRuntime.runMessageLoop()
sigtermSource.cancel()
AWCEFRuntime.shutdown()
FileHandle.standardError.write(Data("autoweb: shutdown\n".utf8))
