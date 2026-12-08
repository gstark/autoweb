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

func runningASN(bundleID: String) -> String? {
    normalizedASN(runProcess("/usr/bin/lsappinfo", ["find", "bundleid=\(bundleID)"]).stdout)
}

func bundleID(forASN asn: String) -> String? {
    let out = runProcess("/usr/bin/lsappinfo", ["info", "-only", "bundleid", asn]).stdout
    guard let regex = try? NSRegularExpression(pattern: #"bundleID="([^"]*)""#, options: [.caseInsensitive]),
          let match = regex.firstMatch(in: out, range: NSRange(out.startIndex..., in: out)),
          let range = Range(match.range(at: 1), in: out) else {
        return nil
    }
    return String(out[range])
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

func waitForCDPPageWebSocket(port: Int, timeout: TimeInterval) -> URL? {
    let listURL = URL(string: "http://127.0.0.1:\(port)/json/list")!
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 1.0
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }

    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        let sem = DispatchSemaphore(value: 0)
        var fetched: Data?
        let task = session.dataTask(with: listURL) { data, response, _ in
            if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                fetched = data
            }
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 1.5)

        if let data = fetched,
           let targets = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            for target in targets {
                if (target["type"] as? String) == "page",
                   let ws = target["webSocketDebuggerUrl"] as? String,
                   let url = URL(string: ws) {
                    return url
                }
            }
        }
        usleep(150_000)
    }
    return nil
}

// MARK: - Check Reporting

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

// MARK: - Main

guard CommandLine.arguments.count == 3 else {
    fputs("usage: swift selftest.swift <app path> <test page path>\n", stderr)
    exit(2)
}

let appPath = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL.path
let testPagePath = URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL.path
let testPageURL = URL(fileURLWithPath: testPagePath).absoluteString

let bundleID = appBundleID(appPath: appPath)
let cdpPort = pickFreePort()
let tempBase = "/tmp/aw-selftest-\(getpid())"
let rootPath = "\(tempBase)/root"
let stderrLogPath = "\(rootPath)/stderr.log"

try FileManager.default.createDirectory(atPath: rootPath, withIntermediateDirectories: true)

func cleanup() {
    let remaining = matchingPIDs(pattern: appPath)
    for pid in remaining {
        kill(pid, SIGKILL)
    }
    if !remaining.isEmpty {
        usleep(200_000)
    }
    try? FileManager.default.removeItem(atPath: tempBase)
}

// With the screen locked, loginwindow stays frontmost and holds Secure Event Input, so the focus, window-order and
// secure-input checks would pass whatever the app does. The other checks still run and report.
let session = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
if (session["CGSSessionScreenIsLocked"] as? Bool) == true {
    fail("screen-unlocked", "the screen is locked; focus, window and secure-input results are not valid")
} else {
    pass("screen-unlocked")
}

let initialFront = frontmostASN()
let sampler = FrontmostSampler()
sampler.record(initialFront)
let windowTracker = WindowTracker()

// Start sampling before launch so even a brief activation at startup is caught.
sampler.start()

let launchRes = runProcess("/usr/bin/open", [
    "-g", "-n",
    "--env", "AUTOWEB_ROOT=\(rootPath)",
    "--env", "AUTOWEB_TEST_CDP_PORT=\(cdpPort)",
    "--stderr", stderrLogPath,
    appPath
])
if launchRes.status != 0 {
    _ = sampler.stop()
    cleanup()
    fail("launch", "open exited \(launchRes.status): \(launchRes.stderr)")
    exit(1)
}

// Wait briefly for main process to exist.
let mainExePattern = "\(appPath)/Contents/MacOS/Autoweb"
var mainPID: pid_t?
let pidDeadline = Date().addingTimeInterval(5.0)
while Date() < pidDeadline {
    if let pid = matchingPIDs(pattern: mainExePattern).first {
        mainPID = pid
        break
    }
    usleep(50_000)
}

// LaunchServices forgets an app's ASN once it exits, so the ASN must be learned while the app runs; resolving the
// sampled ASNs only at the end would never match Autoweb.
var appASN: String?
let asnDeadline = Date().addingTimeInterval(5.0)
while appASN == nil, Date() < asnDeadline {
    appASN = runningASN(bundleID: bundleID)
    if appASN == nil { usleep(50_000) }
}

func currentAppPIDs() -> Set<pid_t> {
    Set(matchingPIDs(pattern: appPath))
}

var cdp: CDPClient?

// 1. CDP reachable
if let wsURL = waitForCDPPageWebSocket(port: cdpPort, timeout: 10.0) {
    let client = CDPClient(wsURL: wsURL)
    do {
        _ = try client.evaluate("1 + 1")
        cdp = client
        pass("cdp-reachable")
    } catch {
        client.close()
        fail("cdp-reachable", "WebSocket evaluate failed: \(error)")
    }
} else {
    fail("cdp-reachable", "no page target at http://127.0.0.1:\(cdpPort)/json/list within 10s")
}

windowTracker.sample(stage: "after-launch", appPIDs: currentAppPIDs())

if let cdp {
    // 2. Navigation without focus change
    var navigated = false
    do {
        _ = try cdp.call("Page.navigate", params: ["url": testPageURL])
        let navDeadline = Date().addingTimeInterval(10.0)
        while Date() < navDeadline {
            if let ready = try cdp.evaluate("location.protocol === 'file:' && document.readyState === 'complete' && !!document.getElementById('hover')") as? Bool,
               ready {
                navigated = true
                break
            }
            usleep(100_000)
        }
        if navigated {
            pass("navigation")
        } else {
            let href = (try? cdp.evaluate("location.href") as? String) ?? "unknown"
            fail("navigation", "test page did not reach readyState=complete (href=\(href))")
        }
    } catch {
        fail("navigation", "\(error)")
    }

    windowTracker.sample(stage: "after-navigation", appPIDs: currentAppPIDs())

    // 3. Trusted mouse move / hover / click
    if navigated {
        do {
            let hoverCenter = try cdp.elementCenter("#hover")
            let startX = 5.0
            let startY = 5.0
            let steps = 6
            for i in 0...steps {
                let t = Double(i) / Double(steps)
                try cdp.dispatchMouseMove(
                    x: startX + (hoverCenter.x - startX) * t,
                    y: startY + (hoverCenter.y - startY) * t
                )
                usleep(20_000)
            }

            let buttonCenter = try cdp.elementCenter("#button")
            try cdp.dispatchClick(x: buttonCenter.x, y: buttonCenter.y)

            let checkJS = """
            (() => {
              const ev = window.events;
              const trusted = (id, type) => ev.some(e => e.target === id && e.type === type && e.isTrusted === true);
              return {
                mouseover: trusted('hover', 'mouseover'),
                mouseenter: trusted('hover', 'mouseenter'),
                mousemove: trusted('hover', 'mousemove'),
                hoverText: document.getElementById('hover').textContent,
                click: trusted('button', 'click'),
                buttonText: document.getElementById('button').textContent
              };
            })()
            """
            guard let res = try cdp.evaluate(checkJS) as? [String: Any] else {
                throw CDPError.protocolError("unexpected hover/click eval result")
            }
            let ok = (res["mouseover"] as? Bool) == true
                && (res["mouseenter"] as? Bool) == true
                && (res["mousemove"] as? Bool) == true
                && (res["hoverText"] as? String) == "hovered"
                && (res["click"] as? Bool) == true
                && (res["buttonText"] as? String) == "clicked"
            if ok {
                pass("mouse-hover-click")
            } else {
                fail("mouse-hover-click", "unexpected state: \(res)")
            }
        } catch {
            fail("mouse-hover-click", "\(error)")
        }

        windowTracker.sample(stage: "after-hover-click", appPIDs: currentAppPIDs())

        // 4. Typing in a text field
        do {
            let textCenter = try cdp.elementCenter("#text")
            try cdp.dispatchClick(x: textCenter.x, y: textCenter.y)
            try cdp.typeText("hello")

            let checkJS = """
            (() => {
              const ev = window.events;
              const keydowns = ev.filter(e => e.target === 'text' && e.type === 'keydown');
              const inputs = ev.filter(e => e.target === 'text' && e.type === 'input');
              return {
                value: document.getElementById('text').value,
                keydownCount: keydowns.length,
                allKeydownsTrusted: keydowns.length > 0 && keydowns.every(e => e.isTrusted === true),
                inputCount: inputs.length
              };
            })()
            """
            guard let res = try cdp.evaluate(checkJS) as? [String: Any] else {
                throw CDPError.protocolError("unexpected text eval result")
            }
            let ok = (res["value"] as? String) == "hello"
                && (res["keydownCount"] as? Int ?? 0) >= 5
                && (res["allKeydownsTrusted"] as? Bool) == true
                && (res["inputCount"] as? Int ?? 0) >= 5
            if ok {
                pass("text-input")
            } else {
                fail("text-input", "unexpected state: \(res)")
            }
        } catch {
            fail("text-input", "\(error)")
        }

        windowTracker.sample(stage: "after-text-input", appPIDs: currentAppPIDs())

        // 5. Password field with no Secure Event Input
        do {
            let pwCenter = try cdp.elementCenter("#password")
            try cdp.dispatchClick(x: pwCenter.x, y: pwCenter.y)

            let appPIDsBefore = currentAppPIDs()
            let secDuringFocus = secureInputPIDs()

            try cdp.typeText("secret")

            let appPIDsAfter = currentAppPIDs()
            let secAfterType = secureInputPIDs()
            let allAppPIDs = appPIDsBefore.union(appPIDsAfter)
            let allSecPIDs = secDuringFocus.union(secAfterType)

            let autowebSecPIDs = allSecPIDs.intersection(allAppPIDs)
            let otherSecPIDs = allSecPIDs.subtracting(allAppPIDs)
            if !otherSecPIDs.isEmpty {
                let sorted = otherSecPIDs.sorted().map(String.init).joined(separator: ",")
                print("NOTE other process holds Secure Event Input (ignored): PID \(sorted)")
            }

            let checkJS = """
            (() => {
              const ev = window.events;
              const keydowns = ev.filter(e => e.target === 'password' && e.type === 'keydown');
              const inputs = ev.filter(e => e.target === 'password' && e.type === 'input');
              return {
                value: document.getElementById('password').value,
                focused: document.activeElement && document.activeElement.id === 'password',
                keydownCount: keydowns.length,
                allKeydownsTrusted: keydowns.length > 0 && keydowns.every(e => e.isTrusted === true),
                inputCount: inputs.length
              };
            })()
            """
            guard let res = try cdp.evaluate(checkJS) as? [String: Any] else {
                throw CDPError.protocolError("unexpected password eval result")
            }
            let inputOK = (res["value"] as? String) == "secret"
                && (res["keydownCount"] as? Int ?? 0) >= 6
                && (res["allKeydownsTrusted"] as? Bool) == true
                && (res["inputCount"] as? Int ?? 0) >= 6
            if !autowebSecPIDs.isEmpty {
                fail("password-no-secure-input", "Autoweb enabled Secure Event Input (PIDs: \(autowebSecPIDs.sorted()))")
            } else if !inputOK {
                fail("password-no-secure-input", "unexpected password input state: \(res)")
            } else {
                pass("password-no-secure-input")
            }
        } catch {
            fail("password-no-secure-input", "\(error)")
        }

        windowTracker.sample(stage: "after-password-input", appPIDs: currentAppPIDs())

        // 6. JS dialogs suppressed
        do {
            for sel in ["#alert", "#confirm", "#prompt"] {
                let center = try cdp.elementCenter(sel)
                try cdp.dispatchClick(x: center.x, y: center.y, timeout: 4.0)
            }

            let checkJS = """
            (() => ({
              hasAlert: 'alert' in window.dialogResults,
              alertIsUndefined: window.dialogResults.alert === undefined,
              confirmVal: window.dialogResults.confirm,
              hasPrompt: 'prompt' in window.dialogResults,
              promptIsNull: window.dialogResults.prompt === null
            }))()
            """
            guard let res = try cdp.evaluate(checkJS, timeout: 4.0) as? [String: Any] else {
                throw CDPError.protocolError("unexpected dialogResults eval result")
            }

            // Wait briefly for stderr lines to flush.
            let logDeadline = Date().addingTimeInterval(2.0)
            var stderrText = ""
            while Date() < logDeadline {
                stderrText = readFileText(stderrLogPath)
                if stderrText.contains("autoweb: js-dialog type=alert message=a")
                    && stderrText.contains("autoweb: js-dialog type=confirm message=c")
                    && stderrText.contains("autoweb: js-dialog type=prompt message=p") {
                    break
                }
                usleep(50_000)
            }

            let resultsOK = (res["hasAlert"] as? Bool) == true
                && (res["alertIsUndefined"] as? Bool) == true
                && (res["confirmVal"] as? Bool) == false
                && (res["hasPrompt"] as? Bool) == true
                && (res["promptIsNull"] as? Bool) == true
            let logsOK = stderrText.contains("autoweb: js-dialog type=alert message=a")
                && stderrText.contains("autoweb: js-dialog type=confirm message=c")
                && stderrText.contains("autoweb: js-dialog type=prompt message=p")
            if resultsOK && logsOK {
                pass("js-dialogs-suppressed")
            } else {
                fail("js-dialogs-suppressed", "resultsOK=\(resultsOK) (\(res)), logsOK=\(logsOK)")
            }
        } catch {
            fail("js-dialogs-suppressed", "\(error)")
        }

        windowTracker.sample(stage: "after-js-dialogs", appPIDs: currentAppPIDs())

        // 7. File chooser suppressed
        do {
            let fileCenter = try cdp.elementCenter("#file")
            try cdp.dispatchClick(x: fileCenter.x, y: fileCenter.y, timeout: 4.0)

            let logDeadline = Date().addingTimeInterval(3.0)
            var foundLog = false
            while Date() < logDeadline {
                if readFileText(stderrLogPath).contains("autoweb: file-dialog") {
                    foundLog = true
                    break
                }
                usleep(50_000)
            }
            // Brief settle before sampling windows so a stray native panel would be caught if one opened.
            usleep(200_000)
            windowTracker.sample(stage: "after-file-chooser", appPIDs: currentAppPIDs())

            if foundLog {
                pass("file-chooser-suppressed")
            } else {
                fail("file-chooser-suppressed", "stderr log missing 'autoweb: file-dialog'")
            }
        } catch {
            windowTracker.sample(stage: "after-file-chooser-error", appPIDs: currentAppPIDs())
            fail("file-chooser-suppressed", "\(error)")
        }
    } else {
        fail("mouse-hover-click", "skipped because navigation failed")
        fail("text-input", "skipped because navigation failed")
        fail("password-no-secure-input", "skipped because navigation failed")
        fail("js-dialogs-suppressed", "skipped because navigation failed")
        fail("file-chooser-suppressed", "skipped because navigation failed")
    }

    cdp.close()
} else {
    fail("navigation", "skipped because CDP was unreachable")
    fail("mouse-hover-click", "skipped because CDP was unreachable")
    fail("text-input", "skipped because CDP was unreachable")
    fail("password-no-secure-input", "skipped because CDP was unreachable")
    fail("js-dialogs-suppressed", "skipped because CDP was unreachable")
    fail("file-chooser-suppressed", "skipped because CDP was unreachable")
}

// 8. Window never raised (and always 1 layer-0 window, no sheets/dialogs)
if windowTracker.sampleCount == 0 {
    fail("window-never-raised", "no window samples collected")
} else if windowTracker.violations.isEmpty {
    pass("window-never-raised")
} else {
    fail("window-never-raised", windowTracker.violations.joined(separator: "; "))
}

// 9. Graceful quit through SIGTERM -> terminate: -> CefShutdown
if let pid = mainPID ?? matchingPIDs(pattern: mainExePattern).first {
    kill(pid, SIGTERM)
    let exitDeadline = Date().addingTimeInterval(10.0)
    var allExited = false
    while Date() < exitDeadline {
        if matchingPIDs(pattern: appPath).isEmpty {
            allExited = true
            break
        }
        usleep(100_000)
    }
    let stderrLines = readFileText(stderrLogPath)
        .split(whereSeparator: \.isNewline)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
    let lastLine = stderrLines.last ?? ""
    if !allExited {
        fail("graceful-quit", "Autoweb processes still running after 10s (PIDs: \(matchingPIDs(pattern: appPath)))")
    } else if lastLine != "autoweb: shutdown" {
        fail("graceful-quit", "stderr did not end with 'autoweb: shutdown' (last line: '\(lastLine)')")
    } else {
        pass("graceful-quit")
    }
} else {
    fail("graceful-quit", "main Autoweb PID not found")
}

// 10. Never frontmost app (50 ms sampler from before launch through quit)
let recordedASNs = sampler.stop()
let becameFront = recordedASNs.contains { asn in
    normalizedASN(asn) == appASN || bundleID(forASN: asn) == bundleID
}
if recordedASNs.isEmpty {
    fail("never-frontmost", "lsappinfo front sampler collected no ASNs")
} else if appASN == nil {
    fail("never-frontmost", "could not learn the ASN of \(bundleID) while it ran")
} else if !becameFront {
    pass("never-frontmost")
} else {
    fail("never-frontmost", "\(bundleID) became the frontmost app during the run")
}

cleanup()

print("SUMMARY: \(passedCount) passed, \(failedCount) failed")
exit(failedCount == 0 ? 0 : 1)
