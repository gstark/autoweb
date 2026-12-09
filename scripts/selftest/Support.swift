import CoreGraphics
import Darwin
import Foundation

// MARK: - Helpers

struct ProcessResult {
    let status: Int32
    let stdout: String
    let stderr: String
}

func runProcess(_ path: String, _ args: [String], env: [String: String]? = nil) -> ProcessResult {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: path)
    proc.arguments = args
    if let env {
        proc.environment = env
    }
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe

    do {
        try proc.run()
    } catch {
        return ProcessResult(status: -1, stdout: "", stderr: "failed to run \(path): \(error)")
    }

    // Drain stderr concurrently so large stdout (e.g. ioreg -l -w 0) cannot deadlock on full pipe buffers.
    let errLock = NSLock()
    var errData = Data()
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global().async {
        let data = errPipe.fileHandleForReading.readDataToEndOfFile()
        errLock.lock()
        errData = data
        errLock.unlock()
        group.leave()
    }

    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    group.wait()
    proc.waitUntilExit()

    errLock.lock()
    let finalErr = errData
    errLock.unlock()

    return ProcessResult(
        status: proc.terminationStatus,
        stdout: String(decoding: outData, as: UTF8.self),
        stderr: String(decoding: finalErr, as: UTF8.self)
    )
}

func pickFreePort() -> Int {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    precondition(fd >= 0, "socket() failed")
    defer { close(fd) }

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

    let bindRes = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    precondition(bindRes == 0, "bind() failed")

    var bound = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let nameRes = withUnsafeMutablePointer(to: &bound) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(fd, $0, &len)
        }
    }
    precondition(nameRes == 0, "getsockname() failed")
    return Int(UInt16(bigEndian: bound.sin_port))
}

func appBundleID(appPath: String) -> String {
    let plistPath = URL(fileURLWithPath: appPath).appendingPathComponent("Contents/Info.plist").path
    guard let data = FileManager.default.contents(atPath: plistPath),
          let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          let id = plist["CFBundleIdentifier"] as? String else {
        fatalError("cannot read CFBundleIdentifier from \(plistPath)")
    }
    return id
}

func frontmostASN() -> String {
    runProcess("/usr/bin/lsappinfo", ["front"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
}

// `lsappinfo front` prints `ASN:0x0-0x156156:` and `lsappinfo find` prints `ASN:0x0-0x156156-"Name":`.
func normalizedASN(_ text: String) -> String? {
    guard let range = text.range(of: #"ASN:0x[0-9a-fA-F]+-0x[0-9a-fA-F]+"#, options: .regularExpression) else {
        return nil
    }
    return String(text[range]).lowercased()
}

// By PID, because another copy of the test app (a demo run) can share the bundle ID, and lsappinfo find bundleid=
// then lists both.
func runningASN(pid: pid_t) -> String? {
    normalizedASN(runProcess("/usr/bin/lsappinfo", ["find", "pid=\(pid)"]).stdout)
}

func matchingPIDs(pattern: String) -> [pid_t] {
    let res = runProcess("/usr/bin/pgrep", ["-f", pattern])
    guard res.status == 0 else { return [] }
    return res.stdout
        .split(whereSeparator: \.isNewline)
        .compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
}

func secureInputPIDs() -> Set<pid_t> {
    let res = runProcess("/usr/sbin/ioreg", ["-l", "-w", "0"])
    guard let regex = try? NSRegularExpression(pattern: #"SecureInputPID"\s*=\s*(\d+)"#) else {
        return []
    }
    let text = res.stdout
    let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
    var pids = Set<pid_t>()
    for match in matches {
        if let range = Range(match.range(at: 1), in: text), let pid = pid_t(text[range]) {
            pids.insert(pid)
        }
    }
    return pids
}

func readFileText(_ path: String) -> String {
    (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
}

// MARK: - Background Frontmost Sampler

final class FrontmostSampler: @unchecked Sendable {
    private let queue = DispatchQueue(label: "autoweb.selftest.frontmost")
    private let lock = NSLock()
    private var asns = Set<String>()
    private var running = false
    private var timer: DispatchSourceTimer?

    func record(_ asn: String) {
        guard !asn.isEmpty else { return }
        lock.lock()
        asns.insert(asn)
        lock.unlock()
    }

    func start() {
        queue.sync {
            guard !running else { return }
            running = true
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: .milliseconds(50))
            t.setEventHandler { [weak self] in
                guard let self else { return }
                self.record(frontmostASN())
            }
            timer = t
            t.resume()
        }
    }

    func stop() -> [String] {
        queue.sync {
            timer?.cancel()
            timer = nil
            running = false
        }
        lock.lock()
        let snapshot = Array(asns).sorted()
        lock.unlock()
        return snapshot
    }
}

// MARK: - Window Order & Sheet/Dialog Tracker

final class WindowTracker {
    private let initialFrontWindowID: Int?
    private let initialFrontOwner: String
    private(set) var violations: [String] = []
    private(set) var sampleCount = 0

    init() {
        let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        if let firstLayer0 = list.first(where: { ($0[kCGWindowLayer as String] as? Int) == 0 }) {
            initialFrontWindowID = firstLayer0[kCGWindowNumber as String] as? Int
            initialFrontOwner = (firstLayer0[kCGWindowOwnerName as String] as? String) ?? "unknown"
        } else {
            initialFrontWindowID = nil
            initialFrontOwner = "none"
        }
    }

    func sample(stage: String, appPIDs: Set<pid_t>) {
        sampleCount += 1
        let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        var appWindows: [(index: Int, id: Int, layer: Int, name: String)] = []
        var frontIdx: Int?
        var firstOtherLayer0Idx: Int?

        for (idx, info) in list.enumerated() {
            let pid = pid_t((info[kCGWindowOwnerPID as String] as? Int) ?? -1)
            let layer = (info[kCGWindowLayer as String] as? Int) ?? -1
            let wid = (info[kCGWindowNumber as String] as? Int) ?? -1
            let name = (info[kCGWindowName as String] as? String) ?? ""

            if let targetID = initialFrontWindowID, wid == targetID {
                frontIdx = idx
            }
            if appPIDs.contains(pid) {
                appWindows.append((idx, wid, layer, name))
            } else if layer == 0, firstOtherLayer0Idx == nil {
                firstOtherLayer0Idx = idx
            }
        }

        if appWindows.count != 1 {
            let detail = appWindows.map { "id=\($0.id) layer=\($0.layer) name='\($0.name)'" }.joined(separator: ", ")
            violations.append("\(stage): expected 1 on-screen window, found \(appWindows.count) [\(detail)]")
            return
        }

        let win = appWindows[0]
        if win.layer != 0 {
            violations.append("\(stage): window layer is \(win.layer), expected 0")
        }
        if let frontIdx {
            if win.index <= frontIdx {
                violations.append("\(stage): window raised ahead of initial front window '\(initialFrontOwner)' (app index \(win.index) <= front index \(frontIdx))")
            }
        } else if let otherIdx = firstOtherLayer0Idx, win.index <= otherIdx {
            violations.append("\(stage): window raised to front of layer-0 windows (app index \(win.index) <= other index \(otherIdx))")
        }
    }
}

// MARK: - Minimal CDP Client (URLSessionWebSocketTask)

enum CDPError: Error, CustomStringConvertible {
    case timeout(String)
    case protocolError(String)
    case disconnected(String)
    case evalException(String)

    var description: String {
        switch self {
        case .timeout(let msg): return "timeout: \(msg)"
        case .protocolError(let msg): return "CDP error: \(msg)"
        case .disconnected(let msg): return "WebSocket disconnected: \(msg)"
        case .evalException(let msg): return "JS exception: \(msg)"
        }
    }
}

final class CDPClient: @unchecked Sendable {
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private let lock = NSLock()
    private var nextID = 1
    private var pending: [Int: (Result<[String: Any], Error>) -> Void] = [:]
    private var closed = false

    init(wsURL: URL) {
        let config = URLSessionConfiguration.ephemeral
        self.session = URLSession(configuration: config)
        self.task = session.webSocketTask(with: wsURL)
        self.task.resume()
        self.receiveLoop()
    }

    private func receiveLoop() {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                self.failAll(CDPError.disconnected(error.localizedDescription))
            case .success(let message):
                let data: Data?
                switch message {
                case .string(let text): data = text.data(using: .utf8)
                case .data(let raw): data = raw
                @unknown default: data = nil
                }
                if let data,
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let id = json["id"] as? Int {
                    self.lock.lock()
                    let cb = self.pending.removeValue(forKey: id)
                    self.lock.unlock()
                    if let errObj = json["error"] as? [String: Any] {
                        let msg = (errObj["message"] as? String) ?? "\(errObj)"
                        cb?(.failure(CDPError.protocolError(msg)))
                    } else {
                        cb?(.success((json["result"] as? [String: Any]) ?? [:]))
                    }
                }
                self.lock.lock()
                let isClosed = self.closed
                self.lock.unlock()
                if !isClosed {
                    self.receiveLoop()
                }
            }
        }
    }

    private func failAll(_ error: Error) {
        lock.lock()
        closed = true
        let callbacks = pending.values
        pending.removeAll()
        lock.unlock()
        for cb in callbacks {
            cb(.failure(error))
        }
    }

    @discardableResult
    func call(_ method: String, params: [String: Any] = [:], timeout: TimeInterval = 5.0) throws -> [String: Any] {
        lock.lock()
        if closed {
            lock.unlock()
            throw CDPError.disconnected("client closed")
        }
        let id = nextID
        nextID += 1
        let sem = DispatchSemaphore(value: 0)
        var outcome: Result<[String: Any], Error>?
        pending[id] = { res in
            outcome = res
            sem.signal()
        }
        lock.unlock()

        let payload: [String: Any] = ["id": id, "method": method, "params": params]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let text = String(decoding: data, as: UTF8.self)
        task.send(.string(text)) { [weak self] error in
            if let error, let self {
                self.lock.lock()
                let cb = self.pending.removeValue(forKey: id)
                self.lock.unlock()
                cb?(.failure(CDPError.disconnected(error.localizedDescription)))
            }
        }

        if sem.wait(timeout: .now() + timeout) == .timedOut {
            lock.lock()
            pending.removeValue(forKey: id)
            lock.unlock()
            throw CDPError.timeout(method)
        }
        return try outcome!.get()
    }

    func evaluate(_ expression: String, timeout: TimeInterval = 5.0) throws -> Any? {
        let res = try call("Runtime.evaluate", params: [
            "expression": expression,
            "returnByValue": true,
            "awaitPromise": false
        ], timeout: timeout)
        if let ex = res["exceptionDetails"] as? [String: Any] {
            let text = (ex["text"] as? String) ?? "\(ex)"
            throw CDPError.evalException(text)
        }
        return (res["result"] as? [String: Any])?["value"]
    }

    func elementCenter(_ selector: String) throws -> (x: Double, y: Double) {
        let js = """
        (() => {
          const el = document.querySelector(\(String(reflecting: selector)));
          if (!el) return null;
          const r = el.getBoundingClientRect();
          return { x: r.left + r.width / 2, y: r.top + r.height / 2 };
        })()
        """
        guard let dict = try evaluate(js) as? [String: Any],
              let x = dict["x"] as? Double,
              let y = dict["y"] as? Double else {
            throw CDPError.protocolError("element not found: \(selector)")
        }
        return (x, y)
    }

    func dispatchMouseMove(x: Double, y: Double) throws {
        try call("Input.dispatchMouseEvent", params: [
            "type": "mouseMoved",
            "x": x,
            "y": y,
            "button": "none",
            "buttons": 0
        ])
    }

    func dispatchClick(x: Double, y: Double, timeout: TimeInterval = 5.0) throws {
        try call("Input.dispatchMouseEvent", params: [
            "type": "mouseMoved",
            "x": x,
            "y": y,
            "button": "none",
            "buttons": 0
        ], timeout: timeout)
        try call("Input.dispatchMouseEvent", params: [
            "type": "mousePressed",
            "x": x,
            "y": y,
            "button": "left",
            "buttons": 1,
            "clickCount": 1
        ], timeout: timeout)
        try call("Input.dispatchMouseEvent", params: [
            "type": "mouseReleased",
            "x": x,
            "y": y,
            "button": "left",
            "buttons": 0,
            "clickCount": 1
        ], timeout: timeout)
    }

    func typeText(_ text: String) throws {
        for ch in text {
            let s = String(ch)
            var downParams: [String: Any] = [
                "type": "keyDown",
                "key": s,
                "text": s,
                "unmodifiedText": s
            ]
            var upParams: [String: Any] = [
                "type": "keyUp",
                "key": s
            ]
            if let scalar = ch.unicodeScalars.first, scalar.isASCII {
                let upper = Character(s.uppercased()).unicodeScalars.first!.value
                if upper >= 65 && upper <= 90 {
                    downParams["code"] = "Key\(s.uppercased())"
                    upParams["code"] = "Key\(s.uppercased())"
                    downParams["windowsVirtualKeyCode"] = Int(upper)
                    upParams["windowsVirtualKeyCode"] = Int(upper)
                }
            }
            try call("Input.dispatchKeyEvent", params: downParams)
            try call("Input.dispatchKeyEvent", params: upParams)
        }
    }

    func close() {
        lock.lock()
        closed = true
        pending.removeAll()
        lock.unlock()
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }
}

extension CDPClient {
    // Polls until the expression returns true, because page loads and cross-process state (cookies, storage,
    // visibility) settle asynchronously.
    func waitFor(_ expression: String, timeout: TimeInterval) -> Bool {
        waitUntil(timeout: timeout) { (try? evaluate(expression)) as? Bool == true }
    }

    func string(_ expression: String) -> String {
        ((try? evaluate(expression)) as? String) ?? "<eval failed>"
    }
}

// Several browsers share one CDP port, so targets are picked by URL: each test browser opens a distinct one.
func pageTargets(port: Int) -> [[String: Any]] {
    cdpTargets(port: port).filter { ($0["type"] as? String) == "page" }
}

// Every target in /json/list: pages, service workers, background pages and others.
func cdpTargets(port: Int) -> [[String: Any]] {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 1.0
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let sem = DispatchSemaphore(value: 0)
    var fetched: Data?
    session.dataTask(with: URL(string: "http://127.0.0.1:\(port)/json/list")!) { data, response, _ in
        if let http = response as? HTTPURLResponse, http.statusCode == 200 {
            fetched = data
        }
        sem.signal()
    }.resume()
    _ = sem.wait(timeout: .now() + 1.5)
    guard let data = fetched, let targets = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
        return []
    }
    return targets
}

func waitForPageWebSocket(port: Int, timeout: TimeInterval, matching: (String) -> Bool) -> URL? {
    var found: URL?
    waitUntil(timeout: timeout, pollInterval: 0.15) {
        let target = pageTargets(port: port).first { ($0["url"] as? String).map(matching) == true }
        found = (target?["webSocketDebuggerUrl"] as? String).flatMap(URL.init(string:))
        return found != nil
    }
    return found
}

// MARK: - Shared helpers

/// Polls until `condition` holds or `timeout` passes, and returns whether it held. Loads, quits and log lines settle
/// asynchronously, and a poll returns as soon as they do instead of sleeping for the worst case.
@discardableResult
func waitUntil(timeout: TimeInterval, pollInterval: TimeInterval = 0.1, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while true {
        if condition() { return true }
        if Date() >= deadline { return false }
        usleep(useconds_t(pollInterval * 1_000_000))
    }
}

/// The permission bits of `path` itself (lstat, so a symlink is not followed), or nil when it does not exist.
func fileMode(_ path: String) -> UInt16? {
    var st = stat()
    guard lstat(path, &st) == 0 else { return nil }
    return UInt16(st.st_mode & 0o777)
}

/// A mode for a failure message: "600", or "missing".
func octal(_ mode: UInt16?) -> String {
    mode.map { String($0, radix: 8) } ?? "missing"
}

// MARK: - CLI

/// Runs the autoweb CLI inside the test app with its own AUTOWEB_ROOT. Every other AUTOWEB_ variable of the caller
/// (a workspace, an app path, a test CDP port, AUTOWEB_INSTANT) is dropped, so the person's shell cannot change a result.
struct SelftestCLI: Sendable {
    let path: String
    let env: [String: String]

    init(appPath: String, root: String, extraEnv: [String: String] = [:]) {
        path = "\(appPath)/Contents/Helpers/autoweb"
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("AUTOWEB_") }
        env["AUTOWEB_ROOT"] = root
        env.merge(extraEnv) { $1 }
        self.env = env
    }

    func run(_ args: String...) -> ProcessResult {
        run(args)
    }

    func run(_ args: [String]) -> ProcessResult {
        runProcess(path, args, env: env)
    }

    /// nil when the command exits 0, otherwise the command and its output.
    func ok(_ args: [String]) -> String? {
        let res = run(args)
        return res.status == 0 ? nil : "\(args.joined(separator: " ")): \(res.stdout) \(res.stderr)"
    }

    /// The command's --raw stdout, trimmed.
    func raw(_ args: [String]) -> String {
        run(args + ["--raw"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func background(_ args: String...) -> BackgroundCLIJob {
        let path = path, env = env
        return BackgroundCLIJob { runProcess(path, args, env: env) }
    }
}

/// One CLI command running on another thread, with how long it took.
final class BackgroundCLIJob: @unchecked Sendable {
    private let group = DispatchGroup()
    private var outcome: (result: ProcessResult, seconds: TimeInterval)?

    init(_ body: @escaping @Sendable () -> ProcessResult) {
        group.enter()
        DispatchQueue.global().async {
            let start = Date()
            let result = body()
            self.outcome = (result, Date().timeIntervalSince(start))
            self.group.leave()
        }
    }

    func wait() -> (result: ProcessResult, seconds: TimeInterval) {
        group.wait()
        return outcome!
    }
}

// MARK: - App instance

// One copy of the test app in the plain spike window (TestControl), with its own AUTOWEB_ROOT, CDP port and stderr log.
final class AppInstance {
    let appPath: String
    let bundleID: String
    let root: String
    let stderrPath: String
    let cdpPort: Int
    let extraEnv: [String: String]
    let extraArgs: [String]
    private(set) var mainPID: pid_t?
    private(set) var asn: String?
    private(set) var launchError: String?

    var exePattern: String { "\(appPath)/Contents/MacOS/Autoweb" }

    // extraEnv reaches the app through open --env: open -n does not pass the selftest's environment on. extraArgs are
    // Chromium switches, such as --host-resolver-rules.
    init(appPath: String, bundleID: String, root: String, logName: String = "stderr.log",
         extraEnv: [String: String] = [:], extraArgs: [String] = []) {
        self.appPath = appPath
        self.bundleID = bundleID
        self.root = root
        self.stderrPath = "\(root)/\(logName)"
        self.cdpPort = pickFreePort()
        self.extraEnv = extraEnv
        self.extraArgs = extraArgs
    }

    // Returns an error message, or nil once the app runs and its ASN is known.
    @discardableResult
    func launch() -> String? {
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        // The stderr log lives in the root, and Autoweb refuses a non-empty root that it does not recognize as its own.
        FileManager.default.createFile(atPath: "\(root)/.autoweb-root", contents: Data("autoweb\n".utf8))
        var args = ["-g", "-n", "--env", "AUTOWEB_ROOT=\(root)", "--env", "AUTOWEB_TEST_CDP_PORT=\(cdpPort)"]
        for (key, value) in extraEnv.sorted(by: { $0.key < $1.key }) {
            args += ["--env", "\(key)=\(value)"]
        }
        args += ["--stderr", stderrPath, appPath]
        if !extraArgs.isEmpty {
            args += ["--args"] + extraArgs
        }
        let res = runProcess("/usr/bin/open", args)
        if res.status != 0 {
            launchError = "open exited \(res.status): \(res.stderr)"
            return launchError
        }
        waitUntil(timeout: 5.0, pollInterval: 0.05) {
            mainPID = matchingPIDs(pattern: exePattern).first
            return mainPID != nil
        }
        // LaunchServices forgets an app's ASN once it exits, so the ASN must be learned while the app runs;
        // resolving the sampled ASNs only at the end would never match Autoweb.
        if let pid = mainPID {
            waitUntil(timeout: 5.0, pollInterval: 0.05) {
                asn = runningASN(pid: pid)
                return asn != nil
            }
        }
        launchError = mainPID == nil ? "the Autoweb process did not appear" : nil
        return launchError
    }

    func pids() -> Set<pid_t> {
        Set(matchingPIDs(pattern: appPath))
    }

    func log() -> String {
        readFileText(stderrPath)
    }

    func waitForLog(timeout: TimeInterval, _ predicate: (String) -> Bool) -> String? {
        var text = ""
        return waitUntil(timeout: timeout, pollInterval: 0.05, { text = log(); return predicate(text) }) ? text : nil
    }

    // Sends one control command and returns "ok", "error=<message>", or a timeout description.
    func control(_ line: String, timeout: TimeInterval = 10.0) -> String {
        let prefix = "autoweb: control \(line) "
        let count = { (text: String) in text.components(separatedBy: "\n").filter { $0.hasPrefix(prefix) }.count }
        let before = count(log())
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name("\(bundleID).control"), object: nil, userInfo: ["command": line],
            deliverImmediately: true)
        guard let text = waitForLog(timeout: timeout, { count($0) > before }),
              let reply = text.components(separatedBy: "\n").last(where: { $0.hasPrefix(prefix) }) else {
            return "no 'autoweb: control \(line) ...' line within \(Int(timeout)) s"
        }
        return String(reply.dropFirst(prefix.count))
    }

    // SIGTERM must run terminate: -> close browsers -> CefShutdown. Returns nil on a clean quit.
    func quit(timeout: TimeInterval = 10.0) -> String? {
        guard let pid = mainPID ?? matchingPIDs(pattern: exePattern).first else {
            return "main Autoweb PID not found"
        }
        kill(pid, SIGTERM)
        let allExited = waitUntil(timeout: timeout) { pids().isEmpty }
        if !allExited {
            return "Autoweb processes still running after \(Int(timeout)) s (PIDs: \(pids().sorted()))"
        }
        return shutdownLogProblem(stderrPath)
    }

    func forceKill() {
        let remaining = pids()
        for pid in remaining {
            kill(pid, SIGKILL)
        }
        waitUntil(timeout: 3.0, pollInterval: 0.05) { pids().isEmpty }
    }
}

/// nil when the app's stderr log ends with its shutdown line.
func shutdownLogProblem(_ logPath: String) -> String? {
    let last = readFileText(logPath)
        .split(whereSeparator: \.isNewline)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .last { !$0.isEmpty } ?? ""
    return last == "autoweb: shutdown" ? nil : "stderr did not end with 'autoweb: shutdown' (last line: '\(last)')"
}

// MARK: - Suite context

/// What every suite shares: its temporary folder and root, the frontmost and window samplers that start before the
/// first launch, the ASNs of each app it ran, and a cleanup that leaves no process, folder or window-frame default.
final class SelftestContext {
    let name: String
    let appPath: String
    let appID: String
    let tempBase: String
    let root: String
    /// The stderr log of a product launch that names no other.
    let defaultLog: String
    let sampler = FrontmostSampler()
    let tracker: WindowTracker
    var asns: [String?] = []
    var secureInputLeaks: [String] = []
    private(set) var trackedFrameKeys: Set<String> = []
    private(set) var spikeInstances: [AppInstance] = []
    /// The stderr log of the last product launch, read by quitAndWait for the shutdown line.
    private(set) var lastLogPath: String?

    var exePattern: String { "\(appPath)/Contents/MacOS/Autoweb" }

    init(name: String, appPath: String, appID: String) {
        self.name = name
        self.appPath = appPath
        self.appID = appID
        tempBase = "/tmp/aw-selftest-\(name)-\(getpid())"
        root = "\(tempBase)/root"
        defaultLog = "\(tempBase)/stderr.log"
        sampler.record(frontmostASN())
        tracker = WindowTracker()
        // Sampling starts before launch, so even a brief activation at startup is caught.
        sampler.start()
        registerRoot(root)
    }

    /// Creates `path` and remembers the window-frame default the app keeps under its resolved name, for cleanup.
    func registerRoot(_ path: String) {
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        // realpath, because the app names the key after /private/tmp/..., not /tmp/...
        let resolved = realpath(path, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        } ?? path
        let sanitized = String(resolved.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "_" })
        trackedFrameKeys.insert("autoweb.root.\(sanitized).windowFrame")
    }

    func cli(root: String? = nil, extraEnv: [String: String] = [:]) -> SelftestCLI {
        let root = root ?? self.root
        registerRoot(root)
        return SelftestCLI(appPath: appPath, root: root, extraEnv: extraEnv)
    }

    /// Opens the full app in the background, as the CLI would, with its stderr kept for the shutdown line. Reports
    /// `checkName` and returns the main PID once the socket is up and the ASN is known.
    @discardableResult
    func launchProductApp(root: String? = nil, logPath: String? = nil, extraEnv: [String: String] = [:],
                          extraArgs: [String] = [], checkName: String) -> pid_t? {
        let root = root ?? self.root
        let log = logPath ?? defaultLog
        registerRoot(root)
        lastLogPath = log
        var args = ["-g", "-n", "--env", "AUTOWEB_ROOT=\(root)"]
        for (key, value) in extraEnv.sorted(by: { $0.key < $1.key }) {
            args += ["--env", "\(key)=\(value)"]
        }
        args += ["--stderr", log, appPath]
        if !extraArgs.isEmpty {
            args += ["--args"] + extraArgs
        }
        let opened = runProcess("/usr/bin/open", args)
        guard opened.status == 0 else {
            asns.append(nil)
            fail(checkName, "open exited \(opened.status): \(opened.stderr)")
            return nil
        }
        let socketReady = waitUntil(timeout: 15) { FileManager.default.fileExists(atPath: "\(root)/autoweb.sock") }
        let pid = learnASN()
        guard socketReady, let pid else {
            fail(checkName, "socket ready \(socketReady), PID \(pid.map(String.init) ?? "none"): \(readFileText(log))")
            return nil
        }
        pass(checkName)
        return pid
    }

    /// The running app's PID, once its ASN is known. LaunchServices forgets an app's ASN once it exits, so it is
    /// learned while the app runs, including for an app the CLI launched itself.
    @discardableResult
    func learnASN(timeout: TimeInterval = 5) -> pid_t? {
        var found: (pid: pid_t, asn: String)?
        waitUntil(timeout: timeout, pollInterval: 0.05) {
            guard let pid = matchingPIDs(pattern: exePattern).first, let asn = runningASN(pid: pid) else { return false }
            found = (pid, asn)
            return true
        }
        asns.append(found?.asn)
        return found?.pid
    }

    /// Launches the plain spike window (TestControl) with its own CDP port. startURL is the main browser's first page.
    /// The caller reads launchError.
    func launchSpikeApp(root: String? = nil, logName: String = "stderr.log", startURL: String?,
                        extraEnv: [String: String] = [:], extraArgs: [String] = []) -> AppInstance {
        let root = root ?? self.root
        registerRoot(root)
        var env = extraEnv
        if let startURL {
            env["AUTOWEB_TEST_START_URL"] = startURL
        }
        let app = AppInstance(appPath: appPath, bundleID: appID, root: root, logName: logName, extraEnv: env,
                              extraArgs: extraArgs)
        spikeInstances.append(app)
        app.launch()
        asns.append(app.asn)
        return app
    }

    func sample(_ stage: String, checkSecureInput: Bool = true) {
        let pids = Set(matchingPIDs(pattern: appPath))
        tracker.sample(stage: stage, appPIDs: pids)
        guard checkSecureInput else { return }
        let holders = secureInputPIDs().intersection(pids)
        if !holders.isEmpty {
            secureInputLeaks.append("\(stage): \(holders.sorted())")
        }
    }

    /// `quit` through the CLI. nil once it answered, every process is gone and the log of the last product launch
    /// ends with the shutdown line.
    func quitAndWait(cli: SelftestCLI, timeout: TimeInterval = 15) -> String? {
        let res = cli.run("quit")
        let gone = waitUntil(timeout: timeout) { matchingPIDs(pattern: appPath).isEmpty }
        guard res.status == 0, res.stdout.contains("Autoweb is quitting") else {
            return "quit: \(res.status) \(res.stdout) \(res.stderr)"
        }
        guard gone else {
            return "Autoweb processes still running \(Int(timeout)) s after quit: \(matchingPIDs(pattern: appPath))"
        }
        return lastLogPath.flatMap(shutdownLogProblem)
    }

    /// Reports `<prefix>quit-clean` and `<prefix>no-lingering-processes`.
    func quitClean(cli: SelftestCLI, timeout: TimeInterval = 15, prefix: String) {
        check("\(prefix)quit-clean", quitAndWait(cli: cli, timeout: timeout))
        check("\(prefix)no-lingering-processes", lingeringProblem())
    }

    func lingeringProblem() -> String? {
        let left = matchingPIDs(pattern: appPath)
        return left.isEmpty ? nil : "still running: \(left)"
    }

    /// Reports window-never-raised, the Secure Event Input samples, and never-frontmost. Secure Event Input that some
    /// sample caught fails the suite even when it names no check of its own.
    func finish(secureInputCheck: String? = nil) {
        reportWindowNeverRaised(tracker)
        let leaks = secureInputLeaks.isEmpty ? nil : "Autoweb held Secure Event Input: \(secureInputLeaks.joined(separator: "; "))"
        if let secureInputCheck {
            check(secureInputCheck, leaks)
        } else if let leaks {
            fail("\(name)-no-secure-input", leaks)
        }
        reportNeverFrontmost(sampler: sampler, appID: appID, asns: asns)
    }

    /// Kills whatever still runs from the test app, deletes the window frame of every root, and removes tempBase.
    func cleanup() {
        _ = sampler.stop()
        let left = matchingPIDs(pattern: appPath)
        for pid in left {
            kill(pid, SIGKILL)
        }
        // The folder goes only after the processes that write into it.
        waitUntil(timeout: 3, pollInterval: 0.05) { matchingPIDs(pattern: appPath).isEmpty }
        for key in trackedFrameKeys.sorted() {
            _ = runProcess("/usr/bin/defaults", ["delete", appID, key])
        }
        removeTempDir(tempBase)
    }
}

// MARK: - Playwright

/// Node and cdp-check.mjs from AUTOWEB_SELFTEST_NODE and AUTOWEB_SELFTEST_PW_SCRIPT, which scripts/selftest.sh sets
/// for every suite that needs Playwright. Reports a failure and returns nil when either is missing.
func playwrightTools() -> (node: String, script: String)? {
    let environment = ProcessInfo.processInfo.environment
    guard let node = environment["AUTOWEB_SELFTEST_NODE"], !node.isEmpty,
          let script = environment["AUTOWEB_SELFTEST_PW_SCRIPT"], !script.isEmpty else {
        fail("playwright-env", "AUTOWEB_SELFTEST_NODE and AUTOWEB_SELFTEST_PW_SCRIPT must be set (scripts/selftest.sh sets them)")
        return nil
    }
    return (node, script)
}

struct PlaywrightRun {
    let status: Int32
    let json: [String: Any]?
    let stdout: String
    let stderr: String

    /// A step's result when it reported ok.
    func step(_ name: String) -> [String: Any]? {
        guard let entry = (json?["steps"] as? [String: Any])?[name] as? [String: Any], entry["ok"] as? Bool == true else {
            return nil
        }
        return entry
    }

    /// Why a step failed.
    func why(_ name: String) -> String {
        ((json?["steps"] as? [String: Any])?[name] as? [String: Any])?["error"] as? String
            ?? json?["error"] as? String
            ?? "no result (exit \(status), stdout \(stdout.prefix(200)), stderr \(stderr.prefix(300)))"
    }

    func logStderr(_ label: String) {
        for line in stderr.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) })
            where !line.isEmpty && line != "PAUSED" {
            print("NOTE playwright(\(label)) stderr: \(line)")
        }
    }
}

// Runs cdp-check.mjs with a JSON config. With onPause, the config should name pauseAfter: the script prints "PAUSED"
// on stderr and waits for stdin to close, and onPause runs while Playwright is still connected.
func runPlaywright(node: String, script: String, config: [String: Any], onPause: (() -> Void)? = nil) -> PlaywrightRun {
    guard let data = try? JSONSerialization.data(withJSONObject: config) else {
        return PlaywrightRun(status: -1, json: nil, stdout: "", stderr: "cannot encode config \(config)")
    }
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: node)
    proc.arguments = [script, String(decoding: data, as: UTF8.self)]
    let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
    proc.standardInput = inPipe
    proc.standardOutput = outPipe
    proc.standardError = errPipe
    do {
        try proc.run()
    } catch {
        return PlaywrightRun(status: -1, json: nil, stdout: "", stderr: "failed to run \(node): \(error)")
    }
    if onPause == nil {
        try? inPipe.fileHandleForWriting.close()
    }

    // stderr is read as it comes, to see PAUSED while the script waits; at its end the pause is released anyway so a
    // script that died early does not hold the suite for the full wait.
    let errLock = NSLock()
    var errText = ""
    let paused = DispatchSemaphore(value: 0)
    let errDone = DispatchGroup()
    errDone.enter()
    DispatchQueue.global().async {
        var signaled = false
        while case let chunk = errPipe.fileHandleForReading.availableData, !chunk.isEmpty {
            let sawPause = errLock.withLock {
                errText += String(decoding: chunk, as: UTF8.self)
                return errText.contains("PAUSED\n")
            }
            if sawPause, !signaled {
                signaled = true
                paused.signal()
            }
        }
        if !signaled {
            paused.signal()
        }
        errDone.leave()
    }
    if let onPause {
        _ = paused.wait(timeout: .now() + 15.0)
        onPause()
        try? inPipe.fileHandleForWriting.close()
    }

    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    errDone.wait()
    proc.waitUntilExit()
    let json = (try? JSONSerialization.jsonObject(with: outData)) as? [String: Any]
    return PlaywrightRun(status: proc.terminationStatus, json: json, stdout: String(decoding: outData, as: UTF8.self),
                         stderr: errLock.withLock { errText })
}

// MARK: - Check reporting

var passedCount = 0
var failedCount = 0

func pass(_ name: String) {
    passedCount += 1
    print("PASS \(name)")
}

func fail(_ name: String, _ reason: String) {
    failedCount += 1
    print("FAIL \(name): \(reason)")
}

func check(_ name: String, _ failure: String?) {
    if let failure {
        fail(name, failure)
    } else {
        pass(name)
    }
}

func reportWindowNeverRaised(_ tracker: WindowTracker) {
    if tracker.sampleCount == 0 {
        fail("window-never-raised", "no window samples collected")
    } else {
        check("window-never-raised", tracker.violations.isEmpty ? nil : tracker.violations.joined(separator: "; "))
    }
}

// The sampler runs every 50 ms from before launch through quit; asns are the app's ASNs learned while it ran.
func reportNeverFrontmost(sampler: FrontmostSampler, appID: String, asns: [String?]) {
    let recorded = sampler.stop()
    let known = Set(asns.compactMap { $0 })
    // Only our own instances' ASNs count: a demo copy of the test app has the same bundle ID.
    let becameFront = recorded.contains { asn in normalizedASN(asn).map(known.contains) == true }
    if recorded.isEmpty {
        fail("never-frontmost", "lsappinfo front sampler collected no ASNs")
    } else if known.isEmpty || asns.contains(where: { $0 == nil }) {
        fail("never-frontmost", "could not learn the ASN of \(appID) while it ran")
    } else if becameFront {
        fail("never-frontmost", "\(appID) became the frontmost app during the run")
    } else {
        pass("never-frontmost")
    }
}

// KEEP=1 keeps each suite's AUTOWEB_ROOT (logs, cef.log, profiles) for a look after the run.
func removeTempDir(_ path: String) {
    if ProcessInfo.processInfo.environment["KEEP"] == "1" {
        print("NOTE kept \(path)")
    } else {
        try? FileManager.default.removeItem(atPath: path)
    }
}
