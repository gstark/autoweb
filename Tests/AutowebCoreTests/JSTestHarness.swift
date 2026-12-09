import Foundation
import JavaScriptCore
import Testing
import AutowebCore

/// JavaScriptCore has no browser globals. The page scripts expect Chromium's, so tests install small stand-ins here
/// instead of the scripts carrying fallbacks of their own.
enum JSTestHarness {
    struct ScriptError: Error, CustomStringConvertible {
        let description: String
    }

    /// A context whose exceptions are recorded instead of lost; `lastException` reads the latest one.
    static func makeContext() throws -> (context: JSContext, lastException: () -> String?) {
        let context = try #require(JSContext())
        let box = ExceptionBox()
        context.exceptionHandler = { _, exc in box.message = exc?.toString() }
        return (context, { box.message })
    }

    private final class ExceptionBox: @unchecked Sendable {
        var message: String?
    }

    /// Runs `script` and throws when it raises.
    @discardableResult
    static func run(_ context: JSContext, _ script: String) throws -> JSValue? {
        let previous = context.exceptionHandler
        var thrown: String?
        context.exceptionHandler = { _, exc in thrown = exc?.toString() }
        defer { context.exceptionHandler = previous }
        let value = context.evaluateScript(script)
        if let thrown { throw ScriptError(description: "JS exception: \(thrown)") }
        return value
    }

    /// `window`, base64, DOM events, clipboard types, `MediaStream`, and timers that fire only when a test says so:
    /// `__timers.fireTimeouts()` runs every pending timeout; `__timers.intervals` holds the live intervals.
    static func installBrowserStubs(in context: JSContext) throws {
        try run(context, browserStubs)
    }

    private static let browserStubs = #"""
    globalThis.window = globalThis;

    (() => {
      const chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
      globalThis.btoa = (s) => {
        let out = '';
        for (let i = 0; i < s.length; i += 3) {
          const a = s.charCodeAt(i), b = s.charCodeAt(i + 1), c = s.charCodeAt(i + 2);
          const n = (a << 16) | ((b || 0) << 8) | (c || 0);
          out += chars[(n >> 18) & 63] + chars[(n >> 12) & 63]
            + (i + 1 < s.length ? chars[(n >> 6) & 63] : '=') + (i + 2 < s.length ? chars[n & 63] : '=');
        }
        return out;
      };
      globalThis.atob = (s) => {
        const clean = String(s).replace(/=+$/, '');
        let out = '';
        for (let i = 0; i < clean.length; i += 4) {
          const n = (chars.indexOf(clean[i]) << 18) | (chars.indexOf(clean[i + 1]) << 12)
            | ((chars.indexOf(clean[i + 2]) & 63) << 6) | (chars.indexOf(clean[i + 3]) & 63);
          out += String.fromCharCode((n >> 16) & 255);
          if (i + 2 < clean.length) out += String.fromCharCode((n >> 8) & 255);
          if (i + 3 < clean.length) out += String.fromCharCode(n & 255);
        }
        return out;
      };
    })();

    globalThis.DOMException = class DOMException extends Error {
      constructor(message = '', name = 'Error') { super(message); this.name = name; }
    };

    globalThis.Event = class Event {
      constructor(type, init = {}) {
        this.type = type;
        this.bubbles = Boolean(init.bubbles);
        this.cancelable = Boolean(init.cancelable);
        this.composed = Boolean(init.composed);
        this.defaultPrevented = false;
        this.immediateStopped = false;
        this.target = init.target || null;
      }
      preventDefault() { this.defaultPrevented = true; }
      stopImmediatePropagation() { this.immediateStopped = true; }
    };

    globalThis.EventTarget = class EventTarget {
      constructor() { this._listeners = new Map(); }
      addEventListener(type, fn) {
        if (!this._listeners.has(type)) this._listeners.set(type, []);
        this._listeners.get(type).push(fn);
      }
      removeEventListener(type, fn) {
        this._listeners.set(type, (this._listeners.get(type) || []).filter((f) => f !== fn));
      }
      dispatchEvent(ev) {
        for (const fn of this._listeners.get(ev.type) || []) fn.call(this, ev);
        this['on' + ev.type]?.(ev);
        return !ev.defaultPrevented;
      }
    };

    globalThis.DataTransfer = class DataTransfer {
      constructor() { this._map = new Map(); }
      get types() { return Array.from(this._map.keys()); }
      setData(t, v) { this._map.set(String(t).toLowerCase(), String(v)); }
      getData(t) { return this._map.get(String(t).toLowerCase()) ?? ''; }
      clearData(t) { if (t === undefined) this._map.clear(); else this._map.delete(String(t).toLowerCase()); }
    };

    globalThis.ClipboardEvent = class ClipboardEvent extends Event {
      constructor(type, init = {}) {
        super(type, init);
        this.clipboardData = init.clipboardData || new DataTransfer();
      }
    };

    globalThis.Blob = class Blob {
      constructor(parts, opts = {}) { this._parts = parts; this.type = opts.type || ''; }
      async text() { return this._parts.map((p) => (typeof p === 'string' ? p : '')).join(''); }
      async arrayBuffer() {
        const first = this._parts[0];
        if (first instanceof Uint8Array) return first.buffer.slice(first.byteOffset, first.byteOffset + first.byteLength);
        if (first instanceof ArrayBuffer) return first;
        return Uint8Array.from(String(first || ''), (c) => c.charCodeAt(0)).buffer;
      }
    };

    globalThis.ClipboardItem = class ClipboardItem {
      constructor(items) { this._items = items; this.types = Object.keys(items); }
      async getType(type) { return this._items[type]; }
    };

    globalThis.MediaStream = class MediaStream {
      constructor(tracks = []) { this._tracks = tracks.slice(); this.id = 'mock-stream'; }
      getTracks() { return this._tracks.slice(); }
      getVideoTracks() { return this._tracks.filter((t) => t.kind === 'video'); }
      getAudioTracks() { return this._tracks.filter((t) => t.kind === 'audio'); }
    };

    globalThis.__timers = {
      next: 1,
      timeouts: new Map(),
      intervals: new Map(),
      cleared: [],
      fireTimeouts() {
        const due = [...this.timeouts.values()];
        this.timeouts.clear();
        for (const fn of due) fn();
        return due.length;
      },
    };
    globalThis.setTimeout = (fn, ms) => { const id = __timers.next++; __timers.timeouts.set(id, fn); return id; };
    globalThis.clearTimeout = (id) => { __timers.timeouts.delete(id); };
    globalThis.setInterval = (fn, ms) => { const id = __timers.next++; __timers.intervals.set(id, { fn, ms }); return id; };
    globalThis.clearInterval = (id) => { __timers.intervals.delete(id); __timers.cleared.push(id); };
    """#

    /// A fake DOM whose `<body>` holds `bodyElementsJS` (an array built with `makeEl` and `makeText`). Element extras:
    /// `hidden`, `_hidden` (no client rects), `_rect`, `_display`, `_visibility`, `_opacity`, `_cursor`, `shadowRoot`.
    /// `innerTextSeparator` joins children's text in `innerText`.
    static func makeDOMContext(_ bodyElementsJS: String, innerTextSeparator: String = "") throws -> JSContext {
        let (context, _) = try makeContext()
        try run(context, """
        const window = globalThis;
        window.top = window;
        window.parent = window;
        window.length = 0;
        const Node = { TEXT_NODE: 3, ELEMENT_NODE: 1 };
        const makeText = (text) => ({ nodeType: 3, textContent: text });
        const collectAll = (root, out = []) => {
          for (const c of root.childNodes || []) {
            if (c.nodeType === 1) { out.push(c); collectAll(c, out); }
          }
          return out;
        };
        const matchesSimple = (el, sel) => {
          sel = sel.trim();
          if (sel === '*') return true;
          if (sel.startsWith('#')) return el.getAttribute('id') === sel.slice(1);
          if (sel.startsWith('.')) return (el.getAttribute('class') || '').split(/\\s+/).includes(sel.slice(1));
          return el.tagName.toLowerCase() === sel.toLowerCase();
        };
        const makeEl = (tag, attrs = {}, children = [], extra = {}) => {
          const el = {
            nodeType: 1,
            tagName: tag.toUpperCase(),
            localName: tag.toLowerCase(),
            attrs,
            childNodes: children,
            children: children.filter(c => c.nodeType === 1),
            hidden: false,
            isConnected: true,
            get innerText() {
              return this.childNodes.map(c => c.nodeType === 3 ? c.textContent : c.innerText).join(\(JSLiteral.string(innerTextSeparator)));
            },
            get textContent() { return this.innerText; },
            getAttribute(k) { return Object.prototype.hasOwnProperty.call(this.attrs, k) ? this.attrs[k] : null; },
            hasAttribute(k) { return Object.prototype.hasOwnProperty.call(this.attrs, k); },
            getClientRects() { return this._hidden ? [] : [{ left: 10, top: 20, width: 120, height: 32 }]; },
            getBoundingClientRect() {
              if (this._rect) return this._rect;
              if (this._hidden) return { left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0 };
              return { left: 10, top: 20, right: 130, bottom: 52, width: 120, height: 32 };
            },
            querySelectorAll(sel) { return collectAll(this).filter(n => matchesSimple(n, sel)); },
            querySelector(sel) { return this.querySelectorAll(sel)[0] || null; },
            getRootNode() { return this._root || document; },
            ownerDocument: null,
            parentElement: null,
            ...extra,
          };
          for (const c of children) if (c.nodeType === 1) c.parentElement = el;
          return el;
        };
        const body = makeEl('body', {}, \(bodyElementsJS));
        const document = {
          body,
          documentElement: body,
          activeElement: null,
          defaultView: {
            getComputedStyle: (el) => ({
              display: el._display || 'block',
              visibility: el._visibility || 'visible',
              opacity: el._opacity || '1',
              cursor: el._cursor || 'auto',
            }),
          },
          getElementById(id) { return collectAll(body).find(n => n.getAttribute('id') === id) || null; },
          querySelectorAll(sel) { return collectAll(body).filter(n => matchesSimple(n, sel)); },
          querySelector(sel) { return this.querySelectorAll(sel)[0] || null; },
        };
        const attachDoc = (node, root = document) => {
          if (node.nodeType === 1) {
            node.ownerDocument = document;
            node._root = root;
            for (const c of node.childNodes || []) attachDoc(c, root);
            if (node.shadowRoot) {
              node.shadowRoot.querySelectorAll = (sel) => collectAll(node.shadowRoot).filter(n => matchesSimple(n, sel));
              node.shadowRoot.getElementById = (id) => collectAll(node.shadowRoot).find(n => n.getAttribute('id') === id) || null;
              for (const c of node.shadowRoot.childNodes || []) attachDoc(c, node.shadowRoot);
            }
          }
        };
        attachDoc(body);
        """)
        return context
    }

    /// Compiles `script` without running it. `asExpression` compiles it as `return <script>`.
    static func compiles(_ script: String, asExpression: Bool = false) throws -> Bool {
        let context = try #require(JSContext())
        context.setObject(asExpression ? "return " + script : script, forKeyedSubscript: "__source" as NSString)
        return context.evaluateScript("(() => { try { new Function(__source); return true; } catch { return false; } })()").toBool()
    }

    static func assertCompiles(_ script: String, asExpression: Bool = false,
                               sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(try compiles(script, asExpression: asExpression), "does not compile: \(script.prefix(200))", sourceLocation: sourceLocation)
    }

    /// Runs `script`, which returns JSON text, and decodes the object.
    static func evalJSON(_ context: JSContext, _ script: String) throws -> [String: Any] {
        let raw = try #require(try run(context, script)?.toString())
        return try #require(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
    }

    /// Settles the Promise `expression` returns: `{ ok: true, value }`, or `{ ok: false, name, message }` when it rejects.
    static func evalPromiseJSON(_ context: JSContext, _ expression: String) throws -> [String: Any] {
        try evalAsyncJSONString(context, """
        Promise.resolve().then(() => (\(expression)))
          .then((value) => JSON.stringify({ ok: true, value }))
          .catch((err) => JSON.stringify({ ok: false, name: err?.name || 'Error', message: err?.message || String(err) }))
        """)
    }

    /// Settles the Promise `expression` returns, whose value is JSON text, and decodes the object.
    /// JavaScriptCore drains microtasks before `evaluateScript` returns, so a Promise without timers is settled by then.
    static func evalAsyncJSONString(_ context: JSContext, _ expression: String) throws -> [String: Any] {
        var resolved: String?
        let capture: @convention(block) (String) -> Void = { resolved = $0 }
        context.setObject(capture, forKeyedSubscript: "__capture" as NSString)
        try run(context, "Promise.resolve(\(expression)).then(__capture)")
        let raw = try #require(resolved, "the promise did not settle")
        return try #require(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
    }
}
