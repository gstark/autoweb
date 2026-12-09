import CoreGraphics
import Darwin
import Foundation

// Background input on one browser: navigation, trusted mouse and keyboard input, no Secure Event Input, suppressed
// dialogs and file choosers, and a graceful quit, all without raising the window or activating the app.
func runFocusSuite(_ args: SuiteArgs) {
    let ctx = SelftestContext(name: "focus", appPath: args.appPath, appID: args.appID)
    defer { ctx.cleanup() }
    let testPageURL = URL(fileURLWithPath: args.testPagePath).absoluteString

    let origin: TestHTTPServer
    do {
        origin = try makeOriginServer()
    } catch {
        fail("test-servers", "\(error)")
        return
    }
    defer { _ = origin.stop() }
    let startURL = "http://127.0.0.1:\(origin.port)/"

    let app = ctx.launchSpikeApp(startURL: startURL)
    if let error = app.launchError {
        fail("launch", error)
        return
    }

    var cdp: CDPClient?

    // 1. CDP reachable
    if let wsURL = waitForPageWebSocket(port: app.cdpPort, timeout: 10.0, matching: { $0 == startURL }) {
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
        fail("cdp-reachable", "no \(startURL) page target at http://127.0.0.1:\(app.cdpPort)/json/list within 10s")
    }

    ctx.sample("after-launch")

    if let cdp {
        // 2. Navigation without focus change
        var navigated = false
        do {
            _ = try cdp.call("Page.navigate", params: ["url": testPageURL])
            navigated = cdp.waitFor(
                "location.protocol === 'file:' && document.readyState === 'complete' && !!document.getElementById('hover')",
                timeout: 10.0)
            if navigated {
                pass("navigation")
            } else {
                let href = (try? cdp.evaluate("location.href") as? String) ?? "unknown"
                fail("navigation", "test page did not reach readyState=complete (href=\(href))")
            }
        } catch {
            fail("navigation", "\(error)")
        }

        ctx.sample("after-navigation")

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
                    // Paces the steps like a moving pointer, so the page sees mousemove before mouseover.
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

            ctx.sample("after-hover-click")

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

            ctx.sample("after-text-input")

            // 5. Password field with no Secure Event Input
            do {
                let pwCenter = try cdp.elementCenter("#password")
                try cdp.dispatchClick(x: pwCenter.x, y: pwCenter.y)

                let appPIDsBefore = app.pids()
                let secDuringFocus = secureInputPIDs()

                try cdp.typeText("secret")

                let appPIDsAfter = app.pids()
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

            ctx.sample("after-password-input")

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

                let dialogLines = ["alert message=a", "confirm message=c", "prompt message=p"].map { "autoweb: js-dialog type=\($0)" }
                let logsOK = app.waitForLog(timeout: 2.0) { text in dialogLines.allSatisfy(text.contains) } != nil

                let resultsOK = (res["hasAlert"] as? Bool) == true
                    && (res["alertIsUndefined"] as? Bool) == true
                    && (res["confirmVal"] as? Bool) == false
                    && (res["hasPrompt"] as? Bool) == true
                    && (res["promptIsNull"] as? Bool) == true
                if resultsOK && logsOK {
                    pass("js-dialogs-suppressed")
                } else {
                    fail("js-dialogs-suppressed", "resultsOK=\(resultsOK) (\(res)), logsOK=\(logsOK)")
                }
            } catch {
                fail("js-dialogs-suppressed", "\(error)")
            }

            ctx.sample("after-js-dialogs")

            // 7. File chooser suppressed
            do {
                let fileCenter = try cdp.elementCenter("#file")
                try cdp.dispatchClick(x: fileCenter.x, y: fileCenter.y, timeout: 4.0)

                let foundLog = app.waitForLog(timeout: 3.0) { $0.contains("autoweb: file-dialog") } != nil
                // A negative check: a native Open panel, if one wrongly opened, needs a moment to reach the window list.
                usleep(200_000)
                ctx.sample("after-file-chooser")

                if foundLog {
                    pass("file-chooser-suppressed")
                } else {
                    fail("file-chooser-suppressed", "stderr log missing 'autoweb: file-dialog'")
                }
            } catch {
                ctx.sample("after-file-chooser-error")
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

    // 8. Graceful quit through SIGTERM -> terminate: -> CefShutdown
    check("graceful-quit", app.quit())

    // 9. Window never raised (always 1 layer-0 window, no sheets or dialogs), and never the frontmost app
    ctx.finish()
}
