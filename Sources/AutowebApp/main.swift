import AppKit
import AutowebCore
import CEFBridge
import Darwin

// CEF needs its CefAppProtocol subclass to be the shared application, so it must exist before anything else
// touches NSApp.
let app = AWApplication.shared
let appDelegate = AppDelegate()
app.delegate = appDelegate

func die(_ message: String) -> Never {
    FileHandle.standardError.write(Data("autoweb: \(message)\n".utf8))
    exit(1)
}

let isTestBundle = Autoweb.isTestBuild(Autoweb.bundleIdentifier)
let root = Autoweb.root

// A test build sharing the default root would read and write the person's real profile.
if isTestBundle, Autoweb.isDefaultRoot {
    die("test builds need AUTOWEB_ROOT")
}
if let problem = Autoweb.validateRoot(root, isDefault: Autoweb.isDefaultRoot) {
    die(problem)
}
do {
    try PrivateFile.createDirectory(root)
} catch {
    die("cannot create \(root.path): \(error)")
}
// One instance per root. The CLI waits on this lock while the app starts, so it never launches a second copy. The
// descriptor stays open, and the lock held, until the process exits.
guard let ownershipLock = Autoweb.lockOwnership(of: Autoweb.paths.socket) else {
    die("another Autoweb already runs on \(root.path)")
}
Autoweb.markRoot(root)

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
    die("CEF failed to start")
}
let profiles = ProfileStore(cacheRoot: cefRoot, config: ConfigStore(file: Autoweb.paths.configFile))

// The CDP and extension selftests drive a fixed example.com browser through TestControl in a plain window whose
// content is that browser alone. Every other launch, test builds included, gets the full window, starts empty and
// leaves its tabs to the CLI and the person.
let isSpike = isTestBundle && (cdpPort > 0 || testExtensionPath != nil)
let model = MainActor.assumeIsolated { BrowserModel() }
let mainWindow: MainWindow? = isSpike ? nil : MainActor.assumeIsolated {
    MainWindow(model: model, frameKey: MainWindow.frameKey(root: resolvedRoot))
}
let window: NSWindow = mainWindow?.window ?? {
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
        styleMask: [.titled, .closable, .miniaturizable, .resizable],
        backing: .buffered,
        defer: false)
    window.title = "Autoweb"
    // Swift holds the window; AppKit must not release it a second time on close.
    window.isReleasedWhenClosed = false
    window.center()
    return window
}()

let testControl: TestControl? = {
    guard isSpike else { return nil }
    // The main browser uses CEF's global context.
    let mainView = AWBrowserView(frame: window.contentView!.bounds, url: "https://example.com", profile: nil)
    window.contentView!.addSubview(mainView)
    mainView.isActive = true
    return TestControl.start(window: window, mainView: mainView, profiles: profiles)
}()

// Top-level code runs on the main thread, but Swift does not treat it as the main actor.
let browser = MainActor.assumeIsolated {
    Browser(model: model, window: window, tabContainer: mainWindow?.tabContainer ?? window.contentView!,
            profiles: profiles, logsFolder: Autoweb.paths.logsFolder)
}
MainActor.assumeIsolated {
    if let mainWindow {
        mainWindow.browser = browser
        MainMenu.install(for: mainWindow)
        appDelegate.onReopen = { mainWindow.showForPerson(nil) }
    }
}
// orderBack shows the window without making it key or activating the app, so the person keeps their focus.
window.orderBack(nil)

do {
    try SocketServer.serve(path: Autoweb.paths.socket) { request in
        await browser.handle(request)
    }
} catch {
    die("\(error)")
}

// autoweb quit, pkill, and logout must close browsers and run CefShutdown instead of killing CEF mid-write.
signal(SIGTERM, SIG_IGN)
let sigtermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
sigtermSource.setEventHandler {
    NSApp.terminate(nil)
}
sigtermSource.resume()

AWCEFRuntime.runMessageLoop()
sigtermSource.cancel()
// A CLI that finds no socket file knows at once that nobody serves; the lock goes with the process.
unlink(Autoweb.paths.socket)
AWCEFRuntime.shutdown()
_ = ownershipLock
FileHandle.standardError.write(Data("autoweb: shutdown\n".utf8))
