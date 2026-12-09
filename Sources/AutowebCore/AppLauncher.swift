import Darwin
import Foundation

/// Finds Autoweb.app for the CLI and starts it, once, when a command needs it.
public enum AppLauncher {
    /// The app bundle this CLI ships in (found through any symlink on PATH), else the usual install places.
    public static func appBundle(environment: [String: String]) -> String? {
        if let app = environment["AUTOWEB_APP"], !app.isEmpty { return app }
        if let exe = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            let app = exe.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            if app.pathExtension == "app" { return app.path }
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["/Applications/Autoweb.app", home + "/Applications/Autoweb.app"].first { FileManager.default.fileExists(atPath: $0) }
    }

    public static func bundleIdentifier(_ app: String) -> String? {
        NSDictionary(contentsOfFile: app + "/Contents/Info.plist")?["CFBundleIdentifier"] as? String
    }

    /// The CLI binary to link or to run from a LaunchAgent: the one inside the app bundle, else this process.
    public static func cliBinary(environment: [String: String]) -> String? {
        appBundle(environment: environment).map(LinkInstall.helper(inBundle:)).flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil }
            ?? Bundle.main.executableURL?.resolvingSymlinksInPath().path
    }

    public static func waitForSocket(_ socket: String, seconds: Double) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !SocketClient.isServing(socket) {
            if Date() > deadline { return false }
            usleep(100_000)
        }
        return true
    }

    /// nil once the app serves `paths.socket`, else why it does not. One CLI per root launches at a time: it holds
    /// the launch lock from before `open` until the socket answers, so a second agent waits instead of starting a
    /// second copy in the gap before the new app takes its ownership lock.
    public static func ensureRunning(paths: Autoweb.Paths, appBundle: @autoclosure () -> String?, startSeconds: Double = 15) -> String? {
        let socket = paths.socket
        if SocketClient.isServing(socket) { return nil }
        let launchLock: Int32
        do { launchLock = try lock(paths.launchLock, seconds: startSeconds + 5) } catch { return "\(error)" }
        defer {
            flock(launchLock, LOCK_UN)
            close(launchLock)
        }
        if SocketClient.isServing(socket) { return nil }
        // A held ownership lock means an instance is starting up on this socket; a free one means nobody is.
        if let fd = Autoweb.lockOwnership(of: socket) {
            close(fd)
            guard let app = appBundle() else { return "Autoweb is not running and Autoweb.app was not found; set AUTOWEB_APP" }
            // -g: LaunchServices must not activate the app, or the launch itself steals focus.
            // -n with the root in its environment: an instance for exactly this root, whatever else runs.
            let launch = Process()
            launch.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            launch.arguments = ["-g", "-n", "--env", "\(Autoweb.rootEnvironmentVariable)=\(paths.root.path)", "-a", app]
            do { try launch.run() } catch { return "cannot launch \(app): \(error.localizedDescription)" }
            launch.waitUntilExit()
            guard launch.terminationStatus == 0 else { return "cannot launch \(app)" }
        }
        return waitForSocket(socket, seconds: startSeconds) ? nil : "Autoweb did not start listening on \(socket)"
    }

    /// An exclusive `flock` on `url`, waiting up to `seconds` for another holder to let go.
    static func lock(_ url: URL, seconds: Double) throws -> Int32 {
        try PrivateFile.createDirectory(url.deletingLastPathComponent())
        let fd = open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Failure("cannot open \(url.path): \(String(cString: strerror(errno)))") }
        let deadline = Date().addingTimeInterval(seconds)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, Date() < deadline else {
                close(fd)
                throw Failure("another autoweb is still starting the app on \(url.deletingLastPathComponent().path)")
            }
            usleep(50_000)
        }
        return fd
    }
}
