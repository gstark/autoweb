import Foundation

/// Parsed target selector grammar shared by CLI/core validation and page scripts:
/// snapshot ref (`e12` or frame-prefixed `f1_e12`), `role=button[name="Save"]`, `role=heading[level=2]`,
/// `text=Save` (case-insensitive substring), `text="Save"` (exact), or CSS selector, with optional `>> nth=N`.
public struct TargetSelector: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case ref(String)
        case role(role: String, name: String?, level: Int?)
        case text(value: String, exact: Bool)
        case css(String)
    }

    public let kind: Kind
    public let nth: Int?

    public init(kind: Kind, nth: Int? = nil) {
        self.kind = kind
        self.nth = nth
    }

    public static func parse(_ raw: String) throws -> TargetSelector {
        var base = raw
        var nth: Int?

        if let range = raw.range(of: #"\s*>>\s*nth=(-?\d+)\s*$"#, options: .regularExpression) {
            let suffix = raw[range]
            if let eq = suffix.lastIndex(of: "=") {
                let digits = suffix[suffix.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                guard let parsed = Int(digits) else {
                    throw Failure("invalid selector \(raw): nth must be an integer")
                }
                nth = parsed
            }
            base = String(raw[..<range.lowerBound])
        } else if raw.range(of: #"\s*>>\s*nth\b"#, options: .regularExpression) != nil {
            throw Failure("invalid selector \(raw): use >> nth=N with an integer N")
        }

        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw Failure("invalid selector \(PageScripts.jsString(raw)): \(PageScripts.emptyTarget)")
        }

        if trimmed.range(of: #"^(?:[A-Za-z0-9_-]+_)?e\d+$"#, options: .regularExpression) != nil {
            return TargetSelector(kind: .ref(trimmed), nth: nth)
        }

        if trimmed.hasPrefix("role=") {
            return TargetSelector(kind: try parseRole(trimmed), nth: nth)
        }

        if trimmed.hasPrefix("text=") {
            let rest = String(trimmed.dropFirst(5))
            if rest.count >= 2, rest.hasPrefix("\""), rest.hasSuffix("\"") {
                let inner = String(rest.dropFirst().dropLast())
                return TargetSelector(kind: .text(value: inner, exact: true), nth: nth)
            }
            guard !rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw Failure("invalid selector \(raw): text= requires a value")
            }
            return TargetSelector(kind: .text(value: rest, exact: false), nth: nth)
        }

        return TargetSelector(kind: .css(trimmed), nth: nth)
    }

    private static func parseRole(_ selector: String) throws -> Kind {
        let afterPrefix = selector.dropFirst(5)
        let roleName = String(afterPrefix.prefix { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
        guard !roleName.isEmpty else {
            throw Failure("invalid selector \(selector): use role=button, role=button[name=\"Save\"] or role=heading[level=2]")
        }
        var rest = afterPrefix.dropFirst(roleName.count)
        var name: String?
        var level: Int?

        let filterRegex = try! NSRegularExpression(pattern: #"^\[(name|level)\*?=(?:"([^"]*)"|'([^']*)'|([^\]]*))\]"#)
        while !rest.isEmpty {
            let s = String(rest)
            let range = NSRange(s.startIndex..., in: s)
            guard let match = filterRegex.firstMatch(in: s, range: range),
                  let keyRange = Range(match.range(at: 1), in: s),
                  let fullRange = Range(match.range(at: 0), in: s) else {
                throw Failure("invalid selector \(selector): use role=button, role=button[name=\"Save\"] or role=heading[level=2]")
            }
            let key = String(s[keyRange])
            let value: String
            if let r = Range(match.range(at: 2), in: s) {
                value = String(s[r])
            } else if let r = Range(match.range(at: 3), in: s) {
                value = String(s[r])
            } else if let r = Range(match.range(at: 4), in: s) {
                value = String(s[r])
            } else {
                value = ""
            }
            if key == "name" {
                name = value
            } else if key == "level" {
                guard let n = Int(value) else {
                    throw Failure("invalid selector \(selector): level must be an integer")
                }
                level = n
            }
            rest = rest.dropFirst(s.distance(from: s.startIndex, to: fullRange.upperBound))
        }

        return .role(role: roleName, name: name, level: level)
    }
}

/// Cleans extracted markdown so embedded base64 image payloads never bloat agent context.
public enum MarkdownCleaner {
    // Matches markdown images whose target is a base64 data:image URI (with optional angle brackets and title).
    private static let markdownDataImage = try! NSRegularExpression(
        pattern: #"!\[[^\]]*\]\(\s*<?data:image/[A-Za-z0-9.+-]+;base64,[A-Za-z0-9+/=\s_-]+>?(?:\s+(?:"[^"]*"|'[^']*'))?\s*\)"#,
        options: [.caseInsensitive]
    )
    // Matches inline HTML <img> tags carrying a base64 data:image src.
    private static let htmlDataImage = try! NSRegularExpression(
        pattern: #"<img\b[^>]*\bsrc\s*=\s*(?:"data:image/[^"]*;base64,[^"]*"|'data:image/[^']*;base64,[^']*')[^>]*>"#,
        options: [.caseInsensitive]
    )
    // Catches any remaining bare or reference-style data:image/...;base64,... URIs.
    private static let bareDataImage = try! NSRegularExpression(
        pattern: #"data:image/[A-Za-z0-9.+-]+;base64,[A-Za-z0-9+/=_-]+"#,
        options: [.caseInsensitive]
    )

    /// Replaces `data:image/...;base64,...` images and URIs in markdown with `[image]` placeholders.
    public static func stripDataURIImages(_ markdown: String) -> String {
        guard markdown.range(of: "data:image/", options: .caseInsensitive) != nil else { return markdown }
        var out = markdown
        for regex in [markdownDataImage, htmlDataImage, bareDataImage] {
            out = regex.stringByReplacingMatches(
                in: out,
                range: NSRange(out.startIndex..., in: out),
                withTemplate: "[image]"
            )
        }
        return out
    }
}

/// JavaScript sources evaluated in Chromium frames via CDP (`Runtime.evaluate`).
/// State lives in `window.__autoweb` (per-frame persistent `[ref=eN]` registry and monotonic counter).
public enum PageScripts {
    /// Why an empty target fails; shared by Swift target validation and JS `find`.
    public static let emptyTarget = "the target is empty (an unset shell variable?); use a ref from snapshot (e12), role=…, text=… or CSS"

    /// Default line cap for YAML accessibility snapshots.
    public static let maxSnapshotLines = Output.defaultSnapshotLines

    /// Largest consecutive integer IEEE-754 doubles represent exactly (`2^53 - 1`).
    public static let maxSafeInteger = (1 << 53) - 1

    /// Maximum new refs a single snapshot call may issue before capping.
    public static let defaultMaxRefStep = 500_000

    /// Encodes a Swift string as a safe JavaScript string literal.
    public static func jsString(_ value: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let raw = (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
        // JSON allows raw U+2028/U+2029, which older JS parsers treat as line terminators.
        return raw
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    /// Shared `window.__autoweb` ref registry, role/name calculation, shadow DOM / same-origin iframe traversal,
    /// and strict target resolution (`eN`, `role=`, `text=`, CSS, `>> nth=N`).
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
    const shownText = (el) => {
      let text = el.innerText || '';
      for (const hidden of el.querySelectorAll('[aria-hidden="true"]')) text = text.replace(hidden.innerText || '\\u0000', ' ');
      return text;
    };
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
      const spoken = (n) => n.nodeType === 3 ? n.textContent : n.nodeType !== 1 || n.getAttribute('aria-hidden') === 'true' ? ''
        : [...n.childNodes].map(spoken).join(' ');
      const labelledBy = (el.getAttribute('aria-labelledby') || '').split(/\\s+/)
        .map(id => id && root.getElementById?.(id) || el.ownerDocument.getElementById(id)).filter(Boolean).map(spoken).join(' ');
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
    const matchesOf = (target) => {
      if (target.startsWith('role=')) {
        const head = /^role=([\\w-]+)/.exec(target), filters = {};
        let rest = head ? target.slice(head[0].length) : null;
        while (rest) {
          const f = /^\\[(name|level)\\*?=(?:"([^"]*)"|'([^']*)'|([^\\]]*))\\]/.exec(rest);
          if (!f) { rest = null; break; }
          filters[f[1]] = f[2] ?? f[3] ?? f[4];
          rest = rest.slice(f[0].length);
        }
        if (rest === null || (filters.level !== undefined && !/^-?\\d+$/.test(filters.level))) {
          const e = new Error(`invalid selector ${target}: use role=button, role=button[name="Save"] (a case-insensitive substring) or role=heading[level=2]`);
          e.name = 'SyntaxError';
          throw e;
        }
        const role = head[1], name = filters.name?.toLowerCase().replace(/…$/, '');
        return [...all(document)].filter(el => roleOf(el) === role && visible(el) && (name === undefined || nameOf(el).toLowerCase().includes(name))
          && (filters.level === undefined || levelOf(el) === +filters.level));
      }
      const whole = (s) => (s || '').replace(/\\s+/g, ' ').trim();
      const raw = target.slice(5), exact = /^".*"$/.test(raw), text = exact ? whole(raw.slice(1, -1)) : whole(raw).toLowerCase();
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
    const isRef = (target) => /^(?:[A-Za-z0-9_-]+_)?e\\d+$/.test(target);
    const findDetailed = (target) => {
      const nth = /^(.*?)\\s*>>\\s*nth=(-?\\d+)$/.exec(target);
      if (!(nth ? nth[1] : target).trim()) {
        const e = new Error(`invalid selector ${JSON.stringify(target)}: \(emptyTarget)`);
        e.name = 'SyntaxError';
        throw e;
      }
      if (nth) {
        const base = nth[1].trim();
        const els = isRef(base) ? (W.refs.get(base)?.deref() ? [W.refs.get(base).deref()] : []) : (/^(role|text)=/.test(base) ? matchesOf(base) : css(base));
        const el = els.at(Number(nth[2]));
        if (!el) return { ok: false, error: `no visible element matches ${target}: ${base} matches ${els.length}`, candidates: [] };
        return { ok: true, el };
      }
      if (isRef(target)) {
        const el = W.refs.get(target)?.deref();
        if (!el || !el.isConnected || !el.ownerDocument.defaultView) {
          return { ok: false, error: `ref ${target} not found: the page changed; take a new snapshot`, candidates: [] };
        }
        return { ok: true, el };
      }
      if (!/^(role|text)=/.test(target)) {
        const els = css(target), shown = els.filter(visible);
        if (!els.length) return { ok: false, error: `no element matches ${target}` + urlHint(target), candidates: [] };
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
      const matches = matchesOf(target);
      if (matches.length === 0) {
        const role = /^role=([\\w-]+)/.exec(target)?.[1];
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
        target: String? = nil,
        limit: Int = maxSnapshotLines,
        refSeed: Int = 0,
        framePrefix: String = ""
    ) -> String {
        """
        ((target, limit, refSeed, framePrefix) => {
        \(snapshotBody)
        })(\(jsString(target ?? "")), \(limit), \(refSeed), \(jsString(framePrefix)))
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
        _ target: String,
        refSeed: Int = 0,
        framePrefix: String = ""
    ) -> String {
        """
        ((target, refSeed, framePrefix) => {
        \(resolveTargetBody)
        })(\(jsString(target)), \(refSeed), \(jsString(framePrefix)))
        """
    }

    /// Builds an async IIFE for `eval <code> [target]` via CDP `Runtime.evaluate(awaitPromise: true, returnByValue: true)`.
    /// Supports plain expressions, functions, `(el) => ...` when `target` is provided, and awaited Promises.
    /// Returns JSON `{ ok: true, value, next }` or `{ ok: false, error, next }`.
    public static func evaluate(
        _ code: String,
        target: String? = nil,
        refSeed: Int = 0,
        framePrefix: String = ""
    ) -> String {
        let resolveSnippet: String
        if let target {
            resolveSnippet = """
            \(core)
            const __el = find(\(jsString(target)));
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
        target: String? = nil,
        all: Bool = false,
        refSeed: Int = 0,
        framePrefix: String = ""
    ) -> String {
        """
        ((target, everything, refSeed, framePrefix) => {
        \(markdownBody)
        })(\(jsString(target ?? "")), \(all ? "true" : "false"), \(refSeed), \(jsString(framePrefix)))
        """
    }

    /// Returns this frame's path in the frame tree (for matching OOPIFs to iframe markers).
    public static func framePath(refSeed: Int = 0, framePrefix: String = "") -> String {
        """
        ((refSeed, framePrefix) => {
        \(core)
        return JSON.stringify(framePath(window));
        })(\(refSeed), \(jsString(framePrefix)))
        """
    }

    // MARK: Input

    /// Runs `body` with `core` in scope and `args` as `a`. The body returns JSON text; the expression awaits it.
    public static func call(_ body: String, _ args: [String: Any] = [:], refSeed: Int = 0) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: args, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
        return """
        (async (a, refSeed, framePrefix) => {
        \(core)
        \(body)
        })(\(String(decoding: data, as: UTF8.self)), \(refSeed), "")
        """
    }

    /// The element itself, not JSON, for CDP methods that take a remote object (`DOM.setFileInputFiles`).
    public static func element(_ target: String, refSeed: Int = 0) -> String {
        """
        ((target, refSeed, framePrefix) => {
        \(core)
        return find(target);
        })(\(jsString(target)), \(refSeed), "")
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

    public static let droppedBody = "return JSON.stringify(Boolean(W.dropped));"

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
}
