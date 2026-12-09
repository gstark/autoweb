import Foundation
import JavaScriptCore
import Testing
import AutowebCore

// MARK: - WorkspaceClipboard tests

@Test func workspaceClipboardStartsEmpty() {
    let cb = WorkspaceClipboard()
    #expect(cb.isEmpty)
    #expect(cb.text == nil)
    #expect(cb.origin == nil)
    #expect(cb.read(forOrigin: "https://a.test") == nil)
    #expect(cb.summary() == "empty")
}

@Test func workspaceClipboardCLISetAllowsAnyOrigin() {
    var cb = WorkspaceClipboard()
    cb.setFromCLI("cli-payload")
    #expect(!cb.isEmpty)
    #expect(cb.text == "cli-payload")
    #expect(cb.origin == nil)
    #expect(cb.read(forOrigin: "https://a.test") == "cli-payload")
    #expect(cb.read(forOrigin: "https://b.test") == "cli-payload")
    #expect(cb.read(forOrigin: "http://localhost:3000") == "cli-payload")
    #expect(cb.read(forOrigin: "null") == "cli-payload")
    #expect(cb.read(forOrigin: "") == "cli-payload")
}

@Test func workspaceClipboardPageSetAllowsSameOriginAndBlocksCrossOrigin() {
    var cb = WorkspaceClipboard()
    cb.setFromPage("bank-token", origin: "https://bank.example")
    #expect(cb.text == "bank-token")
    #expect(cb.origin == "https://bank.example")

    // Same origin (including case / default port normalization) succeeds.
    #expect(cb.read(forOrigin: "https://bank.example") == "bank-token")
    #expect(cb.read(forOrigin: "HTTPS://BANK.EXAMPLE:443") == "bank-token")
    #expect(cb.read(forOrigin: "https://bank.example/account") == "bank-token")

    // Cross-origin reads are blocked: different host, subdomain, scheme, port, or opaque origin.
    #expect(cb.read(forOrigin: "https://evil.example") == nil)
    #expect(cb.read(forOrigin: "https://sub.bank.example") == nil)
    #expect(cb.read(forOrigin: "http://bank.example") == nil)
    #expect(cb.read(forOrigin: "https://bank.example:8443") == nil)
    #expect(cb.read(forOrigin: "null") == nil)
    #expect(cb.read(forOrigin: "") == nil)
}

@Test func workspaceClipboardOpaqueOriginsNeverMatchEachOther() {
    for opaque in ["null", "", "   ", "about:blank", "data:text/html,hi"] {
        var cb = WorkspaceClipboard()
        cb.setFromPage("opaque-secret", origin: opaque)
        // CLI can still inspect `.text`, but `origin` is non-nil so cross-page reads stay blocked.
        #expect(cb.text == "opaque-secret")
        #expect(cb.origin != nil)
        #expect(cb.read(forOrigin: "null") == nil)
        #expect(cb.read(forOrigin: "") == nil)
        #expect(cb.read(forOrigin: opaque) == nil)
        #expect(cb.read(forOrigin: "https://a.test") == nil)
    }
}

@Test func workspaceClipboardFileAndIPv6OriginsNormalize() {
    var fileCB = WorkspaceClipboard()
    fileCB.setFromPage("local", origin: "file:///Users/test/a.html")
    #expect(fileCB.origin == "file://")
    #expect(fileCB.read(forOrigin: "file:///Users/test/b.html") == "local")
    #expect(fileCB.read(forOrigin: "https://a.test") == nil)

    var ipv6CB = WorkspaceClipboard()
    ipv6CB.setFromPage("v6", origin: "http://[::1]:3000/path")
    #expect(ipv6CB.origin == "http://[::1]:3000")
    #expect(ipv6CB.read(forOrigin: "http://[::1]:3000") == "v6")
    #expect(ipv6CB.read(forOrigin: "http://[::1]:3001") == nil)
}

@Test func workspaceClipboardOverwriteAndClearTransitions() {
    var cb = WorkspaceClipboard()
    cb.setFromPage("page-secret", origin: "https://a.test")
    #expect(cb.read(forOrigin: "https://b.test") == nil)

    // CLI set clears the page origin restriction.
    cb.setFromCLI("shared")
    #expect(cb.origin == nil)
    #expect(cb.read(forOrigin: "https://b.test") == "shared")

    // Subsequent page set re-establishes origin restriction.
    cb.setFromPage("scoped", origin: "https://b.test")
    #expect(cb.origin == "https://b.test")
    #expect(cb.read(forOrigin: "https://a.test") == nil)
    #expect(cb.read(forOrigin: "https://b.test") == "scoped")

    // Clear resets text and origin.
    cb.clear()
    #expect(cb.isEmpty)
    #expect(cb.text == nil)
    #expect(cb.origin == nil)
    #expect(cb.read(forOrigin: "https://b.test") == nil)
    #expect(cb == WorkspaceClipboard())
}

@Test func workspaceClipboardSummaryRedactsSecretsBeforeTruncation() {
    let secret = "Z9-secret-token-87654321"
    let redactor = SecretRedactor([secret])
    var cb = WorkspaceClipboard()
    cb.setFromCLI(String(repeating: "a", count: 195) + secret)
    let summary = cb.summary(redactor: redactor)
    #expect(!summary.contains("Z9"))
    #expect(!summary.contains(secret))
    #expect(summary.hasPrefix("\"" + String(repeating: "a", count: 195) + "<hidd\""))
}

// MARK: - ClipboardRoutingPolicy tests

@Test func routingPolicyDefaultsToWorkspaceWithNoInput() {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    #expect(ClipboardRoutingPolicy.defaultGrace == 2.0)
    #expect(
        ClipboardRoutingPolicy.decide(
            lastAgentInputAt: .distantPast,
            lastHumanInputAt: .distantPast,
            now: now
        ) == .workspace
    )
}

@Test func routingPolicyRoutesAgentInputToWorkspace() {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    #expect(
        ClipboardRoutingPolicy.decide(
            lastAgentInputAt: now.addingTimeInterval(-0.2),
            lastHumanInputAt: .distantPast,
            now: now
        ) == .workspace
    )
    // Agent input newer than human input overrides immediately even within grace.
    #expect(
        ClipboardRoutingPolicy.decide(
            lastAgentInputAt: now.addingTimeInterval(-0.1),
            lastHumanInputAt: now.addingTimeInterval(-0.5),
            now: now
        ) == .workspace
    )
    // Equal timestamps fail closed to `.workspace`.
    let tied = now.addingTimeInterval(-0.3)
    #expect(
        ClipboardRoutingPolicy.decide(
            lastAgentInputAt: tied,
            lastHumanInputAt: tied,
            now: now
        ) == .workspace
    )
}

@Test func routingPolicyRoutesHumanInputWithinGraceToSystem() {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    // Recent human input with no agent input.
    #expect(
        ClipboardRoutingPolicy.decide(
            lastAgentInputAt: .distantPast,
            lastHumanInputAt: now.addingTimeInterval(-0.5),
            now: now
        ) == .system
    )
    // Human input strictly newer than earlier agent input, within grace.
    #expect(
        ClipboardRoutingPolicy.decide(
            lastAgentInputAt: now.addingTimeInterval(-1.0),
            lastHumanInputAt: now.addingTimeInterval(-0.2),
            now: now
        ) == .system
    )
    // Exact zero elapsed time (human input right at `now`).
    #expect(
        ClipboardRoutingPolicy.decide(
            lastAgentInputAt: now.addingTimeInterval(-1.0),
            lastHumanInputAt: now,
            now: now
        ) == .system
    )
    // Just inside the 2.0s grace boundary.
    #expect(
        ClipboardRoutingPolicy.decide(
            lastAgentInputAt: .distantPast,
            lastHumanInputAt: now.addingTimeInterval(-1.999),
            now: now
        ) == .system
    )
}

@Test func routingPolicyBlocksExpiredOrFutureHumanInputAndSupportsCustomGrace() {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    // Exactly at grace expiry -> workspace.
    #expect(
        ClipboardRoutingPolicy.decide(
            lastAgentInputAt: .distantPast,
            lastHumanInputAt: now.addingTimeInterval(-2.0),
            now: now
        ) == .workspace
    )
    // Well past grace expiry -> workspace.
    #expect(
        ClipboardRoutingPolicy.decide(
            lastAgentInputAt: .distantPast,
            lastHumanInputAt: now.addingTimeInterval(-10.0),
            now: now
        ) == .workspace
    )
    // Future human timestamp (clock skew) -> workspace.
    #expect(
        ClipboardRoutingPolicy.decide(
            lastAgentInputAt: .distantPast,
            lastHumanInputAt: now.addingTimeInterval(0.5),
            now: now
        ) == .workspace
    )
    // Custom grace window via instance and static API.
    let policy = ClipboardRoutingPolicy(grace: 5.0)
    #expect(policy == ClipboardRoutingPolicy(grace: 5.0))
    #expect(
        policy.decide(
            lastAgentInputAt: .distantPast,
            lastHumanInputAt: now.addingTimeInterval(-3.5),
            now: now
        ) == .system
    )
    #expect(
        ClipboardRoutingPolicy.decide(
            lastAgentInputAt: .distantPast,
            lastHumanInputAt: now.addingTimeInterval(-0.1),
            now: now,
            grace: 0
        ) == .workspace
    )
}

// MARK: - ClipboardScripts JavaScriptCore tests

/// Runs microtasks in JavaScriptCore by evaluating a trivial expression and returning state.
private func makeMockBrowserContext(origin: String = "https://app.example") throws -> (JSContext, () -> String?) {
    let context = try #require(JSContext())
    var lastException: String?
    context.exceptionHandler = { _, exc in
        lastException = exc?.toString()
    }

    let harness = """
    const window = globalThis;
    const location = { origin: \(WorkspaceClipboard.json(origin)) };
    const nativeCalls = [];
    const bindingCalls = [];
    let selectionText = '';

    class Clipboard {
      writeText(t) { nativeCalls.push(['writeText', t]); return Promise.resolve(); }
      readText() { nativeCalls.push(['readText']); return Promise.resolve('SYSTEM_SECRET'); }
      write(items) { nativeCalls.push(['write', items.length]); return Promise.resolve(); }
      read() { nativeCalls.push(['read']); return Promise.resolve([]); }
    }

    class DataTransfer {
      constructor() { this._map = new Map(); }
      get types() { return Array.from(this._map.keys()); }
      setData(t, v) { this._map.set(String(t).toLowerCase(), String(v)); }
      getData(t) { return this._map.get(String(t).toLowerCase()) ?? ''; }
      clearData(t) { if (t === undefined) this._map.clear(); else this._map.delete(String(t).toLowerCase()); }
    }

    class ClipboardEvent {
      constructor(type, init = {}) {
        this.type = type;
        this.clipboardData = init.clipboardData || new DataTransfer();
        this.bubbles = Boolean(init.bubbles);
        this.cancelable = Boolean(init.cancelable);
        this.composed = Boolean(init.composed);
        this.defaultPrevented = false;
        this.immediateStopped = false;
        this.target = init.target || null;
      }
      preventDefault() { this.defaultPrevented = true; }
      stopImmediatePropagation() { this.immediateStopped = true; }
    }

    class Blob {
      constructor(parts, opts = {}) {
        this._parts = parts;
        this.type = opts.type || '';
      }
      async text() {
        return this._parts.map(p => (typeof p === 'string' ? p : '')).join('');
      }
      async arrayBuffer() {
        const first = this._parts[0];
        if (first instanceof Uint8Array) return first.buffer.slice(first.byteOffset, first.byteOffset + first.byteLength);
        if (first instanceof ArrayBuffer) return first;
        const s = String(first || '');
        const arr = new Uint8Array(s.length);
        for (let i = 0; i < s.length; i++) arr[i] = s.charCodeAt(i);
        return arr.buffer;
      }
    }

    class ClipboardItem {
      constructor(items) {
        this._items = items;
        this.types = Object.keys(items);
      }
      async getType(type) { return this._items[type]; }
    }

    const listeners = { capture: new Map(), bubble: new Map() };
    function addListener(type, fn, capture) {
      const bucket = capture ? listeners.capture : listeners.bubble;
      if (!bucket.has(type)) bucket.set(type, []);
      bucket.get(type).push(fn);
    }
    function dispatchDocEvent(ev) {
      for (const fn of (listeners.capture.get(ev.type) || [])) {
        if (ev.immediateStopped) break;
        fn(ev);
      }
      if (!ev.immediateStopped) {
        for (const fn of (listeners.bubble.get(ev.type) || [])) {
          if (ev.immediateStopped) break;
          fn(ev);
        }
      }
      return !ev.defaultPrevented;
    }

    class Document {
      execCommand(cmd, ui, val) {
        nativeCalls.push(['execCommand', cmd, val ?? null]);
        if (cmd === 'insertText' && document.activeElement && typeof document.activeElement.value === 'string') {
          const el = document.activeElement;
          const start = el.selectionStart ?? el.value.length;
          const end = el.selectionEnd ?? start;
          el.value = el.value.slice(0, start) + String(val) + el.value.slice(end);
          el.selectionStart = el.selectionEnd = start + String(val).length;
          return true;
        }
        return true;
      }
    }

    const navigator = { clipboard: new Clipboard() };
    const document = Object.assign(new Document(), {
      body: { tagName: 'BODY', dispatchEvent: dispatchDocEvent },
      documentElement: { tagName: 'HTML', dispatchEvent: dispatchDocEvent },
      activeElement: null,
      addEventListener: addListener,
      dispatchEvent: dispatchDocEvent,
    });
    const getSelection = () => ({ toString: () => selectionText, isCollapsed: !selectionText, rangeCount: 0 });
    """

    context.evaluateScript(harness)
    #expect(lastException == nil)
    return (context, { lastException })
}

@Test func hookScriptIsValidJSInBareJavaScriptCore() throws {
    let context = try #require(JSContext())
    var exception: String?
    context.exceptionHandler = { _, exc in exception = exc?.toString() }

    let script = ClipboardScripts.hookScript()
    context.evaluateScript(script)
    #expect(exception == nil)

    // Control and reply functions are installed cleanly even without DOM globals.
    #expect(context.evaluateScript("typeof globalThis.__autowebClipboardReply")?.toString() == "function")
    #expect(context.evaluateScript("globalThis.__autowebClipboardControl.getMode()")?.toString() == "workspace")

    // Evaluating twice is idempotent and does not throw.
    context.evaluateScript(script)
    #expect(exception == nil)

    // Custom binding name (including special characters) produces valid JS.
    let customName = "custom_clip$1"
    let customScript = ClipboardScripts.hookScript(bindingName: customName)
    context.evaluateScript(customScript)
    #expect(exception == nil)
    #expect(context.evaluateScript("typeof globalThis[\(WorkspaceClipboard.json(ClipboardScripts.replyFunctionName(bindingName: customName)))]")?.toString() == "function")
    #expect(context.evaluateScript("typeof globalThis[\(WorkspaceClipboard.json(ClipboardScripts.controllerName(bindingName: customName)))]")?.toString() == "object")
}

@Test func hookScriptRoutesNavigatorClipboardWriteAndReadViaCDPBinding() throws {
    let (context, getException) = try makeMockBrowserContext(origin: "https://app.example")

    // CDP Runtime.addBinding returns undefined synchronously and host replies via __autowebClipboardReply(id, json).
    context.evaluateScript("""
    globalThis.__autowebClipboard = (payload) => {
      bindingCalls.push(JSON.parse(payload));
    };
    """)
    context.evaluateScript(ClipboardScripts.hookScript())
    #expect(getException() == nil)

    // 1. writeText routes to binding and never calls native writeText.
    context.evaluateScript("""
    let writeDone = false;
    let writeErr = null;
    navigator.clipboard.writeText('agent-copied').then(() => { writeDone = true; }, (e) => { writeErr = String(e); });
    """)
    #expect(context.evaluateScript("bindingCalls.length")?.toInt32() == 1)
    #expect(context.evaluateScript("bindingCalls[0].op")?.toString() == "write")
    #expect(context.evaluateScript("bindingCalls[0].origin")?.toString() == "https://app.example")
    #expect(context.evaluateScript("bindingCalls[0].text")?.toString() == "agent-copied")
    #expect(context.evaluateScript("nativeCalls.length")?.toInt32() == 0)

    // Host resolves CDP binding asynchronously.
    context.evaluateScript("""
    globalThis.__autowebClipboardReply(bindingCalls[0].id, JSON.stringify({ ok: true, route: 'workspace' }));
    """)
    #expect(context.evaluateScript("writeDone")?.toBool() == true)
    #expect(context.evaluateScript("writeErr")?.isNull == true)
    #expect(context.evaluateScript("nativeCalls.length")?.toInt32() == 0)

    // 2. readText routes to binding and returns workspace text instead of native SYSTEM_SECRET.
    context.evaluateScript("""
    let readResult = null;
    navigator.clipboard.readText().then((t) => { readResult = t; });
    """)
    #expect(context.evaluateScript("bindingCalls.length")?.toInt32() == 2)
    #expect(context.evaluateScript("bindingCalls[1].op")?.toString() == "read")
    context.evaluateScript("""
    globalThis.__autowebClipboardReply(bindingCalls[1].id, JSON.stringify({ ok: true, text: 'workspace-value' }));
    """)
    #expect(context.evaluateScript("readResult")?.toString() == "workspace-value")
    #expect(context.evaluateScript("nativeCalls.length")?.toInt32() == 0)

    // 3. write(items) and read() handle text and binary ClipboardItems.
    context.evaluateScript("""
    let multiWriteDone = false;
    const item = new ClipboardItem({
      'text/plain': new Blob(['hello'], { type: 'text/plain' }),
      'image/png': new Blob([new Uint8Array([1, 2, 3])], { type: 'image/png' }),
    });
    navigator.clipboard.write([item]).then(() => { multiWriteDone = true; });
    """)
    #expect(context.evaluateScript("bindingCalls.length")?.toInt32() == 3)
    #expect(context.evaluateScript("bindingCalls[2].text")?.toString() == "hello")
    #expect(context.evaluateScript("bindingCalls[2].items[1][0]")?.toString() == "image/png")
    #expect(context.evaluateScript("bindingCalls[2].items[1][1]")?.toString() == "AQID")
    #expect(context.evaluateScript("bindingCalls[2].items[1][2]")?.toBool() == true)
    context.evaluateScript("globalThis.__autowebClipboardReply(bindingCalls[2].id, { ok: true });")
    #expect(context.evaluateScript("multiWriteDone")?.toBool() == true)

    context.evaluateScript("""
    let readItemsText = null;
    let readItemsPngLen = -1;
    navigator.clipboard.read().then(async (items) => {
      const textBlob = await items[0].getType('text/plain');
      const pngBlob = await items[0].getType('image/png');
      readItemsText = await textBlob.text();
      readItemsPngLen = (await pngBlob.arrayBuffer()).byteLength;
    });
    """)
    context.evaluateScript("""
    globalThis.__autowebClipboardReply(bindingCalls[3].id, {
      ok: true,
      items: [['text/plain', 'hello', false], ['image/png', 'AQID', true]],
    });
    """)
    #expect(context.evaluateScript("readItemsText")?.toString() == "hello")
    #expect(context.evaluateScript("readItemsPngLen")?.toInt32() == 3)
    #expect(context.evaluateScript("nativeCalls.length")?.toInt32() == 0)
    #expect(getException() == nil)
}

@Test func hookScriptSupportsPassthroughAndDenialForNavigatorClipboard() throws {
    let (context, getException) = try makeMockBrowserContext()
    context.evaluateScript("""
    globalThis.__autowebClipboard = (payload) => {
      const req = JSON.parse(payload);
      bindingCalls.push(req);
      if (req.op === 'write' && req.text === 'human-copy') {
        return { route: 'system', passthrough: true };
      }
      return { ok: false };
    };
    """)
    context.evaluateScript(ClipboardScripts.hookScript())
    #expect(getException() == nil)

    // System passthrough delegates to native clipboard.
    context.evaluateScript("""
    let humanDone = false;
    navigator.clipboard.writeText('human-copy').then(() => { humanDone = true; });
    """)
    #expect(context.evaluateScript("humanDone")?.toBool() == true)
    #expect(context.evaluateScript("nativeCalls.length")?.toInt32() == 1)
    #expect(context.evaluateScript("nativeCalls[0][0]")?.toString() == "writeText")
    #expect(context.evaluateScript("nativeCalls[0][1]")?.toString() == "human-copy")

    // Denied call rejects with NotAllowedError without calling native clipboard.
    context.evaluateScript("""
    let deniedName = null;
    navigator.clipboard.readText().catch((e) => { deniedName = e.name; });
    """)
    #expect(context.evaluateScript("deniedName")?.toString() == "NotAllowedError")
    #expect(context.evaluateScript("nativeCalls.length")?.toInt32() == 1)
    #expect(getException() == nil)
}

@Test func hookScriptInterceptsCopyCutPasteEventsAndExecCommandInWorkspaceMode() throws {
    let (context, getException) = try makeMockBrowserContext(origin: "https://editor.example")
    context.evaluateScript("""
    let storedText = 'from-workspace';
    globalThis.__autowebClipboard = (payload) => {
      const req = JSON.parse(payload);
      bindingCalls.push(req);
      if (req.op === 'write') {
        storedText = req.text;
        return { ok: true };
      }
      if (req.op === 'read') {
        return { ok: true, text: storedText };
      }
      return { ok: false };
    };
    """)
    context.evaluateScript(ClipboardScripts.hookScript())
    #expect(getException() == nil)

    // 1. copy event in workspace mode calls preventDefault() and captures selection.
    context.evaluateScript("""
    selectionText = 'selected-text';
    const copyEv = new ClipboardEvent('copy', { target: document.body });
    document.dispatchEvent(copyEv);
    """)
    #expect(context.evaluateScript("copyEv.defaultPrevented")?.toBool() == true)
    #expect(context.evaluateScript("bindingCalls.length")?.toInt32() == 1)
    #expect(context.evaluateScript("bindingCalls[0].op")?.toString() == "write")
    #expect(context.evaluateScript("bindingCalls[0].text")?.toString() == "selected-text")

    // 2. cut event in workspace mode deletes selected range from input and routes to binding.
    context.evaluateScript("""
    const input = {
      tagName: 'INPUT',
      type: 'text',
      value: 'hello world',
      selectionStart: 0,
      selectionEnd: 5,
      readOnly: false,
      disabled: false,
      dispatchEvent: dispatchDocEvent,
    };
    document.activeElement = input;
    const cutEv = new ClipboardEvent('cut', { target: input });
    document.dispatchEvent(cutEv);
    """)
    #expect(context.evaluateScript("cutEv.defaultPrevented")?.toBool() == true)
    #expect(context.evaluateScript("input.value")?.toString() == " world")
    #expect(context.evaluateScript("bindingCalls[1].event")?.toString() == "cut")
    #expect(context.evaluateScript("bindingCalls[1].text")?.toString() == "hello")

    // 3. paste event in workspace mode blocks native clipboardData and pastes workspace text.
    context.evaluateScript("""
    storedText = 'pasted-from-ws';
    const pasteData = new DataTransfer();
    pasteData.setData('text/plain', 'SYSTEM_SECRET');
    const pasteEv = new ClipboardEvent('paste', { target: input, clipboardData: pasteData });
    let pageSawPaste = null;
    document.addEventListener('paste', (e) => { pageSawPaste = e.clipboardData.getData('text/plain'); }, false);
    document.dispatchEvent(pasteEv);
    """)
    #expect(context.evaluateScript("pasteEv.defaultPrevented")?.toBool() == true)
    #expect(context.evaluateScript("pasteEv.immediateStopped")?.toBool() == true)
    #expect(context.evaluateScript("pageSawPaste")?.toString() == "pasted-from-ws")
    #expect(context.evaluateScript("input.value")?.toString() == "pasted-from-ws world")

    // 4. execCommand('copy') routes through binding and does not invoke native execCommand('copy').
    context.evaluateScript("""
    selectionText = 'legacy-copy';
    document.activeElement = document.body;
    const okCopy = document.execCommand('copy');
    const okBold = document.execCommand('bold');
    """)
    #expect(context.evaluateScript("okCopy")?.toBool() == true)
    #expect(context.evaluateScript("okBold")?.toBool() == true)
    #expect(context.evaluateScript("bindingCalls[bindingCalls.length - 1].text")?.toString() == "legacy-copy")
    #expect(context.evaluateScript("nativeCalls.some(c => c[0] === 'execCommand' && c[1] === 'copy')")?.toBool() == false)
    #expect(context.evaluateScript("nativeCalls.some(c => c[0] === 'execCommand' && c[1] === 'bold')")?.toBool() == true)

    // 5. In system mode (human input), copy/paste events pass through without preventDefault().
    context.evaluateScript("""
    const callsBeforeSystem = bindingCalls.length;
    globalThis.__autowebClipboardControl.setMode('system');
    const humanCopy = new ClipboardEvent('copy', { target: document.body });
    document.dispatchEvent(humanCopy);
    """)
    #expect(context.evaluateScript("humanCopy.defaultPrevented")?.toBool() == false)
    #expect(context.evaluateScript("bindingCalls.length === callsBeforeSystem")?.toBool() == true)
    #expect(getException() == nil)
}

@Test func hookScriptCapturesWriteOnlyDataTransferSkipsPasswordAndIsIdempotent() throws {
    let (context, getException) = try makeMockBrowserContext()
    // Simulate Chromium's write-only DataTransfer during copy events (getData returns '' even after setData).
    context.evaluateScript("""
    DataTransfer.prototype.getData = () => '';
    globalThis.__autowebClipboard = (payload) => {
      bindingCalls.push(JSON.parse(payload));
      return { ok: true };
    };
    """)
    // Evaluate hookScript twice to verify idempotency.
    context.evaluateScript(ClipboardScripts.hookScript())
    context.evaluateScript(ClipboardScripts.hookScript())
    #expect(getException() == nil)

    // Page listener writes via setData + preventDefault during copy; hook captures it via setData wrapper.
    context.evaluateScript("""
    const dt = new DataTransfer();
    const ev = new ClipboardEvent('copy', { target: document.body, clipboardData: dt });
    dt.setData('text/plain', 'custom-handler-copy');
    ev.preventDefault();
    document.dispatchEvent(ev);
    """)
    #expect(context.evaluateScript("bindingCalls.length")?.toInt32() == 1)
    #expect(context.evaluateScript("bindingCalls[0].text")?.toString() == "custom-handler-copy")

    // Password input selection is never copied to the workspace clipboard.
    context.evaluateScript("""
    const pw = { tagName: 'INPUT', type: 'password', value: 'hunter2', selectionStart: 0, selectionEnd: 7 };
    const pwCopy = new ClipboardEvent('copy', { target: pw });
    document.dispatchEvent(pwCopy);
    """)
    #expect(context.evaluateScript("pwCopy.defaultPrevented")?.toBool() == true)
    #expect(context.evaluateScript("bindingCalls.length")?.toInt32() == 1)

    // Invalid arguments reject with TypeError without invoking binding.
    context.evaluateScript("""
    let errWriteText = null;
    let errWrite = null;
    navigator.clipboard.writeText().catch((e) => { errWriteText = e.name; });
    navigator.clipboard.write(null).catch((e) => { errWrite = e.name; });
    """)
    #expect(context.evaluateScript("errWriteText")?.toString() == "TypeError")
    #expect(context.evaluateScript("errWrite")?.toString() == "TypeError")
    #expect(context.evaluateScript("bindingCalls.length")?.toInt32() == 1)
    #expect(getException() == nil)
}

@Test func typesConformToSendableAndEquatable() {
    func assertSendableEquatable<T: Sendable & Equatable>(_: T) {}
    assertSendableEquatable(WorkspaceClipboard())
    assertSendableEquatable(ClipboardRoutingPolicy())
    assertSendableEquatable(ClipboardRoutingPolicy.Route.workspace)
    let _: any Sendable.Type = ClipboardScripts.self
}
