import AppKit
import AutowebCore
import CEFBridge
import Darwin

/// AWApplication's terminate: closes every browser at once, and nothing asks the delegate first. The workspaces,
/// sessionStorage, passkeys and tab pictures are saved here first, while every tab is still open, whichever way the
/// quit came (⌘Q, SIGTERM, `autoweb quit`).
final class AutowebApplication: AWApplication {
    /// Nil until the browser exists, and again once the save has started.
    var beforeQuit: (@MainActor () async -> Void)?
    /// A page that never answers must not keep Autoweb from quitting.
    static let saveDeadline: TimeInterval = 15
    private var saving = false
    private var closing = false

    override func terminate(_ sender: Any?) {
        // A second ⌘Q during the save would close the tabs before their state is read.
        guard !saving else { return }
        guard let beforeQuit else { return closeBrowsers() }
        self.beforeQuit = nil
        saving = true
        Task { @MainActor in
            await beforeQuit()
            self.closeBrowsers()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.saveDeadline) { self.closeBrowsers() }
    }

    private func closeBrowsers() {
        saving = false
        guard !closing else { return }
        closing = true
        super.terminate(nil)
    }
}

// CEF needs its CefAppProtocol subclass to be the shared application, so it must exist before anything else
// touches NSApp.
let app = AutowebApplication.shared as! AutowebApplication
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

// The CDP and extension selftests read CEF's raw port at a number they chose. Every other launch gives CEF a loopback
// port that only the CDP proxy names; agents and Playwright connect to the proxy (cdp.json, autoweb cdp url).
let testCDPPort: Int32 = isTestBundle
    ? (ProcessInfo.processInfo.environment["AUTOWEB_TEST_CDP_PORT"].flatMap(Int32.init) ?? 0)
    : 0
let cdpPort: Int32 = testCDPPort > 0 ? testCDPPort : (CDPProxy.freeLoopbackPort().map(Int32.init) ?? 0)

// CEF resolves symlinks in a profile's cache path but not in root_cache_path, and then rejects the profile as
// outside the root (/private/tmp is not under /tmp) and keeps it in memory. A resolved root matches both.
// realpath, because URL.resolvingSymlinksInPath() turns /private/tmp back into /tmp.
let resolvedRoot = realpath(root.path, nil).map { pointer in
    defer { free(pointer) }
    return URL(filePath: String(cString: pointer))
} ?? root
let cefRoot = resolvedRoot.appending(path: "cef")
// The extension selftest loads its own extension, as is, beside the ones ext load installed.
let testExtensionPath: String? = isTestBundle
    ? ProcessInfo.processInfo.environment["AUTOWEB_TEST_LOAD_EXTENSION"].flatMap { $0.isEmpty ? nil : $0 }
    : nil
let (config, extensions, extensionPaths) = MainActor.assumeIsolated { () -> (ConfigStore, ExtensionStore, [String]) in
    let config = ConfigStore(file: Autoweb.paths.configFile)
    let extensions = ExtensionStore(config: config, folder: resolvedRoot.appending(path: "extensions"))
    // Chrome reads the list once, here: ext load and ext remove take effect at the next launch.
    let paths = extensions.startupPaths() + (testExtensionPath.map { [$0] } ?? [])
    return (config, extensions, paths)
}
guard AWCEFRuntime.start(
    rootCachePath: cefRoot.path, remoteDebuggingPort: cdpPort,
    unpackedExtensionPath: extensionPaths.isEmpty ? nil : extensionPaths.joined(separator: ",")) else {
    die("CEF failed to start")
}
let profiles = MainActor.assumeIsolated { ProfileStore(cacheRoot: cefRoot, config: config) }

// The CDP and extension selftests drive one browser through TestControl in a plain window whose content is that
// browser alone. It opens AUTOWEB_TEST_START_URL (https://example.com when unset), so the selftests can start on a
// local server and run offline. Every other launch, test builds included, gets the full window, starts empty and
// leaves its tabs to the CLI and the person.
let isSpike = isTestBundle && (testCDPPort > 0 || testExtensionPath != nil)
let model = MainActor.assumeIsolated { BrowserModel() }
let usageSampler = MainActor.assumeIsolated { UsageSampler() }
let thumbnails = MainActor.assumeIsolated { ThumbnailStore(root: root) }
let mainWindow: MainWindow? = isSpike ? nil : MainActor.assumeIsolated {
    MainWindow(model: model, usage: usageSampler, thumbnails: thumbnails, frameKey: MainWindow.frameKey(root: resolvedRoot))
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

let testControl: TestControl? = MainActor.assumeIsolated {
    guard isSpike else { return nil }
    // The main browser uses CEF's global context.
    let startURL = ProcessInfo.processInfo.environment["AUTOWEB_TEST_START_URL"]
        .flatMap { $0.isEmpty ? nil : $0 } ?? "https://example.com"
    let mainView = AWBrowserView(frame: window.contentView!.bounds, url: startURL, profile: nil)
    window.contentView!.addSubview(mainView)
    mainView.isActive = true
    return TestControl.start(window: window, mainView: mainView, profiles: profiles)
}

// Top-level code runs on the main thread, but Swift does not treat it as the main actor.
let browser = MainActor.assumeIsolated {
    Browser(model: model, window: window, tabContainer: mainWindow?.tabContainer ?? window.contentView!,
            config: config, profiles: profiles, extensions: extensions, usageSampler: usageSampler,
            thumbnails: thumbnails, logsFolder: Autoweb.paths.logsFolder)
}
// The selftest's way to run a 1Password fill against a stand-in `op`; nil in every build but `.test`.
let onePasswordTestHook = MainActor.assumeIsolated { isSpike ? nil : OnePasswordTestHook.start(browser: browser) }
let cdpStateFile = root.appending(path: "cdp.json")
if cdpPort > 0 {
    do {
        let proxy = try CDPProxy.start(upstreamPort: Int(cdpPort), stateFile: cdpStateFile) { await browser.cdpTabMap() }
        MainActor.assumeIsolated { browser.cdpProxy = proxy }
    } catch {
        FileHandle.standardError.write(Data("autoweb: the CDP proxy did not start: \(error)\n".utf8))
    }
}
MainActor.assumeIsolated {
    if !isSpike {
        // Restored tabs stay unloaded: no browser and no renderer until one is shown or a command needs it.
        browser.workspacesFile = root.appending(path: "workspaces.json")
        // Pictures of tabs that did not come back are deleted; the restored tabs keep theirs.
        thumbnails.pruneOrphans(keeping: browser.restoreWorkspaces())
        model.onSaveNeeded = { browser.scheduleSave() }
        browser.startLifecycle()
    } else {
        thumbnails.pruneOrphans(keeping: [])
    }
    // A crash during an earlier `ext load` or `ext remove` can leave hidden transient folders in the store; the sweep
    // runs off the main actor because a large extension takes long enough to delete to drop frames.
    extensions.pruneOrphans()
    app.beforeQuit = { await browser.gracefulQuit() }
    appDelegate.terminateAfterLastWindowClosed = isSpike
    if let mainWindow {
        mainWindow.browser = browser
        MainMenu.install(for: mainWindow)
        appDelegate.onReopen = { mainWindow.showForPerson(nil) }
        appDelegate.onOpenLink = { mainWindow.open($0) }
    }
}
// orderBack shows the window without making it key or activating the app, so the person keeps their focus. The main
// window's showQuietly also starts CPU sampling and tab pictures, which run only while the window can be seen.
MainActor.assumeIsolated {
    if let mainWindow { mainWindow.showQuietly() } else { window.orderBack(nil) }
}

let socketServer: SocketServerHandle
do {
    socketServer = try SocketServer.serve(path: Autoweb.paths.socket) { request in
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
// Stop the accept loop and unlink the socket so a CLI knows at once that nobody serves; the lock goes with the process.
socketServer.stop()
MainActor.assumeIsolated { browser.cdpProxy?.stop() }
AWCEFRuntime.shutdown()
_ = ownershipLock
FileHandle.standardError.write(Data("autoweb: shutdown\n".utf8))
