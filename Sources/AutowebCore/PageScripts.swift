import Foundation

/// JavaScript sources evaluated in Chromium frames via CDP (`Runtime.evaluate`).
/// State lives in `window.__autoweb` (per-frame persistent `[ref=eN]` registry and monotonic counter).
public enum PageScripts {
    public static let emptyTarget = TargetSelector.emptyTarget

    /// Default line cap for YAML accessibility snapshots.
    public static let maxSnapshotLines = Output.defaultSnapshotLines

    /// Largest consecutive integer IEEE-754 doubles represent exactly (`2^53 - 1`).
    public static let maxSafeInteger = (1 << 53) - 1

    /// Maximum new refs a single snapshot call may issue before capping.
    public static let defaultMaxRefStep = 500_000

    /// Encodes a Swift string as a safe JavaScript string literal.
    public static func jsString(_ value: String) -> String {
        JSLiteral.string(value)
    }

    /// This frame's path in the frame tree: indexes into `window.frames` from the top, or null when a parent cannot see it.
    private static let framePathFunction = """
    const framePath = (w) => {
      const path = [];
      for (; w !== w.parent; w = w.parent) {
        let i = 0;
        while (i < w.parent.length && w.parent[i] !== w) i++;
        if (i === w.parent.length) return null;
        path.unshift(i);
      }
      return path;
    };
    """

    /// Shared `window.__autoweb` ref registry, role/name calculation, shadow DOM / same-origin iframe traversal,
    /// and strict target resolution. `find` takes a `TargetSelector` as JSON, or a snapshot ref string.
    /// Expects `refSeed` (number) and `framePrefix` (string) in scope.
    public static let core = """
    const W = window.__autoweb || (window.__autoweb = { refs: new Map(), ids: new WeakMap(), next: 0, doc: Math.random().toString(36).slice(2) });
    if (Number.isSafeInteger(refSeed) && refSeed > W.next) W.next = refSeed;
    const prefix = typeof framePrefix === 'string' ? framePrefix : '';
    const refOf = (el) => {
      let ref = W.ids.get(el);
      if (!ref) {
        ref = `${prefix}e${++W.next}`;
        W.ids.set(el, ref);
        W.refs.set(ref, new WeakRef(el));
      }
      return ref;
    };
    const clean = (s) => { const t = (s || '').replace(/\\s+/g, ' ').trim(); return t.length > 120 ? t.slice(0, 119) + '…' : t; };
    const roleOf = (el) => {
      const explicit = (el.getAttribute('role') || '').trim().toLowerCase();
      if (explicit === 'presentation' || explicit === 'none') return null;
      if (explicit && explicit.length <= 40 && /^[a-z-]+$/.test(explicit)) return explicit;
      const tag = el.tagName.toLowerCase();
      if (tag === 'a' && el.hasAttribute('href')) return 'link';
      if (tag === 'button' || tag === 'summary') return 'button';
      if (tag === 'select') return 'combobox';
      if (tag === 'textarea') return 'textbox';
      if (tag === 'input') {
        const type = (el.getAttribute('type') || 'text').toLowerCase();
        if (type === 'hidden') return null;
        return { checkbox: 'checkbox', radio: 'radio', submit: 'button', button: 'button', reset: 'button', image: 'button', range: 'slider', search: 'searchbox', file: 'button' }[type] || 'textbox';
      }
      if (/^h[1-6]$/.test(tag)) return 'heading';
      if (tag === 'img') return 'img';
      if (['nav', 'main', 'form', 'dialog', 'ul', 'ol', 'table'].includes(tag)) return { nav: 'navigation', ul: 'list', ol: 'list' }[tag] || tag;
      if (tag === 'li') return 'listitem';
      if (tag === 'tr') return 'row';
      if (tag === 'td') return 'cell';
      if (tag === 'th') return el.getAttribute('scope') === 'row' ? 'rowheader' : 'columnheader';
      if (tag === 'iframe' || tag === 'frame') return 'iframe';
      if (el.isContentEditable && !el.parentElement?.isContentEditable) return 'textbox';
      return null;
    };
    const fromContent = new Set(['link', 'button', 'heading', 'checkbox', 'radio', 'switch', 'tab', 'menuitem', 'option', 'listitem', 'cell', 'generic',
      'gridcell', 'columnheader', 'rowheader', 'row']);
    // aria-labelledby speaks its label even when the label is hidden (ARIA); content text skips what the page hides.
    const spoken = (n, skipHidden = false) => {
      if (n.nodeType === 3) return n.textContent;
      if (n.nodeType !== 1 || n.getAttribute('aria-hidden') === 'true') return '';
      if (skipHidden) {
        if (['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE'].includes(n.tagName)) return '';
        const style = n.ownerDocument.defaultView.getComputedStyle(n);
        if (style.display === 'none' || style.visibility === 'hidden') return '';
      }
      return [...n.childNodes].map(c => spoken(c, skipHidden)).join(' ');
    };
    const shownText = (el) => spoken(el, true);
    const labelMaps = new Map();
    const labelOf = (el) => {
      if (!('labels' in el)) return null;
      const root = el.getRootNode();
      let map = labelMaps.get(root);
      if (!map) {
        map = new Map();
        for (const label of root.querySelectorAll?.('label') ?? []) { const control = label.control; if (control && !map.has(control)) map.set(control, label); }
        labelMaps.set(root, map);
      }
      return map.get(el) ?? null;
    };
    const nameOf = (el, role = roleOf(el)) => {
      const root = el.getRootNode();
      const labelledBy = (el.getAttribute('aria-labelledby') || '').split(/\\s+/)
        .map(id => id && root.getElementById?.(id) || el.ownerDocument.getElementById(id)).filter(Boolean).map(n => spoken(n)).join(' ');
      const button = el.tagName === 'INPUT' && ['submit', 'button', 'reset'].includes(el.type);
      return clean(
        labelledBy || el.getAttribute('aria-label') || labelOf(el)?.innerText || el.getAttribute('alt') ||
        (button ? el.value : '') || (fromContent.has(role) && !['INPUT', 'TEXTAREA', 'SELECT'].includes(el.tagName) ? shownText(el) : '') ||
        (fromContent.has(role) ? el.querySelector?.('img[alt]')?.getAttribute('alt') : '') ||
        el.getAttribute('title') || el.getAttribute('placeholder') || ''
      );
    };
    const visible = (el) => el.getClientRects().length > 0 && el.ownerDocument.defaultView.getComputedStyle(el).visibility !== 'hidden';
    const all = function* (root) {
      for (const el of root.querySelectorAll('*')) {
        yield el;
        if (el.shadowRoot) yield* all(el.shadowRoot);
        if (el.tagName === 'IFRAME' || el.tagName === 'FRAME') { let doc = null; try { doc = el.contentDocument; } catch {} if (doc) yield* all(doc); }
      }
    };
    const css = (selector) => {
      const found = [...document.querySelectorAll(selector)];
      if (found.some(visible)) return found;
      for (const el of all(document)) {
        let root = el.shadowRoot;
        if (!root && (el.tagName === 'IFRAME' || el.tagName === 'FRAME')) { try { root = el.contentDocument; } catch {} }
        if (root) for (const match of root.querySelectorAll(selector)) found.push(match);
      }
      return found;
    };
    const levelOf = (el) => {
      if (/^H[1-6]$/.test(el.tagName)) return +el.tagName[1];
      const n = parseInt(el.getAttribute('aria-level'), 10);
      return n >= 1 && n <= 99 ? n : 2;
    };
    const matchesOf = (sel) => {
      if (sel.kind === 'role') {
        const name = sel.name?.toLowerCase().replace(/…$/, '');
        return [...all(document)].filter(el => roleOf(el) === sel.role && visible(el) && (name === undefined || nameOf(el).toLowerCase().includes(name))
          && (sel.level === undefined || levelOf(el) === sel.level));
      }
      const whole = (s) => (s || '').replace(/\\s+/g, ' ').trim();
      const exact = sel.exact, text = exact ? whole(sel.value) : whole(sel.value).toLowerCase();
      const has = (el) => {
        if (!(el.textContent || '').toLowerCase().includes(exact ? text.toLowerCase() : text)) return false;
        const t = whole(el.innerText);
        return exact ? t === text : t.toLowerCase().includes(text);
      };
      return [...all(document)].filter(el => !['SCRIPT', 'STYLE', 'HEAD', 'TITLE'].includes(el.tagName) && has(el) && visible(el) && ![...el.children].some(has));
    };
    const candidateOf = (el, nthIndex) => {
      const role = roleOf(el) || el.tagName.toLowerCase();
      const name = nameOf(el) || clean(el.innerText).slice(0, 40);
      const ref = refOf(el);
      const lbl = `${role} ${JSON.stringify(name)}${role === 'heading' ? ` [level=${levelOf(el)}]` : ''} [ref=${ref}]`;
      return nthIndex === undefined ? { ref, role, name, label: lbl } : { ref, role, name, label: lbl, nth: nthIndex };
    };
    const label = (el) => candidateOf(el).label;
    const list = (els) => els.slice(0, 5).map(label).join('; ') + (els.length > 5 ? `; and ${els.length - 5} more` : '');
    const urlHint = (selector) => {
      const m = /\\[\\s*(href|src|action|formaction)\\s*([\\^$*]?=)\\s*(?:"([^"]*)"|'([^']*)'|([^\\]\\s]+))\\s*\\]/i.exec(selector);
      if (!m) return '';
      const attr = m[1].toLowerCase(), op = m[2], value = m[3] ?? m[4] ?? m[5];
      if (!/:\\/\\/[^/]/.test(value)) return '';
      const prop = { href: 'href', src: 'src', action: 'action', formaction: 'formAction' }[attr];
      const hit = (url) => typeof url === 'string' && (op === '=' ? url === value : op === '^=' ? url.startsWith(value) : op === '$=' ? url.endsWith(value) : url.includes(value));
      let els = [];
      try { els = [...document.querySelectorAll(selector.slice(0, m.index) + `[${attr}]` + selector.slice(m.index + m[0].length))]; } catch { return ''; }
      els = els.filter(el => hit(el[prop]));
      if (!els.length) return '';
      return `; CSS matches ${attr} as the page writes it (${JSON.stringify(els[0].getAttribute(attr))}), not the resolved URL: ${list(els)}`;
    };
    const baseLabel = (sel) => sel.kind === 'ref' ? sel.ref : sel.kind === 'css' ? sel.selector
      : sel.kind === 'text' ? `text=${sel.exact ? JSON.stringify(sel.value) : sel.value}`
      : `role=${sel.role}${sel.name === undefined ? '' : `[name=${JSON.stringify(sel.name)}]`}${sel.level === undefined ? '' : `[level=${sel.level}]`}`;
    const labelOfSelector = (sel) => baseLabel(sel) + (sel.nth === undefined ? '' : ` >> nth=${sel.nth}`);
    const findRef = (ref) => {
      const el = W.refs.get(ref)?.deref();
      return el && el.isConnected && el.ownerDocument.defaultView ? el : null;
    };
    // A string is a snapshot ref (input bodies pass the ref `locate` returned); anything else is a parsed TargetSelector.
    const findDetailed = (sel) => {
      if (typeof sel === 'string') sel = { kind: 'ref', ref: sel };
      const target = labelOfSelector(sel);
      if (sel.nth !== undefined) {
        const ref = sel.kind === 'ref' ? findRef(sel.ref) : null;
        const els = sel.kind === 'ref' ? (ref ? [ref] : []) : sel.kind === 'css' ? css(sel.selector) : matchesOf(sel);
        const el = els.at(sel.nth);
        if (!el) return { ok: false, error: `no visible element matches ${target}: ${baseLabel(sel)} matches ${els.length}`, candidates: [] };
        return { ok: true, el };
      }
      if (sel.kind === 'ref') {
        const el = findRef(sel.ref);
        if (!el) return { ok: false, error: `ref ${sel.ref} not found: the page changed; take a new snapshot`, candidates: [] };
        return { ok: true, el };
      }
      if (sel.kind === 'css') {
        const els = css(sel.selector), shown = els.filter(visible);
        if (!els.length) return { ok: false, error: `no element matches ${target}` + urlHint(sel.selector), candidates: [] };
        if (shown.length > 1) {
          const allShown = els.length === shown.length;
          const candidates = shown.slice(0, 5).map(el => candidateOf(el, allShown ? undefined : els.indexOf(el)));
          const named = allShown ? list(shown)
            : shown.slice(0, 5).map(el => `${label(el)} (nth=${els.indexOf(el)})`).join('; ') + (shown.length > 5 ? `; and ${shown.length - 5} more` : '');
          return {
            ok: false,
            error: `${target} matches ${shown.length} elements: ${named}. Be more specific, use a ref from snapshot, or add >> nth=${allShown ? 0 : 'N as listed'}`,
            candidates,
          };
        }
        return { ok: true, el: shown[0] ?? els[0] };
      }
      const matches = matchesOf(sel);
      if (matches.length === 0) {
        const role = sel.kind === 'role' ? sel.role : undefined;
        const near = role ? [...all(document)].filter(el => roleOf(el) === role && visible(el)) : [];
        return {
          ok: false,
          error: `no visible element matches ${target}` + (near.length ? `; visible ${role}s: ${list(near)}` : ''),
          candidates: near.slice(0, 5).map(el => candidateOf(el)),
        };
      }
      if (matches.length > 1) {
        return {
          ok: false,
          error: `${target} matches ${matches.length} elements: ${list(matches)}. Be more specific, use a ref from snapshot, or add >> nth=0`,
          candidates: matches.slice(0, 5).map(el => candidateOf(el)),
        };
      }
      return { ok: true, el: matches[0] };
    };
    const find = (target) => {
      const res = findDetailed(target);
      if (!res.ok) throw new Error(res.error);
      return res.el;
    };
    \(framePathFunction)
    const rectOf = (el) => {
      const r = el.getBoundingClientRect ? el.getBoundingClientRect() : { left: 0, top: 0, width: 0, height: 0 };
      let x = r.left, y = r.top;
      for (let w = el.ownerDocument.defaultView; w && w.frameElement; w = w.parent) {
        const f = w.frameElement.getBoundingClientRect();
        x += f.left + w.frameElement.clientLeft;
        y += f.top + w.frameElement.clientTop;
      }
      return { x, y, width: r.width, height: r.height, local: r };
    };
    """

    /// Function body for the YAML accessibility snapshot (expects `target`, `limit`, `refSeed`, `framePrefix`).
    public static let snapshotBody = core + """
    const root = target ? find(target) : null;
    for (const [ref, weak] of W.refs) if (!weak.deref()) W.refs.delete(ref);
    const lines = [], frames = [], shown = [];
    let truncated = false, refCapped = false;
    const maxNewRefs = \(defaultMaxRefStep);
    const refLimit = Math.min(\(maxSafeInteger), (Number.isSafeInteger(refSeed) && refSeed >= 0 ? refSeed : W.next) + maxNewRefs);
    const canRef = (el) => W.ids.has(el) || W.next < refLimit;
    const skip = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'svg', 'HEAD']);
    const leaf = new Set(['link', 'button', 'textbox', 'searchbox', 'combobox', 'checkbox', 'radio', 'slider', 'heading', 'img', 'switch', 'tab', 'menuitem', 'option',
      'cell', 'gridcell', 'columnheader', 'rowheader', 'generic']);
    const emit = (line) => {
      if (limit && lines.length >= limit) { truncated = true; return false; }
      lines.push(line.replace(/[\\r\\n\\u2028\\u2029]+/g, ' '));
      return true;
    };
    const childrenOf = (node) => {
      if (node.shadowRoot) return node.shadowRoot.childNodes;
      if (node.tagName === 'SLOT') {
        const assigned = node.assignedNodes({ flatten: true });
        return assigned.length ? assigned : node.childNodes;
      }
      if (node.tagName === 'IFRAME' || node.tagName === 'FRAME') {
        let body = null;
        try { body = node.contentDocument?.body; } catch {}
        return body ? [body] : [];
      }
      return node.childNodes;
    };
    const isCrossFrame = (node) => {
      if (!['IFRAME', 'FRAME'].includes(node.tagName) || !node.contentWindow) return false;
      try { return !node.contentDocument; } catch { return true; }
    };
    const crossFrame = (node, depth) => {
      if (!isCrossFrame(node)) return false;
      const path = framePath(node.contentWindow);
      if (!path) return true;
      if (!canRef(node)) { truncated = true; refCapped = true; return true; }
      if (emit(`${'  '.repeat(depth)}\\u0001${frames.length}`)) {
        const ref = refOf(node);
        frames.push({ path, ref, src: node.getAttribute('src') || '', name: node.getAttribute('name') || '' });
        shown.push(ref);
      }
      return true;
    };
    const controlRole = (node) => {
      const role = roleOf(node);
      if (role) return role;
      const view = node.ownerDocument.defaultView, parent = node.parentElement;
      const tabbable = node.hasAttribute('tabindex') && node.getAttribute('tabindex') !== '-1';
      const pointer = view.getComputedStyle(node).cursor === 'pointer' && parent && view.getComputedStyle(parent).cursor !== 'pointer';
      return (tabbable || pointer) && clean(node.innerText) ? 'generic' : null;
    };
    const roled = function* (node) {
      if (node.nodeType !== Node.ELEMENT_NODE) return;
      if (controlRole(node) || isCrossFrame(node)) { yield node; return; }
      for (const child of childrenOf(node)) yield* roled(child);
    };
    const walk = (parent, depth, insideLeaf = false) => {
      for (const node of childrenOf(parent)) {
        if (truncated) return;
        if (insideLeaf) { for (const el of roled(node)) { if (truncated) return; visit(el, depth); } } else visit(node, depth);
      }
    };
    const visit = (node, depth) => {
      if (node.nodeType === Node.TEXT_NODE) {
        const text = clean(node.textContent);
        if (text) emit(`${'  '.repeat(depth)}- text: ${JSON.stringify(text)}`);
        return;
      }
      if (node.nodeType !== Node.ELEMENT_NODE || skip.has(node.tagName)) return;
      const style = node.ownerDocument.defaultView.getComputedStyle(node);
      if (style.display === 'contents' || node.tagName === 'BODY' || node.tagName === 'FRAMESET') { walk(node, depth); return; }
      if (node.getClientRects().length === 0 || style.visibility === 'hidden') return;
      const role = controlRole(node);
      if (!role) { if (!crossFrame(node, depth)) walk(node, depth); return; }
      if (limit && lines.length >= limit) { truncated = true; return; }
      if (!canRef(node)) { truncated = true; refCapped = true; return; }
      const ref = refOf(node);
      let line = `${'  '.repeat(depth)}- ${role}`;
      const name = nameOf(node, leaf.has(role) ? role : null);
      if (name) line += ` ${JSON.stringify(name)}`;
      if (role === 'heading') line += ` [level=${levelOf(node)}]`;
      if (node.checked || node.getAttribute('aria-checked') === 'true') line += ' [checked]';
      if (node.getAttribute('aria-selected') === 'true') line += ' [selected]';
      if (node.getAttribute('aria-expanded') === 'true') line += ' [expanded]';
      if (node.disabled || node.getAttribute('aria-disabled') === 'true') line += ' [disabled]';
      if (node.type === 'password' || /\\bcc-(number|csc|exp)/.test(node.autocomplete || '') || W.secrets?.has(node)) {
        if (node.value) line += ' [value=<hidden>]';
      } else if (['textbox', 'searchbox', 'combobox'].includes(role) && node.tagName !== 'SELECT' && node.value) {
        line += ` [value=${JSON.stringify(clean(node.value))}]`;
      } else if (role === 'combobox' && !('value' in node)) {
        const own = (n) => n.nodeType === 3 ? n.textContent : n.nodeType !== 1 || ['listbox', 'option', 'menu'].includes(n.getAttribute('role')) ? ''
          : [...n.childNodes].map(own).join(' ');
        const shownVal = clean(node.getAttribute('aria-valuetext') || own(node));
        if (shownVal && shownVal !== name) line += ` [value=${JSON.stringify(shownVal)}]`;
      }
      line += ` [ref=${ref}]`;
      if (node === document.activeElement) line += ' [focused]';
      if (!emit(line)) return;
      shown.push(ref);
      if (crossFrame(node, depth + 1)) return;
      if (node.tagName === 'SELECT') {
        for (const option of node.options || []) {
          emit(`${'  '.repeat(depth + 1)}- option ${JSON.stringify(clean(option.label))}${option.selected ? ' [selected]' : ''}`);
        }
      } else {
        walk(node, depth + 1, leaf.has(role));
      }
    };
    if (root) visit(root, 0); else walk(document.body || document.documentElement, 0);
    if (truncated) lines.push(refCapped ? `- (truncated at ${maxNewRefs} new refs)` : `- (truncated at ${limit} lines; -o FILE saves all of them)`);
    if (root && !lines.length && (skip.has(root.tagName) || (typeof root.checkVisibility === 'function' && !root.checkVisibility({ visibilityProperty: true })))) {
      lines.push('- (hidden on the page, so no tree; eval reads it)');
    }
    return JSON.stringify({ tree: lines.join('\\n'), next: W.next, doc: W.doc, frames, refs: window === window.top ? undefined : shown, path: framePath(window), truncated });
    """

    /// Builds a self-contained JS expression that returns a JSON YAML accessibility snapshot for CDP `Runtime.evaluate`.
    public static func snapshot(
        target: TargetSelector? = nil,
        limit: Int = maxSnapshotLines,
        refSeed: Int = 0,
        framePrefix: String = ""
    ) -> String {
        """
        ((target, limit, refSeed, framePrefix) => {
        \(snapshotBody)
        })(\(JSLiteral.encode(target)), \(limit), \(refSeed), \(jsString(framePrefix)))
        """
    }

    /// Function body for strict target resolution (expects `target`, `refSeed`, `framePrefix`).
    /// Returns JSON `{ ok: true, ref, tag, role, name, rect, visible, disabled, next }`
    /// or `{ ok: false, error, candidates, next }`.
    public static let resolveTargetBody = core + """
    try {
      const res = findDetailed(target);
      if (!res.ok) return JSON.stringify({ ok: false, error: res.error, candidates: res.candidates || [], next: W.next });
      const el = res.el;
      const r = rectOf(el);
      const role = roleOf(el);
      return JSON.stringify({
        ok: true,
        ref: refOf(el),
        tag: el.tagName.toLowerCase(),
        role: role || null,
        name: nameOf(el, role),
        rect: { x: r.x, y: r.y, width: r.width, height: r.height },
        visible: visible(el),
        disabled: Boolean(el.disabled || el.getAttribute('aria-disabled') === 'true'),
        next: W.next,
      });
    } catch (e) {
      return JSON.stringify({ ok: false, error: e && e.message ? e.message : String(e), candidates: [], next: W.next });
    }
    """

    /// Builds a self-contained JS expression that resolves `target` and returns structured JSON.
    public static func resolveTarget(
        _ target: TargetSelector,
        refSeed: Int = 0,
        framePrefix: String = ""
    ) -> String {
        """
        ((target, refSeed, framePrefix) => {
        \(resolveTargetBody)
        })(\(JSLiteral.encode(target)), \(refSeed), \(jsString(framePrefix)))
        """
    }

    /// Builds an async IIFE for `eval <code> [target]` via CDP `Runtime.evaluate(awaitPromise: true, returnByValue: true)`.
    /// Supports plain expressions, functions, `(el) => ...` when `target` is provided, and awaited Promises.
    /// Returns JSON `{ ok: true, value, next }` or `{ ok: false, error, next }`.
    public static func evaluate(
        _ code: String,
        target: TargetSelector? = nil,
        refSeed: Int = 0,
        framePrefix: String = ""
    ) -> String {
        let resolveSnippet: String
        if let target {
            resolveSnippet = """
            \(core)
            const __el = find(\(JSLiteral.encode(target)));
            """
        } else {
            resolveSnippet = """
            const W = window.__autoweb;
            const __el = undefined;
            """
        }
        // Newline before `)` keeps a trailing `//` comment in `code` from swallowing the closing parenthesis.
        return """
        (async (refSeed, framePrefix) => {
          try {
        \(resolveSnippet)
            const __value = (\(code)
            );
            const __result = typeof __value === 'function' ? await __value(__el) : await __value;
            let __encoded;
            if (__result === undefined) {
              __encoded = 'undefined';
            } else {
              try {
                const __json = JSON.stringify(__result);
                __encoded = __json === undefined ? String(__result) : __json;
              } catch {
                __encoded = String(__result);
              }
            }
            const __next = window.__autoweb?.next;
            return JSON.stringify({ ok: true, value: __encoded, next: Number.isSafeInteger(__next) ? __next : 0 });
          } catch (__err) {
            const __msg = __err && typeof __err === 'object' && 'message' in __err ? `${__err.name ? __err.name + ': ' : ''}${__err.message}` : String(__err);
            const __next = window.__autoweb?.next;
            return JSON.stringify({ ok: false, error: __msg, next: Number.isSafeInteger(__next) ? __next : 0 });
          }
        })(\(refSeed), \(jsString(framePrefix)))
        """
    }

    /// Expression that checks whether `Defuddle` is already defined in the current execution context.
    public static let isDefuddleLoaded = "typeof Defuddle !== 'undefined'"

    /// Wraps `Resources/defuddle.js` source so lazy injection is idempotent.
    public static func defuddleLoader(_ source: String) -> String {
        """
        if (typeof Defuddle === 'undefined') {
        \(source)
        }
        typeof Defuddle !== 'undefined'
        """
    }

    /// Function body for Defuddle markdown extraction (expects `target`, `everything`, `refSeed`, `framePrefix`).
    public static let markdownBody = core + """
    if (typeof Defuddle === 'undefined') {
      return JSON.stringify({ ok: false, error: 'Defuddle is not loaded' });
    }
    let dropped = 0;
    const noData = (root) => {
      for (const source of root.querySelectorAll('source[srcset^="data:" i]')) source.remove();
      for (const img of root.querySelectorAll('img')) {
        if (/^\\s*data:/i.test(img.getAttribute('srcset') || '')) img.removeAttribute('srcset');
        if (!/^\\s*data:/i.test(img.getAttribute('src') || '') || img.getAttribute('srcset') || img.closest?.('picture')?.querySelector('source[srcset]')) continue;
        dropped++;
        if (!(img.getAttribute('alt') || '').trim()) { img.remove(); continue; }
        const src = img.getAttribute('src').trim();
        img.setAttribute('src', `${src.split(/[;,]/)[0]}… ${Math.max(1, Math.round(src.length * 0.75 / 1000))} KB cut`);
      }
    };
    const bare = (html) => {
      const box = document.createElement('template');
      box.innerHTML = html;
      for (const svg of box.content.querySelectorAll('svg')) svg.remove();
      noData(box.content);
      return box;
    };
    const shownCopy = (el, inner) => {
      const box = document.createElement('template');
      const inert = box.content.ownerDocument;
      const rendered = (node) => {
        if (node.shadowRoot) return node.shadowRoot.childNodes;
        if (node.localName !== 'slot') return node.childNodes;
        const assigned = node.assignedNodes({ flatten: true });
        return assigned.length ? assigned : node.childNodes;
      };
      const copy = (node) => {
        const out = inert.importNode(node, false);
        for (const child of rendered(node)) {
          if (child.nodeType === 1 && (['svg', 'style', 'script'].includes(child.localName) || getComputedStyle(child).display === 'none')) continue;
          out.appendChild(copy(child));
        }
        return out;
      };
      const root = copy(el);
      box.content.append(...(inner ? [...root.childNodes] : [root]));
      noData(box.content);
      return box;
    };
    const md = (box) => Defuddle.createMarkdownContent(box.innerHTML, location.href);
    const words = (s) => (s.match(/\\S+/g) || []).length;
    const reply = (markdown, whole = false, kept = 0, shown = 0, huge = 0) => JSON.stringify({ ok: true, markdown, whole, kept, shown, dropped, huge });
    if (target) {
      const el = find(target);
      const hidden = typeof el.checkVisibility === 'function' ? !el.checkVisibility() : !visible(el);
      return JSON.stringify({ ok: true, markdown: md(shownCopy(el, false)), hidden, dropped });
    }
    const body = () => { dropped = 0; return md(shownCopy(document.body, true)); };
    if (everything) return reply(body(), true);
    const declared = document.querySelector('meta[property="og:type"]')?.content === 'article' ||
      [...document.querySelectorAll('script[type="application/ld+json"]')].some(s => /"@type"\\s*:\\s*\\[?\\s*"(\\w*Article|BlogPosting)"/.test(s.textContent));
    const site = /(^|\\.)(x\\.com|twitter\\.com|reddit\\.com|youtube\\.com|youtu\\.be|bilibili\\.com|news\\.ycombinator\\.com|chatgpt\\.com|claude\\.ai|grok\\.com|gemini\\.google\\.com|mail\\.google\\.com|github\\.com|linkedin\\.com|threads\\.net|threads\\.com|bsky\\.app|medium\\.com|wiki\\.c2\\.com|substack\\.com|nytimes\\.com|wikipedia\\.org|leetcode\\.com|lwn\\.net)$/.test(location.hostname)
      || /\\/@[^/]+\\/\\d+|\\/t\\/[^/]+\\/\\d+/.test(location.pathname);
    const count = (root) => { const els = root.querySelectorAll('*'); let n = els.length; for (const el of els) if (el.shadowRoot) n += count(el.shadowRoot); return n; };
    const elements = declared || site ? 0 : count(document);
    if (elements > 15000) return reply(body(), true, 0, 0, elements);
    const page = new Defuddle(document, { url: location.href }).parse();
    if (page.wordCount < 50) return reply(body(), true);
    const article = bare(page.content);
    const kept = words(article.content.textContent), shown = words(document.body.innerText);
    if (shown > 300 && kept * 2 < shown && !declared && !page.extractorType) return reply(body(), true);
    return reply((page.title ? `# ${page.title}\\n\\n` : '') + md(article), false, kept, shown);
    """

    /// Builds a self-contained JS expression that extracts markdown via Defuddle.
    public static func markdown(
        target: TargetSelector? = nil,
        all: Bool = false,
        refSeed: Int = 0,
        framePrefix: String = ""
    ) -> String {
        """
        ((target, everything, refSeed, framePrefix) => {
        \(markdownBody)
        })(\(JSLiteral.encode(target)), \(all ? "true" : "false"), \(refSeed), \(jsString(framePrefix)))
        """
    }

    /// Returns this frame's path in the frame tree (for matching OOPIFs to iframe markers).
    public static func framePath() -> String {
        """
        (() => {
        \(framePathFunction)
        return JSON.stringify(framePath(window));
        })()
        """
    }

    // MARK: Extraction

    /// What `forms`, `tables` and `links` read: the target and everything in it, or the whole document, through open
    /// shadow roots and same-origin frames. `known` gives an element's ref only when a snapshot already gave it one.
    private static let extractionScope = core + """
    const scopeRoot = target ? find(target) : null;
    const scoped = scopeRoot ? [scopeRoot, ...all(scopeRoot)] : [...all(document)];
    const known = (el) => W.ids.get(el) || null;
    const squash = (s) => (s || '').replace(/\\s+/g, ' ').trim();
    """

    /// Every form in scope with its fields, then the fields that belong to no form. Hidden inputs are left out; a
    /// password, card number or field `fill` marked secret shows its value as <hidden>.
    public static let formsBody = extractionScope + """
    const secret = (el) => el.type === 'password' || /\\bcc-(number|csc|exp)/.test(el.autocomplete || '') || W.secrets?.has(el);
    const controls = new Set(['INPUT', 'SELECT', 'TEXTAREA', 'BUTTON']);
    const pressable = new Set(['submit', 'button', 'reset', 'image']);
    // A checkbox styled down to nothing still shows through its label.
    const shownControl = (el) => visible(el) || Boolean(labelOf(el) && visible(labelOf(el)));
    const fieldOf = (el) => {
      const tag = el.tagName.toLowerCase();
      const type = tag === 'textarea' ? 'textarea' : String(el.type || el.getAttribute('type') || (tag === 'input' ? 'text' : '')).toLowerCase();
      let value = null;
      if (tag === 'select') value = [...(el.selectedOptions || [])].map(o => squash(o.label)).join(', ');
      else if (tag !== 'button' && !pressable.has(type) && el.value != null) value = String(el.value).slice(0, 1000);
      if (value && secret(el)) value = '<hidden>';
      return {
        tag, type, name: el.name || el.getAttribute('name') || null, label: nameOf(el) || null, value: value || null,
        checked: type === 'checkbox' || type === 'radio' ? Boolean(el.checked) : null,
        options: tag === 'select' ? [...(el.options || [])].slice(0, 50).map(o => squash(o.label)) : null,
        required: Boolean(el.required), disabled: Boolean(el.disabled),
        validationMessage: el.validationMessage || null, ref: known(el),
      };
    };
    const groups = new Map();
    for (const el of scoped) if (el.tagName === 'FORM' && visible(el)) groups.set(el, []);
    const loose = [];
    for (const el of scoped) {
      if (!controls.has(el.tagName) || String(el.type || '').toLowerCase() === 'hidden' || !shownControl(el)) continue;
      const owner = el.form;
      if (!owner) { loose.push(fieldOf(el)); continue; }
      if (!groups.has(owner)) groups.set(owner, []);
      groups.get(owner).push(fieldOf(el));
    }
    const forms = [...groups].map(([f, fields]) => ({
      name: f.getAttribute('name') || f.getAttribute('id') || nameOf(f) || null,
      method: f.getAttribute('method') ? f.method : null,
      action: f.getAttribute('action') ? f.action : null,
      ref: known(f), fields,
    }));
    if (loose.length) forms.push({ standalone: true, fields: loose });
    return JSON.stringify({ forms, next: W.next });
    """

    /// Every visible table in scope: its caption, header cells (the last `<thead>` row, or a first row of `<th>`s), and
    /// body rows. A cell that spans columns is followed by empty ones, so the columns stay in line.
    public static let tablesBody = extractionScope + """
    const cellsOf = (row) => {
      const out = [];
      for (const c of row.cells) {
        out.push(squash(c.innerText));
        for (let i = 1; i < Math.min(c.colSpan || 1, 50); i++) out.push('');
      }
      return out;
    };
    const tables = scoped.filter(el => el.tagName === 'TABLE' && visible(el)).map(t => {
      const rows = [...t.rows].filter(visible);
      let head = t.tHead ? [...t.tHead.rows].filter(visible).at(-1) : null;
      if (!head && rows.length && [...rows[0].cells].every(c => c.tagName === 'TH')) head = rows[0];
      return {
        caption: t.caption ? squash(t.caption.innerText) || null : null,
        headers: head ? cellsOf(head) : [],
        rows: rows.filter(r => r !== head).map(cellsOf),
      };
    });
    return JSON.stringify({ tables, next: W.next });
    """

    /// Every visible link in scope, in page order: its name, its resolved URL and its ref when it has one.
    public static let linksBody = extractionScope + """
    const links = scoped.filter(el => el.tagName === 'A' && el.hasAttribute('href') && typeof el.href === 'string' && visible(el))
      .map(el => ({ text: nameOf(el, 'link'), href: el.href, ref: known(el) }));
    return JSON.stringify({ links, next: W.next });
    """

    public static func forms(target: TargetSelector? = nil, refSeed: Int = 0) -> String { extraction(formsBody, target, refSeed) }
    public static func tables(target: TargetSelector? = nil, refSeed: Int = 0) -> String { extraction(tablesBody, target, refSeed) }
    public static func links(target: TargetSelector? = nil, refSeed: Int = 0) -> String { extraction(linksBody, target, refSeed) }

    private static func extraction(_ body: String, _ target: TargetSelector?, _ refSeed: Int) -> String {
        """
        ((target, refSeed, framePrefix) => {
        \(body)
        })(\(JSLiteral.encode(target)), \(refSeed), "")
        """
    }

    // MARK: Input

    /// Runs `body` with `core` in scope and `args` as `a`. The body returns JSON text; the expression awaits it.
    public static func callWithCore(_ body: String, _ args: [String: Any] = [:], refSeed: Int = 0) -> String {
        """
        (async (a, refSeed, framePrefix) => {
        \(core)
        \(body)
        })(\(JSLiteral.encodeJSONObject(args)), \(refSeed), "")
        """
    }

    /// Runs `body` with `args` as `a` and nothing else in scope, for probes that need no element: polls (wait,
    /// ask) send these many times, so they skip shipping and parsing `core`.
    public static func callLite(_ body: String, _ args: [String: Any] = [:]) -> String {
        """
        (async (a) => {
        \(body)
        })(\(JSLiteral.encodeJSONObject(args)))
        """
    }

    /// The element itself, not JSON, for CDP methods that take a remote object (`DOM.setFileInputFiles`).
    public static func element(_ target: TargetSelector, refSeed: Int = 0) -> String {
        """
        ((target, refSeed, framePrefix) => {
        \(core)
        return find(target);
        })(\(JSLiteral.encode(target)), \(refSeed), "")
        """
    }

    /// What an action needs to know about `a.target`. `click` is where a click should land, in the coordinates of the
    /// topmost window this frame's scripts reach: the element, or for a checkbox styled down to nothing, its label.
    public static let inspectBody = """
    const el = find(a.target);
    const r = rectOf(el);
    const box = (rect) => ({ x: rect.x, y: rect.y, width: rect.width, height: rect.height });
    let click = box(r), byLabel = false;
    if ((r.width < 1 || r.height < 1 || !visible(el)) && el.labels && el.labels.length) {
      const label = [...el.labels].find(visible);
      if (label) { click = box(rectOf(label)); byLabel = true; }
    }
    const tag = el.tagName.toLowerCase(), type = (el.getAttribute('type') || '').toLowerCase();
    let draggable = false;
    for (let n = el; n && n.nodeType === 1; n = n.parentElement) { if (n.getAttribute('draggable') === 'true') { draggable = true; break; } }
    return JSON.stringify({
      tag, type,
      click,
      visible: visible(el) || byLabel,
      disabled: Boolean(el.matches?.(':disabled') || el.getAttribute('aria-disabled') === 'true'),
      checked: 'checked' in el ? Boolean(el.checked) : el.getAttribute('aria-checked') === 'true',
      draggable,
    });
    """

    /// Brings `a.target` to the middle of the view when any of it is outside, in every scrolling box around it.
    public static let revealBody = """
    const el = find(a.target);
    const r = el.getBoundingClientRect(), view = el.ownerDocument.defaultView;
    const whole = r.top >= 0 && r.left >= 0 && r.bottom <= view.innerHeight && r.right <= view.innerWidth;
    if (!whole) el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
    return JSON.stringify(!whole);
    """

    /// What would get a click at (`a.x`, `a.y`), in the coordinates `inspectBody` gives: null when it is `a.target`,
    /// something inside it, or its own label.
    public static let hitBody = """
    const el = find(a.target);
    const r = rectOf(el), local = r.local;
    const x = a.x - (r.x - local.left), y = a.y - (r.y - local.top);
    let hit = el.ownerDocument.elementFromPoint(x, y);
    while (hit && hit.shadowRoot) {
      const inner = hit.shadowRoot.elementFromPoint(x, y);
      if (!inner || inner === hit) break;
      hit = inner;
    }
    if (!hit) return JSON.stringify({ covered: 'nothing: the point is outside the page' });
    const inside = (outer, node) => {
      for (let n = node; n; n = n.parentNode || n.host) { if (n === outer) return true; }
      return false;
    };
    // A click on the target's own label reaches the target, as a click on a styled checkbox's label does.
    const hitLabel = hit.closest?.('label');
    const ownLabel = hitLabel && (hitLabel.control === el || inside(hitLabel, el));
    if (inside(el, hit) || ownLabel || (el.tagName === 'LABEL' && el.control && inside(el.control, hit))) return JSON.stringify({ covered: null });
    const role = roleOf(hit) || hit.tagName.toLowerCase();
    const id = hit.id ? `#${hit.id}` : '';
    const name = nameOf(hit) || clean(hit.innerText).slice(0, 40);
    return JSON.stringify({ covered: `${role}${id}${name ? ' ' + JSON.stringify(name) : ''}` + (W.ids.has(hit) ? ` [ref=${refOf(hit)}]` : '') });
    """

    /// Focuses `a.target` and selects what it holds, so typing replaces it. `kind` says how fill must set it.
    public static let focusBody = """
    const el = find(a.target);
    const tag = el.tagName, type = (el.getAttribute('type') || 'text').toLowerCase();
    let kind = 'other';
    if (tag === 'SELECT') kind = 'select';
    else if (tag === 'TEXTAREA') kind = 'text';
    else if (tag === 'INPUT') {
      if (['checkbox', 'radio'].includes(type)) kind = 'checkbox';
      else if (type === 'file') kind = 'file';
      else if (['date', 'time', 'datetime-local', 'month', 'week', 'color', 'range'].includes(type)) kind = 'value';
      else if (['button', 'submit', 'reset', 'image', 'hidden'].includes(type)) kind = 'other';
      else kind = 'text';
    } else if (el.isContentEditable) kind = 'editable';
    if (kind === 'text' || kind === 'editable') {
      el.focus();
      if (kind === 'text') { try { el.select(); } catch {} }
      else {
        const range = el.ownerDocument.createRange();
        range.selectNodeContents(el);
        const selection = el.ownerDocument.getSelection();
        selection.removeAllRanges();
        selection.addRange(range);
      }
    }
    const current = kind === 'editable' ? el.textContent : ('value' in el ? String(el.value) : '');
    return JSON.stringify({ kind, type, empty: current === '' });
    """

    /// Sets `a.value` the way the page's own framework sees a person's edit: through the prototype's setter, then
    /// input and change. A date, color or range input has no keyboard path that works the same in every locale.
    public static let setValueBody = """
    const el = find(a.target);
    const proto = Object.getPrototypeOf(el);
    const setter = Object.getOwnPropertyDescriptor(proto, 'value')?.set;
    el.focus();
    if (setter) setter.call(el, a.value); else el.value = a.value;
    el.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
    el.dispatchEvent(new Event('change', { bubbles: true }));
    if (String(el.value) !== String(a.value)) throw new Error(`${a.target} did not take ${JSON.stringify(a.value)}; it holds ${JSON.stringify(String(el.value))}`);
    return JSON.stringify(String(el.value));
    """

    /// Chooses the options of a `<select>` whose value or label is each of `a.values` (exact first, then any case).
    public static let selectBody = """
    const el = find(a.target);
    if (el.tagName !== 'SELECT') throw new Error(`${a.target} is a ${el.tagName.toLowerCase()}, not a <select>; use fill or click`);
    const options = [...el.options];
    const picked = a.values.map(value => {
      const want = String(value), low = want.toLowerCase();
      const option = options.find(o => o.value === want) || options.find(o => clean(o.label) === want)
        || options.find(o => clean(o.label).toLowerCase() === low) || options.find(o => o.value.toLowerCase() === low);
      if (!option) throw new Error(`${a.target} has no option ${JSON.stringify(want)}; its options are ${options.slice(0, 20).map(o => JSON.stringify(clean(o.label))).join(', ')}`);
      if (option.disabled) throw new Error(`option ${JSON.stringify(want)} of ${a.target} is disabled`);
      return option;
    });
    if (picked.length > 1 && !el.multiple) throw new Error(`${a.target} takes one choice, not ${picked.length}`);
    el.focus();
    for (const option of options) option.selected = picked.includes(option);
    el.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
    el.dispatchEvent(new Event('change', { bubbles: true }));
    return JSON.stringify(picked.map(o => clean(o.label)));
    """

    /// Marks a field as holding a secret, so snapshots show its value as <hidden>.
    public static let markSecretBody = """
    const el = find(a.target);
    (W.secrets || (W.secrets = new WeakSet())).add(el);
    return 'true';
    """

    /// Outlines `a.target` for about two seconds. The outline takes no clicks and has no role, so snapshots and
    /// the occlusion check never see it.
    public static let highlightBody = """
    const el = find(a.target);
    const doc = el.ownerDocument, r = el.getBoundingClientRect();
    const box = doc.createElement('div');
    box.setAttribute('aria-hidden', 'true');
    box.style.cssText = `position:fixed;left:${r.left - 3}px;top:${r.top - 3}px;width:${r.width + 2}px;height:${r.height + 2}px;` +
      'border:2px solid #ff3d7f;border-radius:4px;background:rgba(255,61,127,0.12);pointer-events:none;z-index:2147483647;' +
      'box-shadow:0 0 0 4px rgba(255,61,127,0.25);transition:opacity 0.4s';
    (doc.body || doc.documentElement).appendChild(box);
    setTimeout(() => { box.style.opacity = '0'; }, 1600);
    setTimeout(() => box.remove(), 2000);
    return JSON.stringify(true);
    """

    /// Notes whether a drop event happens in this document from now on.
    public static let watchDropBody = """
    W.dropped = false;
    document.addEventListener('drop', () => { W.dropped = true; }, { capture: true, once: true });
    return 'true';
    """

    /// Whether `watchDropBody` saw a drop. Runs with `callLite`, so it reads the registry without `core`'s `W`.
    public static let droppedBody = "return JSON.stringify(Boolean(window.__autoweb?.dropped));"

    /// HTML5 drag and drop as DOM events, for a draggable source the pointer drag did not drop.
    public static let html5DragBody = """
    const from = find(a.from), to = find(a.to);
    const data = new DataTransfer();
    const at = (el) => { const r = el.getBoundingClientRect(); return { clientX: r.left + r.width / 2, clientY: r.top + r.height / 2 }; };
    const fire = (el, type) => el.dispatchEvent(new DragEvent(type, { bubbles: true, cancelable: true, composed: true, dataTransfer: data, ...at(el) }));
    fire(from, 'dragstart');
    fire(to, 'dragenter');
    fire(to, 'dragover');
    const dropped = !fire(to, 'drop');
    fire(from, 'dragend');
    return JSON.stringify(dropped);
    """

    /// Whether the page's text shows `a.text`.
    public static let hasTextBody = """
    const body = document.body;
    return JSON.stringify(Boolean(body && (body.innerText || '').includes(a.text)));
    """

    /// The document's load state and how many resources it has fetched, for a quiet-network check.
    public static let loadStateBody = """
    return JSON.stringify({ ready: document.readyState, resources: performance.getEntriesByType('resource').length });
    """

    /// The current document's bytes as base64, for a PDF Chrome shows inline instead of downloading.
    public static let documentBytesBody = """
    const response = await fetch(location.href, { credentials: 'include' });
    const blob = await response.blob();
    const encoded = await new Promise((resolve, reject) => {
      const reader = new FileReader();
      reader.onload = () => resolve(String(reader.result).split(',')[1] || '');
      reader.onerror = () => reject(reader.error);
      reader.readAsDataURL(blob);
    });
    return JSON.stringify({ type: document.contentType, data: encoded });
    """

    // MARK: Screenshot annotations (Set-of-Marks)

    /// DOM id of the transient overlay container injected during `screenshot --annotate`.
    public static let annotateOverlayID = "__autoweb_annotate_overlay__"

    /// Collects visible, non-zero-sized interactive elements from `W.refs` in the current frame's top-viewport coords.
    private static let annotateCollectHelper = """
    const OVERLAY_ID = \(jsString(annotateOverlayID));
    const interactiveRoles = new Set([
      'link', 'button', 'textbox', 'searchbox', 'combobox', 'checkbox', 'radio',
      'slider', 'switch', 'tab', 'menuitem', 'menuitemcheckbox', 'menuitemradio',
      'option', 'spinbutton', 'treeitem', 'listbox',
    ]);
    const isInteractive = (el) => {
      const role = roleOf(el);
      if (role) return interactiveRoles.has(role);
      const view = el.ownerDocument.defaultView, parent = el.parentElement;
      const tabbable = el.hasAttribute('tabindex') && el.getAttribute('tabindex') !== '-1';
      const pointer = view.getComputedStyle(el).cursor === 'pointer' && parent && view.getComputedStyle(parent).cursor !== 'pointer';
      return (tabbable || pointer) && Boolean(clean(el.innerText));
    };
    const insideOverlay = (el) => {
      for (let n = el; n; n = n.parentElement || n.parentNode || n.host) {
        if (n.nodeType === 1 && (n.id === OVERLAY_ID || n.getAttribute?.('id') === OVERLAY_ID)) return true;
      }
      return false;
    };
    const collectBoxes = () => {
      const boxes = [];
      for (const [ref, weak] of W.refs) {
        const el = weak.deref();
        if (!el || !el.isConnected || !el.ownerDocument?.defaultView) continue;
        if (insideOverlay(el)) continue;
        if (!isInteractive(el)) continue;
        if (!visible(el)) continue;
        const style = el.ownerDocument.defaultView.getComputedStyle(el);
        if (parseFloat(style.opacity) === 0) continue;
        const r = rectOf(el);
        if (!(r.width > 0 && r.height > 0)) continue;
        boxes.push({ ref, x: r.x, y: r.y, width: r.width, height: r.height });
      }
      return boxes;
    };
    """

    /// Returns JSON `[{ ref, x, y, width, height }]` for visible interactive refs in this frame (for cross-origin iframes).
    public static let collectAnnotationsBody = annotateCollectHelper + """
    return JSON.stringify(collectBoxes());
    """

    /// Injects a single transient overlay container (`#__autoweb_annotate_overlay__`) with clamped high-contrast `[eN]`
    /// pill badges for every visible, non-zero-sized interactive ref intersecting the capture region.
    public static let annotateBody = annotateCollectHelper + """
    for (const old of document.querySelectorAll(`#${OVERLAY_ID}`)) old.remove();
    const sx = Number(window.scrollX) || 0;
    const sy = Number(window.scrollY) || 0;
    const docEl = document.documentElement || document.body;
    const vw = Number(window.innerWidth) || 0;
    const vh = Number(window.innerHeight) || 0;
    const docW = Math.max(Number(docEl?.scrollWidth) || 0, vw);
    const docH = Math.max(Number(docEl?.scrollHeight) || 0, vh);
    let regionLeft, regionTop, regionRight, regionBottom;
    if (a.clip && typeof a.clip.width === 'number' && typeof a.clip.height === 'number') {
      regionLeft = (Number(a.clip.x) || 0) - sx;
      regionTop = (Number(a.clip.y) || 0) - sy;
      regionRight = regionLeft + a.clip.width;
      regionBottom = regionTop + a.clip.height;
    } else if (a.fullPage) {
      regionLeft = -sx;
      regionTop = -sy;
      regionRight = docW - sx;
      regionBottom = docH - sy;
    } else {
      regionLeft = 0;
      regionTop = 0;
      regionRight = vw;
      regionBottom = vh;
    }
    const allBoxes = collectBoxes();
    if (Array.isArray(a.extra)) {
      for (const item of a.extra) {
        if (item && typeof item.ref === 'string' && item.width > 0 && item.height > 0) allBoxes.push(item);
      }
    }
    const visibleBoxes = allBoxes.filter(b =>
      b.x + b.width > regionLeft && b.x < regionRight &&
      b.y + b.height > regionTop && b.y < regionBottom
    );
    if (visibleBoxes.length === 0) {
      return JSON.stringify({ count: 0, refs: [] });
    }
    // Position relative to the document root so badges align in viewport, element, and full-page captures alike.
    const overlay = document.createElement('div');
    overlay.id = OVERLAY_ID;
    overlay.setAttribute('aria-hidden', 'true');
    overlay.style.cssText = 'all:initial;position:absolute;left:0;top:0;display:block;width:0;height:0;overflow:visible;pointer-events:none;z-index:2147483647;';
    docEl.appendChild(overlay);
    // Measuring the container's own viewport origin compensates for scroll offsets and any margin/position on <html>.
    const base = overlay.getBoundingClientRect ? overlay.getBoundingClientRect() : { left: 0, top: 0 };
    const baseLeft = Number(base.left) || 0;
    const baseTop = Number(base.top) || 0;
    const refs = [];
    for (const b of visibleBoxes) {
      const estW = Math.max(22, b.ref.length * 7 + 10);
      const estH = 16;
      const maxLeft = Math.max(regionLeft, regionRight - estW);
      const maxTop = Math.max(regionTop, regionBottom - estH);
      const bx = Math.min(Math.max(b.x, regionLeft), maxLeft);
      const by = Math.min(Math.max(b.y, regionTop), maxTop);
      const badge = document.createElement('div');
      badge.setAttribute('data-ref', b.ref);
      badge.textContent = b.ref;
      badge.style.cssText =
        `all:initial;position:absolute;left:${bx - baseLeft}px;top:${by - baseTop}px;` +
        'display:inline-block;padding:1px 4px;border-radius:3px;border:1px solid #fff;' +
        'background:#d92626;color:#fff;font:700 11px/1.2 ui-monospace,SFMono-Regular,Menlo,monospace;' +
        'white-space:nowrap;pointer-events:none;box-sizing:border-box;box-shadow:0 1px 2px rgba(0,0,0,0.45);';
      overlay.appendChild(badge);
      refs.push(b.ref);
    }
    void overlay.offsetHeight;
    return JSON.stringify({ count: refs.length, refs });
    """

    /// Removes `#__autoweb_annotate_overlay__` from the document. Safe to call repeatedly.
    public static let removeAnnotationsBody = """
    const els = document.querySelectorAll('#\(annotateOverlayID)');
    for (const el of els) el.remove();
    return JSON.stringify(els.length > 0);
    """

    /// Builds a script that collects visible interactive ref boxes in a frame (used for cross-origin iframes).
    public static func collectAnnotations(refSeed: Int = 0) -> String {
        callWithCore(collectAnnotationsBody, [:], refSeed: refSeed)
    }

    /// Builds a script that injects Set-of-Marks `[eN]` pill badges into the main document.
    public static func annotate(
        clip: (x: Double, y: Double, width: Double, height: Double)? = nil,
        fullPage: Bool = false,
        extra: [[String: Any]] = [],
        refSeed: Int = 0
    ) -> String {
        var args: [String: Any] = ["fullPage": fullPage]
        if let clip {
            args["clip"] = ["x": clip.x, "y": clip.y, "width": clip.width, "height": clip.height]
        }
        if !extra.isEmpty {
            args["extra"] = extra
        }
        return callWithCore(annotateBody, args, refSeed: refSeed)
    }

    /// Builds a lightweight script that removes the Set-of-Marks overlay container from the document.
    public static func removeAnnotations() -> String {
        callLite(removeAnnotationsBody)
    }
}
