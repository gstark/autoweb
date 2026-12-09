import Foundation

/// Per-workspace isolated clipboard state with origin-scoped reads.
///
/// Values written explicitly from the CLI (`setFromCLI`) have `origin == nil` and may be read by any origin in the
/// workspace. Values copied by a page during agent input (`setFromPage`) carry that page's origin and may only be read
/// back by same-origin pages, preventing cross-origin clipboard exfiltration.
public struct WorkspaceClipboard: Equatable, Sendable {
    /// Sentinel stored for page writes from an opaque origin (`null`, `data:`, `about:blank`, sandboxed iframes).
    /// Non-nil so opaque writes are never treated as unrestricted CLI writes, and never equal to any reader's origin.
    static let opaqueOrigin = "null"

    public private(set) var text: String?
    public private(set) var origin: String?

    public var isEmpty: Bool { text == nil }

    public init(text: String? = nil, origin: String? = nil) {
        guard let text else {
            self.text = nil
            self.origin = nil
            return
        }
        self.text = text
        self.origin = origin.map { Self.normalizeOrigin($0) ?? Self.opaqueOrigin }
    }

    /// Sets the workspace clipboard explicitly from the CLI (`autoweb clipboard set`), allowing any origin in this
    /// workspace to read it.
    public mutating func setFromCLI(_ text: String) {
        self.text = text
        self.origin = nil
    }

    /// Records text copied by a page during agent-driven input, restricting reads to that same origin.
    public mutating func setFromPage(_ text: String, origin: String) {
        self.text = text
        self.origin = Self.normalizeOrigin(origin) ?? Self.opaqueOrigin
    }

    /// Clears the workspace clipboard and its origin restriction.
    public mutating func clear() {
        self.text = nil
        self.origin = nil
    }

    /// Returns the stored text if the requesting origin is permitted to read it, or `nil` when empty or blocked.
    public func read(forOrigin origin: String) -> String? {
        guard let text else { return nil }
        guard let storedOrigin = self.origin else { return text }
        guard let normalized = Self.normalizeOrigin(origin) else { return nil }
        return storedOrigin == normalized ? text : nil
    }

    /// One-line summary for replies and event logs; redacts secrets before truncating so a secret spanning the cutoff
    /// cannot leak a prefix.
    public func summary(redactor: SecretRedactor? = nil) -> String {
        guard let text else { return "empty" }
        return Self.quoted(text, limit: 200, redactor: redactor)
    }

    /// Normalizes a web origin to `scheme://host[:port]` (omitting default ports), `"file://"` for file URLs, or `nil`
    /// for opaque/invalid origins (`""`, `"null"`, `data:`, `about:blank`).
    public static func normalizeOrigin(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != opaqueOrigin else { return nil }
        if trimmed.lowercased().hasPrefix("file://") { return "file://" }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme, !scheme.isEmpty,
              let host = components.host, !host.isEmpty else {
            return nil
        }
        return Address.webOrigin(scheme: scheme, host: host, port: components.port)
    }

    public static func quoted(_ text: String, limit: Int = 200, redactor: SecretRedactor? = nil) -> String {
        let safe = redactor?.hide(in: text) ?? text
        guard safe.count > limit else { return json(safe) }
        return json(String(safe.prefix(limit))) + "… (\(safe.count) characters)"
    }

    public static func json(_ text: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }
}

/// Decides whether a clipboard operation routes to the isolated workspace clipboard (`.workspace`) or the macOS system
/// pasteboard (`.system`).
///
/// Fails closed to `.workspace`: an operation reaches `NSPasteboard.general` only when human input occurred strictly
/// after the latest agent input and within the grace window. Agent clicks/copies never overwrite `NSPasteboard.general`.
public struct ClipboardRoutingPolicy: Equatable, Sendable {
    public enum Route: String, Equatable, Sendable {
        case workspace
        case system
    }

    /// Maximum seconds after human input during which clipboard operations route to `.system`.
    public static let defaultGrace: TimeInterval = 2.0

    public var grace: TimeInterval

    public init(grace: TimeInterval = Self.defaultGrace) {
        self.grace = grace
    }

    public func decide(
        lastAgentInputAt: Date,
        lastHumanInputAt: Date,
        now: Date = Date()
    ) -> Route {
        Self.decide(
            lastAgentInputAt: lastAgentInputAt,
            lastHumanInputAt: lastHumanInputAt,
            now: now,
            grace: grace
        )
    }

    public static func decide(
        lastAgentInputAt: Date,
        lastHumanInputAt: Date,
        now: Date = Date(),
        grace: TimeInterval = defaultGrace
    ) -> Route {
        guard grace > 0 else { return .workspace }
        guard lastHumanInputAt > lastAgentInputAt else { return .workspace }
        let elapsed = now.timeIntervalSince(lastHumanInputAt)
        guard elapsed >= 0, elapsed < grace else { return .workspace }
        return .system
    }
}

/// Page-world JavaScript injected via CDP `Page.addScriptToEvaluateOnNewDocument` to intercept clipboard APIs and
/// events, routing agent-driven operations through a CDP `Runtime.addBinding` channel instead of `NSPasteboard.general`.
public enum ClipboardScripts: Equatable, Sendable {
    public static let defaultBindingName = "__autowebClipboard"

    /// Name of the page-side resolver function called by the host to complete a pending binding call.
    public static func replyFunctionName(bindingName: String = defaultBindingName) -> String {
        "\(bindingName)Reply"
    }

    /// Name of the page-side controller object exposing `setMode('workspace' | 'system')` and `getMode()`.
    public static func controllerName(bindingName: String = defaultBindingName) -> String {
        "\(bindingName)Control"
    }

    /// Returns a self-contained, idempotent IIFE that hooks `navigator.clipboard.writeText`, `readText`, `write`,
    /// `read`, `Document.prototype.execCommand('copy'/'cut')`, and `copy`/`cut`/`paste` events.
    public static func hookScript(bindingName: String = defaultBindingName) -> String {
        let encodedBinding = WorkspaceClipboard.json(bindingName)
        return """
        (() => {
          const BINDING_NAME = \(encodedBinding);
          const REPLY_NAME = BINDING_NAME + 'Reply';
          const CONTROL_NAME = BINDING_NAME + 'Control';
          const GUARD_KEY = '__autowebClipboardHooked:' + BINDING_NAME;
          if (globalThis[GUARD_KEY]) return;
          Object.defineProperty(globalThis, GUARD_KEY, { value: true });

          let mode = 'workspace';
          let nextId = 1;
          const pending = new Map();
          const syntheticEvents = new WeakSet();
          const capturedDataTransfers = new WeakMap();

          const makeError = (message, name) => {
            if (typeof DOMException === 'function') {
              try { return new DOMException(message, name); } catch {}
            }
            const err = new Error(message);
            err.name = name;
            return err;
          };

          const denied = () => makeError(
            'The request is not allowed by the user agent or the platform in the current context, possibly because the user denied permission.',
            'NotAllowedError'
          );

          const currentOrigin = () => {
            try {
              if (typeof location !== 'undefined' && location && typeof location.origin === 'string') {
                return location.origin;
              }
            } catch {}
            return 'null';
          };

          const getBinding = () => {
            const fn = globalThis[BINDING_NAME];
            return typeof fn === 'function' ? fn : null;
          };

          const parseResponse = (raw) => {
            if (typeof raw === 'string') {
              try { return JSON.parse(raw); } catch { return raw; }
            }
            return raw;
          };

          const isDenied = (res) => res === 'denied' || (res && typeof res === 'object' && (res.ok === false || res.denied === true));
          const isPassthrough = (res) => res && typeof res === 'object' && res.route === 'system' && res.passthrough === true;

          Object.defineProperty(globalThis, REPLY_NAME, {
            value: (id, raw) => {
              const entry = pending.get(id);
              if (!entry) return false;
              pending.delete(id);
              entry.resolve(parseResponse(raw));
              return true;
            },
            configurable: true,
          });

          Object.defineProperty(globalThis, CONTROL_NAME, {
            value: {
              setMode(next) {
                mode = next === 'system' ? 'system' : 'workspace';
              },
              getMode() {
                return mode;
              },
            },
            configurable: true,
          });

          const callBinding = (payload) => {
            const binding = getBinding();
            if (!binding) return Promise.reject(denied());
            const id = nextId++;
            const message = JSON.stringify({ id, origin: currentOrigin(), ...payload });
            return new Promise((resolve, reject) => {
              pending.set(id, { resolve, reject });
              try {
                const immediate = binding(message);
                if (immediate !== undefined) {
                  pending.delete(id);
                  Promise.resolve(immediate).then((val) => resolve(parseResponse(val)), reject);
                }
              } catch (err) {
                pending.delete(id);
                reject(err);
              }
            });
          };

          const encodeBase64 = (bytes) => {
            if (typeof btoa === 'function') {
              let s = '';
              for (let i = 0; i < bytes.length; i += 32768) {
                s += String.fromCharCode(...bytes.subarray(i, i + 32768));
              }
              return btoa(s);
            }
            const chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
            let out = '';
            for (let i = 0; i < bytes.length; i += 3) {
              const a = bytes[i];
              const b = i + 1 < bytes.length ? bytes[i + 1] : 0;
              const c = i + 2 < bytes.length ? bytes[i + 2] : 0;
              const n = (a << 16) | (b << 8) | c;
              out += chars[(n >> 18) & 63]
                + chars[(n >> 12) & 63]
                + (i + 1 < bytes.length ? chars[(n >> 6) & 63] : '=')
                + (i + 2 < bytes.length ? chars[n & 63] : '=');
            }
            return out;
          };

          const decodeBase64 = (str) => {
            if (typeof atob === 'function') {
              return Uint8Array.from(atob(str), (c) => c.charCodeAt(0));
            }
            const chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
            const clean = String(str).replace(/=+$/, '');
            const out = new Uint8Array(Math.floor((clean.length * 3) / 4));
            let o = 0;
            for (let i = 0; i < clean.length; i += 4) {
              const a = chars.indexOf(clean[i]);
              const b = chars.indexOf(clean[i + 1]);
              const c = i + 2 < clean.length ? chars.indexOf(clean[i + 2]) : 0;
              const d = i + 3 < clean.length ? chars.indexOf(clean[i + 3]) : 0;
              const n = (a << 18) | (b << 12) | (c << 6) | d;
              if (o < out.length) out[o++] = (n >> 16) & 255;
              if (o < out.length) out[o++] = (n >> 8) & 255;
              if (o < out.length) out[o++] = n & 255;
            }
            return out;
          };

          const blobToBase64 = async (blob) => {
            const bytes = new Uint8Array(await blob.arrayBuffer());
            return encodeBase64(bytes);
          };

          const extractItemsFromResponse = (res) => {
            if (res && typeof res === 'object' && Array.isArray(res.items)) return res.items;
            if (res && typeof res === 'object' && typeof res.text === 'string') return [['text/plain', res.text, false]];
            if (typeof res === 'string') return [['text/plain', res, false]];
            return [];
          };

          const hookClipboardObject = (target) => {
            if (!target) return;
            const origWriteText = typeof target.writeText === 'function' ? target.writeText : null;
            const origReadText = typeof target.readText === 'function' ? target.readText : null;
            const origWrite = typeof target.write === 'function' ? target.write : null;
            const origRead = typeof target.read === 'function' ? target.read : null;

            target.writeText = function (text) {
              if (!arguments.length) return Promise.reject(new TypeError('Not enough arguments'));
              const str = String(text);
              return callBinding({ op: 'write', text: str, items: [['text/plain', str, false]] }).then((res) => {
                if (isPassthrough(res) && origWriteText) return origWriteText.call(this, str);
                if (isDenied(res)) throw denied();
              });
            };

            target.write = function (items) {
              if (!items || typeof items[Symbol.iterator] !== 'function') {
                return Promise.reject(new TypeError('Argument 1 must be a sequence of ClipboardItem'));
              }
              return (async () => {
                const list = Array.from(items);
                const out = [];
                const first = list[0];
                if (first && first.types) {
                  for (const type of first.types) {
                    const blob = await first.getType(type);
                    if (type.startsWith('text/')) {
                      const textVal = typeof blob.text === 'function' ? await blob.text() : String(blob);
                      out.push([type, textVal, false]);
                    } else {
                      out.push([type, await blobToBase64(blob), true]);
                    }
                  }
                }
                const plain = out.find((i) => i[0] === 'text/plain')?.[1] ?? null;
                const res = await callBinding({ op: 'write', text: plain, items: out });
                if (isPassthrough(res) && origWrite) return origWrite.call(this, list);
                if (isDenied(res)) throw denied();
              })();
            };

            target.readText = async function () {
              const res = await callBinding({ op: 'read' });
              if (isPassthrough(res) && origReadText) return origReadText.call(this);
              if (isDenied(res)) throw denied();
              if (typeof res === 'string') return res;
              if (res && typeof res === 'object') {
                if (typeof res.text === 'string') return res.text;
                if (Array.isArray(res.items)) return res.items.find((i) => i[0] === 'text/plain')?.[1] ?? '';
              }
              return '';
            };

            target.read = async function () {
              const res = await callBinding({ op: 'read' });
              if (isPassthrough(res) && origRead) return origRead.call(this);
              if (isDenied(res)) throw denied();
              const items = extractItemsFromResponse(res);
              if (!items.length) return [];
              const parts = {};
              for (const [type, value, binary] of items) {
                const payload = binary ? decodeBase64(value) : value;
                if (typeof Blob === 'function') {
                  parts[type] = new Blob([payload], { type });
                } else {
                  parts[type] = {
                    type,
                    text: async () => (binary ? '' : String(value)),
                    arrayBuffer: async () => (binary ? payload.buffer : new Uint8Array().buffer),
                  };
                }
              }
              if (typeof ClipboardItem === 'function') return [new ClipboardItem(parts)];
              return [{ types: Object.keys(parts), getType: async (t) => parts[t] }];
            };
          };

          const hookedTargets = new Set();
          if (typeof Clipboard === 'function' && Clipboard.prototype) {
            hookClipboardObject(Clipboard.prototype);
            hookedTargets.add(Clipboard.prototype);
          }
          if (typeof navigator !== 'undefined' && navigator && navigator.clipboard) {
            const clip = navigator.clipboard;
            const hasOwn = ['writeText', 'readText', 'write', 'read'].some((k) =>
              Object.prototype.hasOwnProperty.call(clip, k)
            );
            if (!hookedTargets.size || hasOwn) {
              hookClipboardObject(clip);
            }
          }

          if (typeof DataTransfer === 'function' && DataTransfer.prototype && typeof DataTransfer.prototype.setData === 'function') {
            const origSetData = DataTransfer.prototype.setData;
            const origClearData = typeof DataTransfer.prototype.clearData === 'function' ? DataTransfer.prototype.clearData : null;
            DataTransfer.prototype.setData = function (format, data) {
              let map = capturedDataTransfers.get(this);
              if (!map) {
                map = new Map();
                capturedDataTransfers.set(this, map);
              }
              map.set(String(format).toLowerCase(), String(data));
              return origSetData.call(this, format, data);
            };
            if (origClearData) {
              DataTransfer.prototype.clearData = function (format) {
                const map = capturedDataTransfers.get(this);
                if (map) {
                  if (format === undefined) map.clear();
                  else map.delete(String(format).toLowerCase());
                }
                return origClearData.call(this, format);
              };
            }
          }

          const focusedElement = () => {
            if (typeof document === 'undefined' || !document) return null;
            let el = document.activeElement || null;
            while (el && el.shadowRoot && el.shadowRoot.activeElement) {
              el = el.shadowRoot.activeElement;
            }
            return el;
          };

          const isTextInput = (el) => {
            if (!el) return false;
            if (typeof HTMLInputElement === 'function' && el instanceof HTMLInputElement) return true;
            if (typeof HTMLTextAreaElement === 'function' && el instanceof HTMLTextAreaElement) return true;
            const tag = typeof el.tagName === 'string' ? el.tagName.toUpperCase() : '';
            return tag === 'INPUT' || tag === 'TEXTAREA';
          };

          const isPasswordInput = (el) => {
            if (!el) return false;
            const tag = typeof el.tagName === 'string' ? el.tagName.toUpperCase() : '';
            return tag === 'INPUT' && String(el.type || '').toLowerCase() === 'password';
          };

          const readSelectionItems = (targetEl) => {
            if (isPasswordInput(targetEl)) return [];
            if (
              isTextInput(targetEl)
              && typeof targetEl.value === 'string'
              && typeof targetEl.selectionStart === 'number'
              && typeof targetEl.selectionEnd === 'number'
              && targetEl.selectionEnd > targetEl.selectionStart
            ) {
              return [['text/plain', targetEl.value.slice(targetEl.selectionStart, targetEl.selectionEnd), false]];
            }
            const sel = typeof getSelection === 'function' ? getSelection() : null;
            const text = sel ? String(sel) : '';
            if (!text) return [];
            const items = [['text/plain', text, false]];
            if (
              typeof document !== 'undefined'
              && document
              && typeof document.createElement === 'function'
              && sel
              && !sel.isCollapsed
              && sel.rangeCount > 0
            ) {
              try {
                const box = document.createElement('div');
                box.append(sel.getRangeAt(0).cloneContents());
                if (box.innerHTML) items.push(['text/html', box.innerHTML, false]);
              } catch {}
            }
            return items;
          };

          const readEventItems = (event, targetEl) => {
            const dt = event && event.clipboardData;
            const captured = dt ? capturedDataTransfers.get(dt) : null;
            if (captured && captured.size > 0) {
              return Array.from(captured.entries()).map(([type, value]) => [type, value, false]);
            }
            if (dt && Array.isArray(dt.types) && typeof dt.getData === 'function') {
              const fromDt = [];
              for (const type of dt.types) {
                if (type === 'Files') continue;
                const val = dt.getData(type);
                if (val !== undefined && val !== '') fromDt.push([String(type).toLowerCase(), String(val), false]);
              }
              if (fromDt.length > 0) return fromDt;
            }
            if (event && event.defaultPrevented) return [];
            return readSelectionItems(targetEl);
          };

          const origExecCommand = (typeof Document === 'function' && Document.prototype && typeof Document.prototype.execCommand === 'function')
            ? Document.prototype.execCommand
            : (typeof document !== 'undefined' && document && typeof document.execCommand === 'function' ? document.execCommand : null);

          const deleteSelection = (targetEl) => {
            if (!targetEl) return;
            if (
              isTextInput(targetEl)
              && !targetEl.readOnly
              && !targetEl.disabled
              && typeof targetEl.value === 'string'
              && typeof targetEl.selectionStart === 'number'
              && typeof targetEl.selectionEnd === 'number'
            ) {
              const start = targetEl.selectionStart;
              const end = targetEl.selectionEnd;
              if (end > start) {
                targetEl.value = targetEl.value.slice(0, start) + targetEl.value.slice(end);
                targetEl.selectionStart = targetEl.selectionEnd = start;
              }
              return;
            }
            if (targetEl.isContentEditable && origExecCommand && typeof document !== 'undefined' && document) {
              try { origExecCommand.call(document, 'delete'); } catch {}
            }
          };

          const insertPastedText = (targetEl, text) => {
            if (typeof text !== 'string') return false;
            if (origExecCommand && typeof document !== 'undefined' && document) {
              try {
                if (origExecCommand.call(document, 'insertText', false, text)) return true;
              } catch {}
            }
            if (isTextInput(targetEl) && !targetEl.readOnly && !targetEl.disabled && typeof targetEl.value === 'string') {
              const start = typeof targetEl.selectionStart === 'number' ? targetEl.selectionStart : targetEl.value.length;
              const end = typeof targetEl.selectionEnd === 'number' ? targetEl.selectionEnd : start;
              targetEl.value = targetEl.value.slice(0, start) + text + targetEl.value.slice(end);
              targetEl.selectionStart = targetEl.selectionEnd = start + text.length;
              return true;
            }
            return false;
          };

          const eventHost = (typeof document !== 'undefined' && document && typeof document.addEventListener === 'function')
            ? document
            : (typeof globalThis.addEventListener === 'function' ? globalThis : null);

          if (eventHost) {
            const handleCopyOrCut = (e) => {
              if (syntheticEvents.has(e)) return;
              if (mode === 'system') return;
              const targetEl = e.target || focusedElement() || (typeof document !== 'undefined' ? document.body : null);
              const wasPrevented = Boolean(e.defaultPrevented);
              const items = readEventItems(e, targetEl);
              if (typeof e.preventDefault === 'function') e.preventDefault();
              if (e.clipboardData && typeof e.clipboardData.clearData === 'function') {
                try { e.clipboardData.clearData(); } catch {}
              }
              if (e.type === 'cut' && !wasPrevented) {
                deleteSelection(targetEl);
              }
              if (items.length > 0) {
                const plain = items.find((i) => i[0] === 'text/plain')?.[1] ?? null;
                callBinding({ op: 'write', event: e.type, text: plain, items }).catch(() => {});
              }
            };

            eventHost.addEventListener('copy', handleCopyOrCut, false);
            eventHost.addEventListener('cut', handleCopyOrCut, false);

            eventHost.addEventListener('paste', (e) => {
              if (syntheticEvents.has(e)) return;
              if (mode === 'system') return;
              if (typeof e.preventDefault === 'function') e.preventDefault();
              if (typeof e.stopImmediatePropagation === 'function') e.stopImmediatePropagation();
              const targetEl = e.target || focusedElement() || (typeof document !== 'undefined' ? document.body : null);
              callBinding({ op: 'read', event: 'paste' }).then((res) => {
                if (isDenied(res)) return;
                const items = extractItemsFromResponse(res);
                const plain = items.find((i) => i[0] === 'text/plain')?.[1] ?? null;
                if (!targetEl) return;
                let data = null;
                if (typeof DataTransfer === 'function') {
                  data = new DataTransfer();
                  for (const [type, value, binary] of items) {
                    if (!binary) data.setData(type, value);
                  }
                } else {
                  const map = new Map();
                  for (const [type, value, binary] of items) {
                    if (!binary) map.set(type, value);
                  }
                  data = { types: Array.from(map.keys()), getData: (t) => map.get(t) ?? '' };
                }
                let synthetic = null;
                if (typeof ClipboardEvent === 'function') {
                  synthetic = new ClipboardEvent('paste', { clipboardData: data, bubbles: true, cancelable: true, composed: true });
                } else {
                  synthetic = { type: 'paste', clipboardData: data, defaultPrevented: false, preventDefault() { this.defaultPrevented = true; } };
                }
                syntheticEvents.add(synthetic);
                if (typeof targetEl.dispatchEvent === 'function') {
                  targetEl.dispatchEvent(synthetic);
                }
                if (!synthetic.defaultPrevented && plain !== null) {
                  insertPastedText(targetEl, plain);
                }
              }).catch(() => {});
            }, true);
          }

          const hookExecCommandOn = (target) => {
            if (!target || typeof target.execCommand !== 'function') return;
            const orig = target.execCommand;
            target.execCommand = function (command, ...rest) {
              const name = String(command).toLowerCase();
              if (name !== 'copy' && name !== 'cut') {
                return orig.call(this, command, ...rest);
              }
              if (mode === 'system') {
                return orig.call(this, command, ...rest);
              }
              const targetEl = focusedElement() || (typeof document !== 'undefined' ? document.body || document.documentElement : null);
              let data = null;
              if (typeof DataTransfer === 'function') {
                data = new DataTransfer();
              } else {
                const map = new Map();
                data = {
                  get types() { return Array.from(map.keys()); },
                  setData(t, v) { map.set(String(t).toLowerCase(), String(v)); },
                  getData(t) { return map.get(String(t).toLowerCase()) ?? ''; },
                  clearData() { map.clear(); },
                };
              }
              let ev = null;
              if (typeof ClipboardEvent === 'function') {
                ev = new ClipboardEvent(name, { clipboardData: data, bubbles: true, cancelable: true, composed: true });
              } else {
                ev = { type: name, target: targetEl, clipboardData: data, defaultPrevented: false, preventDefault() { this.defaultPrevented = true; } };
              }
              syntheticEvents.add(ev);
              if (targetEl && typeof targetEl.dispatchEvent === 'function') {
                targetEl.dispatchEvent(ev);
              }
              const items = readEventItems(ev, targetEl);
              if (name === 'cut' && !ev.defaultPrevented) {
                deleteSelection(targetEl);
              }
              if (items.length > 0) {
                const plain = items.find((i) => i[0] === 'text/plain')?.[1] ?? null;
                callBinding({ op: 'write', event: name, text: plain, items }).catch(() => {});
              }
              return true;
            };
          };

          if (typeof Document === 'function' && Document.prototype && typeof Document.prototype.execCommand === 'function') {
            hookExecCommandOn(Document.prototype);
          } else if (typeof document !== 'undefined' && document && typeof document.execCommand === 'function') {
            hookExecCommandOn(document);
          }
        })();
        """
    }
}
