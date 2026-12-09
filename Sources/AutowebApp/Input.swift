import AppKit
import AutowebCore
import Foundation

/// An element an action works on, as the page last reported it.
struct Located {
    let target: String
    let frame: FrameHandle?
    let ref: String
    var info: ElementInfo
    /// Where the element's frame starts in the top viewport, for a frame whose parent's scripts cannot reach it.
    var origin: CGPoint

    /// Where a click lands, in top viewport coordinates.
    var clickRect: CGRect { info.click.rect.offsetBy(dx: origin.x, dy: origin.y) }
    var center: CGPoint { CGPoint(x: clickRect.midX, y: clickRect.midY) }
}

struct ElementInfo: Decodable {
    struct Box: Decodable {
        let x, y, width, height: Double
        var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    }

    let tag: String
    let type: String
    let click: Box
    let visible: Bool
    let disabled: Bool
    let checked: Bool
    let draggable: Bool
}

/// Trusted input through CDP's Input domain: Chrome makes real input events (isTrusted) without the app taking focus,
/// raising its window or touching the first responder. At human pace unless --instant.
extension Browser {
    func input(_ request: Request) async throws -> Response {
        let (workspace, tab) = try currentTab(request)
        let session = try tab.loadedSession()
        let instant = request.options["instant"] != nil
        let force = request.options["force"] != nil
        let args = request.args
        try await prepareInput(tab)
        switch request.command {
        case "click":
            return try await act(request, tab, in: workspace) {
                let located = try await actionable(tab, args[0], request, enabled: !force)
                try await click(tab, located, request)
                return "clicked \(args[0])"
            }
        case "check", "uncheck":
            let want = request.command == "check"
            return try await act(request, tab, in: workspace) {
                let located = try await actionable(tab, args[0], request, enabled: false)
                guard ["checkbox", "radio"].contains(located.info.type) || located.info.tag != "input" else {
                    throw Failure("\(args[0]) is an input of type \(located.info.type), not a checkbox or radio button")
                }
                if located.info.checked == want { return "\(args[0]) was already \(want ? "checked" : "unchecked")" }
                if !want, located.info.type == "radio" {
                    throw Failure("\(args[0]) is a radio button, which unchecks only when another in its group is checked; check that one")
                }
                if located.info.disabled, !force {
                    throw Failure("\(args[0]) is disabled; wait for it with: autoweb wait \(args[0]) --enabled, or act anyway with --force")
                }
                try await click(tab, located, request)
                let now = try await inspect(tab, args[0]).info.checked
                guard now == want else { throw Failure("\(args[0]) is still \(now ? "checked" : "unchecked") after the click; the page undid it") }
                return "\(want ? "checked" : "unchecked") \(args[0])"
            }
        case "hover":
            return try await act(request, tab, in: workspace) {
                let located = try await actionable(tab, args[0], request, enabled: false)
                let point = try await aim(tab, located, request)
                try await movePointer(tab, to: point, size: located.clickRect.size, instant: instant)
                return "the pointer is over \(args[0])"
            }
        case "drag":
            return try await act(request, tab, in: workspace) { try await drag(tab, from: args[0], to: args[1], request) }
        case "fill":
            return try await act(request, tab, in: workspace) { try await fill(tab, args[0], args[1], request, in: workspace) }
        case "select":
            return try await act(request, tab, in: workspace) {
                let located = try await actionable(tab, args[0], request, enabled: !force)
                if !instant { try await movePointer(tab, to: try await aim(tab, located, request, checkCover: false), size: located.clickRect.size, instant: false) }
                let json = try await pageScript(tab, PageScripts.selectBody, ["target": located.ref, "values": Array(args.dropFirst())], in: located.frame)
                return "selected \(json) in \(args[0])"
            }
        case "type":
            return try await act(request, tab, in: workspace) {
                try await typeText(tab, args[0], instant: instant)
                if request.options["submit"] != nil { try await press(tab, "Enter", instant: instant) }
                return "typed \(args[0].count) character\(args[0].count == 1 ? "" : "s")"
            }
        case "press", "key press":
            return try await act(request, tab, in: workspace) {
                try await press(tab, args[0], instant: instant)
                return "pressed \(args[0])"
            }
        case "key down", "key up":
            return try await act(request, tab, in: workspace) {
                try await key(tab, args[0], down: request.command == "key down")
                return "\(request.command == "key down" ? "holding" : "released") \(args[0])"
            }
        case "scroll":
            return try await act(request, tab, in: workspace) {
                if args.count == 2 {
                    guard let dx = Double(args[0]), let dy = Double(args[1]) else { throw Failure("usage: autoweb scroll <target> | <dx> <dy>") }
                    try await wheel(tab, dx: dx, dy: dy, instant: instant)
                    return "scrolled by \(Self.number(dx)), \(Self.number(dy))"
                }
                let located = try await present(tab, args[0], request)
                let moved = try await pageScript(tab, PageScripts.revealBody, ["target": located.ref], in: located.frame) == "true"
                return moved ? "scrolled \(args[0]) into view" : "\(args[0]) was already in view"
            }
        case "highlight":
            let located = try await present(tab, args[0], request)
            _ = try await pageScript(tab, PageScripts.highlightBody, ["target": located.ref], in: located.frame)
            return Response(ok: true, sections: [.result("highlighted \(args[0]) for 2 s")] + (await context(tab, in: workspace)))
        case "mouse move", "mouse click":
            let point = try Self.point(args)
            return try await act(request, tab, in: workspace) {
                try await movePointer(tab, to: point, size: CGSize(width: 20, height: 20), instant: instant)
                guard request.command == "mouse click" else { return "the pointer is at \(Self.number(point.x)), \(Self.number(point.y))" }
                try await pressButton(tab, at: point, button: "left", instant: instant)
                return "clicked at \(Self.number(point.x)), \(Self.number(point.y))"
            }
        case "mouse down", "mouse up":
            let button = args.first?.lowercased() ?? "left"
            guard Self.buttonBits[button] != nil else { throw Failure("button is left, right or middle, not \(button)") }
            return try await act(request, tab, in: workspace) {
                try await mouseButton(tab, button, down: request.command == "mouse down", at: session.pointer ?? .zero, clickCount: 1)
                return "\(request.command == "mouse down" ? "holding" : "released") the \(button) button"
            }
        case "mouse wheel":
            let delta = try Self.point(args)
            return try await act(request, tab, in: workspace) {
                try await wheel(tab, dx: delta.x, dy: delta.y, instant: instant)
                return "scrolled the wheel by \(Self.number(delta.x)), \(Self.number(delta.y))"
            }
        default:
            throw Failure("command '\(request.command)' is not an input command")
        }
    }

    // MARK: Settling

    /// Runs an action, then reports what it changed: a load it started, and the snapshot lines that differ.
    func act(_ request: Request, _ tab: Tab, in workspace: Workspace, _ action: () async throws -> String) async throws -> Response {
        let session = try tab.loadedSession()
        let before = try? await snapshotTree(tab, target: nil, limit: PageScripts.maxSnapshotLines)
        tab.beginLoadWait()
        let result: String
        do {
            result = try await action()
        } catch is DialogOpened {
            workspace.lastAgentInputAt = Date()
            // The input went in; the dialog it opened stopped the page before Chrome said so.
            let what = ([request.command] + request.args.prefix(1)).joined(separator: " ")
            return await dialogResponse(tab, in: workspace, answer: [.result("\(what) opened a JavaScript dialog")])
        }
        workspace.lastAgentInputAt = Date()
        let instant = request.options["instant"] != nil
        let outcome = await tab.waitForNavigation(startWithin: .milliseconds(instant ? 150 : 300), timeout: .seconds(loadSeconds(request)))
        var answer = [Section.result(result)]
        if outcome == .dialog || session.dialog != nil { return await dialogResponse(tab, in: workspace, answer: answer) }
        // A page reacting to input (a menu opening, a list filtering) usually does so within a frame or two.
        try? await Task.sleep(for: .milliseconds(instant ? 60 : 150))
        if !tab.isClosed, let after = try? await snapshotTree(tab, target: nil, limit: PageScripts.maxSnapshotLines) {
            if let before, before.doc == after.doc, let changes = Snapshot.changesSection(before: before.tree, after: after.tree) {
                answer.append(changes)
            }
            session.snapshots[""] = after
        }
        if session.dialog != nil { return await dialogResponse(tab, in: workspace, answer: answer) }
        return await loadResponse(outcome, tab, in: workspace, request, answer: answer)
    }

    // MARK: Targets

    /// Focus emulation makes the page act focused (focus events, :focus, document.hasFocus()) while the app stays in
    /// the background, so typing reaches the focused field without the window ever becoming key.
    func prepareInput(_ tab: Tab) async throws {
        let session = try tab.loadedSession()
        guard !session.cdp.inputReady else { return }
        try await session.cdp.start()
        _ = try? await session.cdp.send("Emulation.setFocusEmulationEnabled", ["enabled": true])
        session.cdp.inputReady = true
    }

    /// Runs one of PageScripts' input bodies in a frame and returns its JSON. A thrown Error's message comes back as
    /// the failure, without the "Error: " the page puts in front.
    func pageScript(_ tab: Tab, _ body: String, _ args: [String: Any], in frame: FrameHandle?) async throws -> String {
        let session = try tab.loadedSession()
        do {
            return try await run(tab, PageScripts.call(body, args, refSeed: session.refSeed), in: frame, ref: args["target"] as? String)
        } catch let failure as Failure where failure.description.hasPrefix("Error: ") {
            throw Failure(String(failure.description.dropFirst(7)))
        }
    }

    func inspect(_ tab: Tab, _ target: String) async throws -> Located {
        let (frame, ref) = try await locate(tab, target)
        let json = try await pageScript(tab, PageScripts.inspectBody, ["target": ref], in: frame)
        let info = try JSONDecoder().decode(ElementInfo.self, from: Data(json.utf8))
        return Located(target: target, frame: frame, ref: ref, info: info, origin: await frameOrigin(tab, frame))
    }

    /// Where a frame the page's scripts cannot reach starts in the top viewport: its iframe element's content box.
    /// Only one level deep; a cross-origin frame inside another counts from its parent frame.
    func frameOrigin(_ tab: Tab, _ frame: FrameHandle?) async -> CGPoint {
        guard let frame, let session = tab.session else { return .zero }
        func owner() async throws -> JSONObject {
            try await session.cdp.send("DOM.getFrameOwner", ["frameId": frame.frameID], timeout: .seconds(5))
        }
        var reply = try? await owner()
        if reply == nil {
            _ = try? await session.cdp.send("DOM.enable", timeout: .seconds(5))
            reply = try? await owner()
        }
        guard let node = reply?["backendNodeId"] as? Int,
              let model = try? await session.cdp.send("DOM.getBoxModel", ["backendNodeId": node], timeout: .seconds(5))["model"] as? JSONObject,
              let content = model["content"] as? [Double], content.count >= 2 else { return .zero }
        return CGPoint(x: content[0], y: content[1])
    }

    /// How long an action waits for its target: --timeout when given, else 5 s.
    func actionSeconds(_ request: Request) -> Double {
        request.timeout.map { Double(max(1, $0 - 1)) } ?? 5
    }

    /// Waits, as Playwright's actions do, for the target to be there, shown and (when `enabled`) enabled, then
    /// scrolls it into view. A selector that can never match (a bad one, a ref from an older page, several matches)
    /// fails at once.
    func actionable(_ tab: Tab, _ target: String, _ request: Request, enabled: Bool) async throws -> Located {
        let deadline = Date().addingTimeInterval(actionSeconds(request))
        var why = ""
        while true {
            do {
                var located = try await inspect(tab, target)
                if located.info.visible && (!enabled || !located.info.disabled) {
                    // Any part outside the view: a click aimed at its middle could land off the page.
                    if try await pageScript(tab, PageScripts.revealBody, ["target": located.ref], in: located.frame) == "true" {
                        located = try await inspect(tab, target)
                    }
                    if located.clickRect.width < 1 || located.clickRect.height < 1 {
                        why = "\(target) has no size on the page"
                    } else {
                        return located
                    }
                } else {
                    why = located.info.visible
                        ? "\(target) is disabled; wait for it with: autoweb wait \(target) --enabled, or act anyway with --force"
                        : "\(target) is on the page but hidden"
                }
            } catch let failure as Failure where Self.mayAppear(failure) {
                why = failure.description
            }
            guard Date() < deadline else { throw Failure("\(why) (waited \(Self.number(actionSeconds(request))) s)") }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// The target, waited for only until it exists; for scroll and highlight, which need no click.
    func present(_ tab: Tab, _ target: String, _ request: Request) async throws -> Located {
        let deadline = Date().addingTimeInterval(actionSeconds(request))
        while true {
            do {
                return try await inspect(tab, target)
            } catch let failure as Failure where Self.mayAppear(failure) {
                guard Date() < deadline else { throw failure }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// A miss that waiting can fix: nothing matches yet, or the frame was mid-navigation.
    static func mayAppear(_ failure: Failure) -> Bool {
        let text = failure.description
        return text.hasPrefix("no element") || text.hasPrefix("no visible element") || text == "the frame is gone"
    }

    /// Where on the target a click lands: scattered around its middle like a person's, or its center with
    /// --instant. Unless --force, it must be the target that gets it: another element over the spot (a cookie
    /// banner, a modal's backdrop) fails the action after 1 s, naming that element.
    func aim(_ tab: Tab, _ located: Located, _ request: Request, checkCover: Bool = true) async throws -> CGPoint {
        let session = try tab.loadedSession()
        let instant = request.options["instant"] != nil
        var located = located
        func spot() -> CGPoint { instant ? located.center : session.motion.aim(center: located.center, size: located.clickRect.size) }
        var point = spot()
        guard checkCover, request.options["force"] == nil else { return point }
        let deadline = Date().addingTimeInterval(1)
        while true {
            let local = CGPoint(x: point.x - located.origin.x, y: point.y - located.origin.y)
            let json = try await pageScript(tab, PageScripts.hitBody, ["target": located.ref, "x": local.x, "y": local.y], in: located.frame)
            let reply = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? JSONObject
            guard let cover = reply?["covered"] as? String else { return point }
            guard Date() < deadline else {
                throw Failure("\(located.target) is covered by \(cover), which would get the click; close it or wait for it to go, or use --force")
            }
            try await Task.sleep(for: .milliseconds(100))
            // The page may have moved the target while the cover went.
            located = try await inspect(tab, located.target)
            point = spot()
        }
    }

    // MARK: Mouse

    static let buttonBits = ["left": 1, "right": 2, "middle": 4]

    func click(_ tab: Tab, _ located: Located, _ request: Request) async throws {
        let instant = request.options["instant"] != nil
        let point = try await aim(tab, located, request)
        try await movePointer(tab, to: point, size: located.clickRect.size, instant: instant)
        try await pressButton(tab, at: point, button: "left", instant: instant)
    }

    /// A press and release where the pointer is, after the short look a person takes before clicking.
    func pressButton(_ tab: Tab, at point: CGPoint, button: String, instant: Bool) async throws {
        let session = try tab.loadedSession()
        if !instant { try await Task.sleep(for: .seconds(session.motion.dwell())) }
        try await mouseButton(tab, button, down: true, at: point, clickCount: 1)
        if !instant { try await Task.sleep(for: .seconds(session.motion.jitter(0.095, 0.015))) }
        try await mouseButton(tab, button, down: false, at: point, clickCount: 1)
    }

    func mouseButton(_ tab: Tab, _ button: String, down: Bool, at point: CGPoint, clickCount: Int) async throws {
        let session = try tab.loadedSession()
        let bit = Self.buttonBits[button] ?? 1
        if down { session.heldButtons |= bit } else { session.heldButtons &= ~bit }
        tab.workspace?.lastAgentInputAt = Date()
        session.recorder?.recordCursor(x: point.x, y: point.y, kind: down ? .down : .up)
        _ = try await session.cdp.send("Input.dispatchMouseEvent", [
            "type": down ? "mousePressed" : "mouseReleased", "x": point.x, "y": point.y, "button": button,
            "buttons": session.heldButtons, "clickCount": clickCount, "modifiers": session.heldModifiers,
        ])
    }

    /// Glides the pointer to `point` along a person's path (Motion), so hover states and mousemove handlers follow
    /// it; --instant jumps. A pointer moving for the first time comes in from an edge of the page.
    func movePointer(_ tab: Tab, to point: CGPoint, size: CGSize, instant: Bool) async throws {
        let session = try tab.loadedSession()
        var start = session.pointer
        if start == nil, !instant { start = session.motion.entry(viewport: try await viewport(tab)) }
        let path: [Motion.Step] = instant || start == nil ? [(point, 0)]
            : session.motion.path(from: start!, to: point, targetSize: min(size.width, size.height))
        let held = Self.buttonBits.first { session.heldButtons & $0.value != 0 }?.key ?? "none"
        for (step, pause) in path {
            _ = try await session.cdp.send("Input.dispatchMouseEvent", [
                "type": "mouseMoved", "x": step.x, "y": step.y, "button": held, "buttons": session.heldButtons, "modifiers": session.heldModifiers,
            ])
            session.pointer = step
            session.recorder?.recordCursor(x: step.x, y: step.y, kind: .move)
            if pause > 0 { try await Task.sleep(for: .seconds(pause)) }
        }
        tab.workspace?.lastAgentInputAt = Date()
    }

    /// The wheel at the pointer (the page's middle before the first move), in a person's ticks of about 60 px that
    /// speed up and slow down; --instant sends it at once.
    func wheel(_ tab: Tab, dx: Double, dy: Double, instant: Bool) async throws {
        let session = try tab.loadedSession()
        let size = try await viewport(tab)
        let at = session.pointer ?? CGPoint(x: size.width / 2, y: size.height / 2)
        let distance = max(abs(dx), abs(dy), 1)
        let ticks = instant ? [(delta: distance, pause: 0.0)] : session.motion.wheelTicks(distance)
        var sentX = 0.0, sentY = 0.0, done = 0.0
        for (index, tick) in ticks.enumerated() {
            done += tick.delta / distance
            let last = index == ticks.count - 1
            let x = last ? dx : (dx * done).rounded(), y = last ? dy : (dy * done).rounded()
            _ = try await session.cdp.send("Input.dispatchMouseEvent", [
                "type": "mouseWheel", "x": at.x, "y": at.y, "deltaX": x - sentX, "deltaY": y - sentY, "modifiers": session.heldModifiers,
            ])
            (sentX, sentY) = (x, y)
            if tick.pause > 0 { try await Task.sleep(for: .seconds(tick.pause)) }
        }
        tab.workspace?.lastAgentInputAt = Date()
        // Chrome scrolls on its compositor; the page reports the new position a frame or two later.
        try await Task.sleep(for: .milliseconds(150))
    }

    func viewport(_ tab: Tab) async throws -> CGSize {
        let session = try tab.loadedSession()
        let json = try await session.cdp.evaluate("JSON.stringify([innerWidth, innerHeight])")
        let size = (try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [Double]) ?? []
        return size.count == 2 ? CGSize(width: size[0], height: size[1]) : CGSize(width: 1024, height: 768)
    }

    /// Press on `from`, glide to `to` with the button held, release. Chrome hands an HTML5 drag to DevTools instead
    /// of starting a drag session of its own (which would follow the person's real mouse), and it is dropped with
    /// trusted drag events. A draggable source that still saw no drop gets the drag as DOM events.
    func drag(_ tab: Tab, from: String, to: String, _ request: Request) async throws -> String {
        let session = try tab.loadedSession()
        let instant = request.options["instant"] != nil
        let source = try await actionable(tab, from, request, enabled: false)
        let start = try await aim(tab, source, request)
        let target = try await actionable(tab, to, request, enabled: false)
        _ = try await pageScript(tab, PageScripts.watchDropBody, [:], in: target.frame)
        session.cdp.interceptedDrag = nil
        _ = try? await session.cdp.send("Input.setInterceptDrags", ["enabled": true])
        defer { Task { _ = try? await session.cdp.send("Input.setInterceptDrags", ["enabled": false]) } }
        try await movePointer(tab, to: start, size: source.clickRect.size, instant: instant)
        if !instant { try await Task.sleep(for: .seconds(session.motion.dwell())) }
        try await mouseButton(tab, "left", down: true, at: start, clickCount: 1)
        if !instant { try await Task.sleep(for: .seconds(session.motion.jitter(0.12, 0.03))) }
        // Drag code usually waits for a few pixels of movement before it starts, so even --instant takes steps.
        let end = instant ? target.center : session.motion.aim(center: target.center, size: target.clickRect.size)
        let steps: [Motion.Step] = instant
            ? (1...8).map { i -> Motion.Step in (CGPoint(x: start.x + (end.x - start.x) * Double(i) / 8, y: start.y + (end.y - start.y) * Double(i) / 8), 0.01) }
            : session.motion.path(from: start, to: end, targetSize: min(target.clickRect.width, target.clickRect.height))
        for (step, pause) in steps {
            _ = try await session.cdp.send("Input.dispatchMouseEvent", [
                "type": "mouseMoved", "x": step.x, "y": step.y, "button": "left", "buttons": session.heldButtons, "modifiers": session.heldModifiers,
            ])
            session.pointer = step
            session.recorder?.recordCursor(x: step.x, y: step.y, kind: .move)
            if pause > 0 { try await Task.sleep(for: .seconds(pause)) }
        }
        if let data = session.cdp.interceptedDrag {
            for type in ["dragEnter", "dragOver", "drop"] {
                _ = try await session.cdp.send("Input.dispatchDragEvent", ["type": type, "x": end.x, "y": end.y, "data": data, "modifiers": session.heldModifiers])
            }
            session.cdp.interceptedDrag = nil
        }
        if !instant { try await Task.sleep(for: .seconds(session.motion.jitter(0.1, 0.03))) }
        try await mouseButton(tab, "left", down: false, at: end, clickCount: 1)
        let dropped = try await pageScript(tab, PageScripts.droppedBody, [:], in: target.frame) == "true"
        if !dropped, source.info.draggable, source.frame == target.frame {
            let fell = try await pageScript(tab, PageScripts.html5DragBody, ["from": source.ref, "to": target.ref], in: source.frame)
            tab.events.append("\(from) is HTML5-draggable and the pointer drag dropped nothing, so it was dropped with DOM drag events")
            return fell == "true" ? "dragged \(from) onto \(to)" : "dragged \(from) onto \(to); the page did not accept the drop"
        }
        return "dragged \(from) onto \(to)"
    }

    // MARK: Keyboard

    /// Replaces a field's value as a person would: focus it, select what it holds, type over it. A <select> picks
    /// the option; a date, time, color or range input takes the value directly, since no keyboard path sets those
    /// the same way in every locale.
    func fill(_ tab: Tab, _ target: String, _ text: String, _ request: Request, in workspace: Workspace) async throws -> String {
        let session = try tab.loadedSession()
        let instant = request.options["instant"] != nil
        let secret = request.options["secret"] != nil
        let located = try await actionable(tab, target, request, enabled: request.options["force"] == nil)
        let shown = secret ? SecretRedactor.mask : text.debugDescription
        let focused = try JSONSerialization.jsonObject(with: Data(try await pageScript(tab, PageScripts.focusBody, ["target": located.ref], in: located.frame).utf8)) as? JSONObject
        switch focused?["kind"] as? String {
        case "select":
            _ = try await pageScript(tab, PageScripts.selectBody, ["target": located.ref, "values": [text]], in: located.frame)
        case "value":
            _ = try await pageScript(tab, PageScripts.setValueBody, ["target": located.ref, "value": text], in: located.frame)
        case "text", "editable":
            if !instant {
                // A person clicks into the field first; the click must not land elsewhere.
                try await click(tab, located, request)
                _ = try await pageScript(tab, PageScripts.focusBody, ["target": located.ref], in: located.frame)
            }
            if secret { _ = try await pageScript(tab, PageScripts.markSecretBody, ["target": located.ref], in: located.frame) }
            if text.isEmpty {
                if focused?["empty"] as? Bool != true { try await press(tab, "Backspace", instant: instant) }
            } else if instant {
                _ = try await session.cdp.send("Input.insertText", ["text": text])
            } else {
                try await typeText(tab, text, instant: false)
            }
        case "checkbox":
            throw Failure("\(target) is a checkbox or radio button; use autoweb check or uncheck")
        case "file":
            throw Failure("\(target) is a file input; use autoweb upload \(target) <file>")
        default:
            throw Failure("\(target) is not a field that takes text; snapshot shows the textboxes")
        }
        workspace.lastAgentInputAt = Date()
        if request.options["submit"] != nil { try await press(tab, "Enter", instant: instant) }
        return "filled \(target) with \(shown)"
    }

    /// Types into whatever has focus: each character a key press with its key code, or inserted text for one no US
    /// key makes (é, emoji). At a person's typing rhythm unless --instant.
    func typeText(_ tab: Tab, _ text: String, instant: Bool) async throws {
        let session = try tab.loadedSession()
        let chars = Array(text)
        for (index, char) in chars.enumerated() {
            if let key = Keys.forCharacter(char) {
                try await keyEvent(tab, key, down: true, extra: key.shifted ? Keys.shift : 0)
                if !instant { try await Task.sleep(for: .seconds(session.motion.keyHold())) }
                try await keyEvent(tab, key, down: false, extra: key.shifted ? Keys.shift : 0)
            } else {
                _ = try await session.cdp.send("Input.insertText", ["text": String(char)])
            }
            tab.workspace?.lastAgentInputAt = Date()
            if !instant, index < chars.count - 1 {
                try await Task.sleep(for: .seconds(session.motion.keyDelay(after: char, next: chars[index + 1])))
            }
        }
    }

    /// A key or chord (Enter, Shift+Tab, Meta+a): the modifiers go down, the key goes down and up, the modifiers
    /// come up.
    func press(_ tab: Tab, _ chord: String, instant: Bool) async throws {
        let session = try tab.loadedSession()
        let (modifiers, key) = try Keys.parse(chord)
        var held = 0
        for modifier in modifiers {
            held |= modifier.modifierBit
            try await keyEvent(tab, modifier, down: true, extra: held)
            if !instant { try await Task.sleep(for: .seconds(session.motion.jitter(0.05, 0.015))) }
        }
        // Chrome's own copy, cut and paste use the Mac's clipboard. An agent's go through the page's clipboard hook to
        // the workspace's clipboard instead.
        let commands = Keys.commands(key, modifiers: held | session.heldModifiers)
        let clipboardCommand = commands.first { Keys.clipboardCommands.contains($0) }
        try await keyEvent(tab, key, down: true, extra: held, commands: commands.filter { !Keys.clipboardCommands.contains($0) })
        if let clipboardCommand { try await runClipboardCommand(tab, clipboardCommand) }
        if !instant { try await Task.sleep(for: .seconds(session.motion.keyHold())) }
        try await keyEvent(tab, key, down: false, extra: held)
        for modifier in modifiers.reversed() {
            held &= ~modifier.modifierBit
            if !instant { try await Task.sleep(for: .seconds(session.motion.jitter(0.04, 0.012))) }
            try await keyEvent(tab, modifier, down: false, extra: held)
        }
        tab.workspace?.lastAgentInputAt = Date()
    }

    /// Copy and cut run the page's hooked execCommand, which hands the selection to the workspace clipboard; paste
    /// sends a paste event to the focused element, which the hook fills from the workspace clipboard.
    private func runClipboardCommand(_ tab: Tab, _ command: String) async throws {
        let session = try tab.loadedSession()
        workspaceInputMark(tab)
        let script: String
        if command == "paste" {
            script = """
                (() => {
                  let el = document.activeElement;
                  while (el && el.shadowRoot && el.shadowRoot.activeElement) el = el.shadowRoot.activeElement;
                  const target = el || document.body;
                  const event = new ClipboardEvent('paste', { clipboardData: new DataTransfer(), bubbles: true, cancelable: true, composed: true });
                  target.dispatchEvent(event);
                  return true;
                })()
                """
        } else {
            script = "document.execCommand(\(WorkspaceClipboard.json(command)))"
        }
        _ = try await session.cdp.evaluate(script, timeout: .seconds(5))
        // The hook answers through the binding; the page inserts the pasted text a moment later.
        try await Task.sleep(for: .milliseconds(100))
    }

    /// The page's clipboard call that follows counts as the agent's, whatever the person did a moment before.
    private func workspaceInputMark(_ tab: Tab) {
        tab.workspace?.lastAgentInputAt = Date()
    }

    /// `key down` and `key up`: a held modifier applies to every later mouse and key event until released.
    func key(_ tab: Tab, _ name: String, down: Bool) async throws {
        let session = try tab.loadedSession()
        let (modifiers, key) = try Keys.parse(name)
        guard modifiers.isEmpty else { throw Failure("key \(down ? "down" : "up") takes one key, not a chord; use autoweb press \(name)") }
        if key.modifierBit != 0 {
            if down { session.heldModifiers |= key.modifierBit } else { session.heldModifiers &= ~key.modifierBit }
        }
        try await keyEvent(tab, key, down: down, extra: 0)
        tab.workspace?.lastAgentInputAt = Date()
    }

    private func keyEvent(_ tab: Tab, _ key: Keys.Key, down: Bool, extra: Int, commands: [String] = []) async throws {
        let session = try tab.loadedSession()
        let modifiers = extra | session.heldModifiers
        // A held Shift makes a letter its capital, as on a keyboard.
        let name = modifiers & Keys.shift != 0 && key.code.hasPrefix("Key") ? key.key.uppercased() : key.key
        // Text goes with the key unless Control, Alt or Meta turn it into a shortcut.
        let text = modifiers & ~Keys.shift == 0 ? key.text.map { $0 == key.key ? name : $0 } : nil
        var params: JSONObject = [
            "type": down ? (text == nil ? "rawKeyDown" : "keyDown") : "keyUp",
            "key": name, "code": key.code, "windowsVirtualKeyCode": key.keyCode, "nativeVirtualKeyCode": key.keyCode,
            "modifiers": modifiers,
        ]
        if down, let text { (params["text"], params["unmodifiedText"]) = (text, text) }
        if key.location != 0 { params["location"] = key.location }
        if !commands.isEmpty { params["commands"] = commands }
        _ = try await session.cdp.send("Input.dispatchKeyEvent", params)
    }

    // MARK: Helpers

    static func point(_ args: [String]) throws -> CGPoint {
        guard args.count == 2, let x = Double(args[0]), let y = Double(args[1]), x.isFinite, y.isFinite else {
            throw Failure("give two numbers, such as 120 340")
        }
        return CGPoint(x: x, y: y)
    }

    static func number(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
    }
}

/// Key names as Playwright writes them, mapped to what CDP's Input.dispatchKeyEvent needs: the DOM `key` and `code`,
/// the Windows virtual key code Chrome reads, and the text a key types. US layout.
enum Keys {
    struct Key {
        let key: String
        let code: String
        let keyCode: Int
        let text: String?
        var shifted = false
        var location = 0
        var modifierBit = 0
    }

    // CDP's modifier bits.
    static let alt = 1, control = 2, meta = 4, shift = 8

    private static let modifierKeys: [String: Key] = {
        let shiftKey = Key(key: "Shift", code: "ShiftLeft", keyCode: 16, text: nil, location: 1, modifierBit: shift)
        let controlKey = Key(key: "Control", code: "ControlLeft", keyCode: 17, text: nil, location: 1, modifierBit: control)
        let altKey = Key(key: "Alt", code: "AltLeft", keyCode: 18, text: nil, location: 1, modifierBit: alt)
        let metaKey = Key(key: "Meta", code: "MetaLeft", keyCode: 91, text: nil, location: 1, modifierBit: meta)
        return ["shift": shiftKey, "control": controlKey, "ctrl": controlKey, "alt": altKey, "option": altKey,
                "meta": metaKey, "command": metaKey, "cmd": metaKey]
    }()

    private static let named: [String: Key] = {
        var keys: [String: Key] = [
            "enter": Key(key: "Enter", code: "Enter", keyCode: 13, text: "\r"),
            "return": Key(key: "Enter", code: "Enter", keyCode: 13, text: "\r"),
            "tab": Key(key: "Tab", code: "Tab", keyCode: 9, text: nil),
            "backspace": Key(key: "Backspace", code: "Backspace", keyCode: 8, text: nil),
            "escape": Key(key: "Escape", code: "Escape", keyCode: 27, text: nil),
            "esc": Key(key: "Escape", code: "Escape", keyCode: 27, text: nil),
            "delete": Key(key: "Delete", code: "Delete", keyCode: 46, text: nil),
            "insert": Key(key: "Insert", code: "Insert", keyCode: 45, text: nil),
            "space": Key(key: " ", code: "Space", keyCode: 32, text: " "),
            "arrowleft": Key(key: "ArrowLeft", code: "ArrowLeft", keyCode: 37, text: nil),
            "arrowup": Key(key: "ArrowUp", code: "ArrowUp", keyCode: 38, text: nil),
            "arrowright": Key(key: "ArrowRight", code: "ArrowRight", keyCode: 39, text: nil),
            "arrowdown": Key(key: "ArrowDown", code: "ArrowDown", keyCode: 40, text: nil),
            "home": Key(key: "Home", code: "Home", keyCode: 36, text: nil),
            "end": Key(key: "End", code: "End", keyCode: 35, text: nil),
            "pageup": Key(key: "PageUp", code: "PageUp", keyCode: 33, text: nil),
            "pagedown": Key(key: "PageDown", code: "PageDown", keyCode: 34, text: nil),
        ]
        for n in 1...12 { keys["f\(n)"] = Key(key: "F\(n)", code: "F\(n)", keyCode: 111 + n, text: nil) }
        return keys
    }()

    /// Unshifted punctuation: its `code` and Windows key code.
    private static let punctuation: [Character: (code: String, keyCode: Int)] = [
        "-": ("Minus", 189), "=": ("Equal", 187), "[": ("BracketLeft", 219), "]": ("BracketRight", 221), "\\": ("Backslash", 220),
        ";": ("Semicolon", 186), "'": ("Quote", 222), ",": ("Comma", 188), ".": ("Period", 190), "/": ("Slash", 191), "`": ("Backquote", 192),
    ]
    /// Each shifted character and the key that makes it.
    private static let shiftedFrom: [Character: Character] = [
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
        "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`",
    ]

    /// The key that types `char` on a US keyboard; nil when none does.
    static func forCharacter(_ char: Character) -> Key? {
        let text = String(char)
        if char == "\n" || char == "\r" { return named["enter"] }
        if char == "\t" { return named["tab"] }
        if char == " " { return named["space"] }
        guard char.isASCII else { return nil }
        if char.isLetter {
            let upper = char.uppercased()
            return Key(key: text, code: "Key\(upper)", keyCode: Int(upper.unicodeScalars.first!.value), text: text, shifted: char.isUppercase)
        }
        if char.isNumber {
            return Key(key: text, code: "Digit\(text)", keyCode: Int(char.unicodeScalars.first!.value), text: text)
        }
        if let (code, keyCode) = punctuation[char] { return Key(key: text, code: code, keyCode: keyCode, text: text) }
        if let base = shiftedFrom[char], let key = forCharacter(base) {
            return Key(key: text, code: key.code, keyCode: key.keyCode, text: text, shifted: true)
        }
        return nil
    }

    /// "Shift+Tab" as its modifier keys and its key. A lone modifier ("Shift") is the key itself.
    static func parse(_ chord: String) throws -> (modifiers: [Key], key: Key) {
        var parts = chord.components(separatedBy: "+")
        // "+" itself, or a chord ending in "+", leaves an empty last part.
        if chord.hasSuffix("+"), parts.count >= 2 { parts.removeLast(2); parts.append("+") }
        guard let name = parts.popLast(), !name.isEmpty else { throw Failure("empty key; use a key name such as Enter, or a chord such as Meta+a") }
        let modifiers = try parts.map { part -> Key in
            guard let key = modifierKeys[part.lowercased()] else { throw Failure("unknown modifier \(part); use Shift, Control, Alt or Meta") }
            return key
        }
        if let key = modifierKeys[name.lowercased()] ?? named[name.lowercased()] { return (modifiers, key) }
        var single = name
        // KeyboardEvent.code names: KeyW is w, Digit1 is 1.
        if let match = name.wholeMatch(of: #/Key([A-Za-z])|Digit([0-9])/#) { single = String(match.1 ?? match.2!).lowercased() }
        guard single.count == 1, let char = single.first, let key = forCharacter(char) else {
            throw Failure("unknown key \(name); use a character or a name such as Enter, Tab, Escape, Backspace, ArrowDown, PageUp or F5")
        }
        return (modifiers, key)
    }

    /// Chrome on macOS runs editing shortcuts as editor commands, not from the key itself, so Meta+a must name
    /// selectAll for the field to select its text.
    /// The editing commands that would reach the Mac's clipboard.
    static let clipboardCommands: Set<String> = ["copy", "cut", "paste"]

    static func commands(_ key: Key, modifiers: Int) -> [String] {
        guard modifiers & meta != 0, modifiers & (control | alt) == 0 else { return [] }
        switch (key.code, modifiers & shift != 0) {
        case ("KeyA", false): return ["selectAll"]
        case ("KeyC", false): return ["copy"]
        case ("KeyX", false): return ["cut"]
        case ("KeyV", false): return ["paste"]
        case ("KeyZ", false): return ["undo"]
        case ("KeyZ", true): return ["redo"]
        case ("ArrowLeft", false): return ["moveToBeginningOfLine"]
        case ("ArrowRight", false): return ["moveToEndOfLine"]
        case ("Backspace", false): return ["deleteToBeginningOfLine"]
        default: return []
        }
    }
}
