import CoreGraphics
import Darwin
import Foundation

// Background input on one browser: navigation, trusted mouse and keyboard input, no Secure Event Input, suppressed
// dialogs and file choosers, and a graceful quit, all without raising the window or activating the app.
func runFocusSuite(appPath: String, appID: String, testPagePath: String) {
    print("== focus")
    let testPageURL = URL(fileURLWithPath: testPagePath).absoluteString
    let tempBase = "/tmp/aw-selftest-\(getpid())"
    let app = AppInstance(appPath: appPath, bundleID: appID, root: "\(tempBase)/root")
    let stderrLogPath = app.stderrPath
    defer {
        app.forceKill()
        removeTempDir(tempBase)
    }

    let sampler = FrontmostSampler()
    sampler.record(frontmostASN())
    let windowTracker = WindowTracker()
    // Start sampling before launch so even a brief activation at startup is caught.
    sampler.start()

    if let error = app.launch() {
        _ = sampler.stop()
        fail("launch", error)
        return
    }

    func currentAppPIDs() -> Set<pid_t> {
        app.pids()
    }

    var cdp: CDPClient?

    // 1. CDP reachable
    if let wsURL = waitForPageWebSocket(port: app.cdpPort, timeout: 10.0, matching: { $0.hasPrefix("https://example.com") }) {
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
        fail("cdp-reachable", "no example.com page target at http://127.0.0.1:\(app.cdpPort)/json/list within 10s")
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
    reportWindowNeverRaised(windowTracker)

    // 9. Graceful quit through SIGTERM -> terminate: -> CefShutdown
    check("graceful-quit", app.quit())

    // 10. Never frontmost app
    reportNeverFrontmost(sampler: sampler, appID: appID, asns: [app.asn])
}
