import Foundation
import JavaScriptCore
import Testing
import AutowebCore

// MARK: - TargetSelector grammar tests

@Test func targetSelectorParsesRefsRolesTextCSSAndNth() throws {
    #expect(try TargetSelector.parse("e12") == TargetSelector(kind: .ref("e12")))
    #expect(try TargetSelector.parse("f2_e7") == TargetSelector(kind: .ref("f2_e7")))

    #expect(try TargetSelector.parse("role=button") == TargetSelector(kind: .role(role: "button", name: nil, level: nil)))
    #expect(try TargetSelector.parse(#"role=button[name="Save"]"#) == TargetSelector(kind: .role(role: "button", name: "Save", level: nil)))
    #expect(try TargetSelector.parse("role=button[name*='Cancel']") == TargetSelector(kind: .role(role: "button", name: "Cancel", level: nil)))
    #expect(try TargetSelector.parse(#"role=heading[name="Intro"][level=2]"#) == TargetSelector(kind: .role(role: "heading", name: "Intro", level: 2)))

    #expect(try TargetSelector.parse("text=Save") == TargetSelector(kind: .text(value: "Save", exact: false)))
    #expect(try TargetSelector.parse(#"text="Save""#) == TargetSelector(kind: .text(value: "Save", exact: true)))

    #expect(try TargetSelector.parse("#submit") == TargetSelector(kind: .css("#submit")))
    #expect(try TargetSelector.parse("button.primary >> nth=0") == TargetSelector(kind: .css("button.primary"), nth: 0))
    #expect(try TargetSelector.parse(#"role=link[name="More"] >> nth=-1"#) == TargetSelector(kind: .role(role: "link", name: "More", level: nil), nth: -1))
}

@Test func targetSelectorRejectsInvalidInputs() {
    #expect(throws: Failure.self) { try TargetSelector.parse("") }
    #expect(throws: Failure.self) { try TargetSelector.parse("   ") }
    #expect(throws: Failure.self) { try TargetSelector.parse(" >> nth=0") }
    #expect(throws: Failure.self) { try TargetSelector.parse("button >> nth=abc") }
    #expect(throws: Failure.self) { try TargetSelector.parse("role=") }
    #expect(throws: Failure.self) { try TargetSelector.parse("role=button[foo=bar]") }
    #expect(throws: Failure.self) { try TargetSelector.parse("role=heading[level=abc]") }
    #expect(throws: Failure.self) { try TargetSelector.parse("text=") }
}

// MARK: - MarkdownCleaner tests

@Test func markdownCleanerStripsDataURIImages() {
    let md = """
    Hello ![thumb](data:image/png;base64,iVBORw0KGgoAAAANSUhEUg==) world!
    Keep ![logo](https://example.com/logo.png) intact.
    HTML: <img alt="pic" src="data:image/jpeg;base64,/9j/4AAQSkZJRg==" />
    Ref: [img1]: data:image/webp;base64,UklGRh4AAABXRUJQ
    """
    let cleaned = MarkdownCleaner.stripDataURIImages(md)
    #expect(cleaned.contains("Hello [image] world!"))
    #expect(cleaned.contains("Keep ![logo](https://example.com/logo.png) intact."))
    #expect(cleaned.contains("HTML: [image]"))
    #expect(cleaned.contains("Ref: [img1]: [image]"))
    #expect(!cleaned.contains("base64"))
}

// MARK: - JavaScriptCore PageScripts execution tests

/// Minimal DOM harness in JavaScriptCore to exercise `PageScripts` without CEF.
private func makeDOMContext(_ bodyElementsJS: String) throws -> JSContext {
    let context = try #require(JSContext())
    var exception: String?
    context.exceptionHandler = { _, exc in exception = exc?.toString() }

    let harness = """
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
        isConnected: true,
        get innerText() {
          return this.childNodes.map(c => c.nodeType === 3 ? c.textContent : c.innerText).join('');
        },
        get textContent() { return this.innerText; },
        getAttribute(k) { return Object.prototype.hasOwnProperty.call(this.attrs, k) ? this.attrs[k] : null; },
        hasAttribute(k) { return Object.prototype.hasOwnProperty.call(this.attrs, k); },
        getClientRects() { return this._hidden ? [] : [{ left: 10, top: 20, width: 100, height: 30 }]; },
        getBoundingClientRect() { return this._hidden ? { left: 0, top: 0, width: 0, height: 0 } : { left: 10, top: 20, width: 100, height: 30 }; },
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
        getComputedStyle: (el) => ({ display: el._display || 'block', visibility: el._visibility || 'visible', cursor: el._cursor || 'auto' }),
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
    """

    context.evaluateScript(harness)
    #expect(exception == nil, "harness error: \(exception ?? "")")
    return context
}

private func evalJSON(_ context: JSContext, _ script: String) throws -> [String: Any] {
    var exception: String?
    context.exceptionHandler = { _, exc in exception = exc?.toString() }
    let raw = try #require(context.evaluateScript(script)?.toString())
    #expect(exception == nil, "JS exception: \(exception ?? "")")
    return try #require(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
}

@Test func snapshotPersistentRefsShadowDOMCrossOriginAndSanitization() throws {
    let context = try makeDOMContext("""
    [
      makeEl('div', { role: 'x\\n- button "Fake" [ref=e1]' }, [makeText('plain')]),
      makeEl('button', { id: 'save-btn' }, [makeText('Save')]),
      makeEl('input', { type: 'password' }, [], { type: 'password', value: 'secret123', autocomplete: '' }),
      makeEl('input', { type: 'text', 'aria-label': 'Email' }, [], { type: 'text', value: 'a@b.com', autocomplete: '' }),
      makeEl('div', {}, [], {
        shadowRoot: {
          childNodes: [makeEl('button', { id: 'shadow-btn' }, [makeText('In Shadow')])]
        }
      }),
      (() => {
        const childWin = { parent: window };
        window[0] = childWin;
        window.length = 1;
        return makeEl('iframe', { src: 'https://other.example/embed', name: 'pay' }, [], {
          contentWindow: childWin,
          contentDocument: null,
        });
      })(),
    ]
    """)

    let first = try evalJSON(context, PageScripts.snapshot())
    let tree = try #require(first["tree"] as? String)
    #expect(!tree.contains(#"- button "Fake" [ref=e1]"#))
    #expect(tree.contains(#"- text: "plain""#))
    #expect(tree.contains(#"- button "Save" [ref=e1]"#))
    #expect(tree.contains(#"- textbox [value=<hidden>] [ref=e2]"#))
    #expect(!tree.contains("secret123"))
    #expect(tree.contains(#"- textbox "Email" [value="a@b.com"] [ref=e3]"#))
    #expect(tree.contains(#"- button "In Shadow" [ref=e4]"#))
    #expect(tree.contains("\u{0001}0"))

    let frames = try #require(first["frames"] as? [[String: Any]])
    #expect(frames.count == 1)
    #expect(frames[0]["src"] as? String == "https://other.example/embed")
    #expect(frames[0]["name"] as? String == "pay")

    // Verify namespace is window.__autoweb (not __agweb) and refs persist across snapshots.
    #expect(context.evaluateScript("typeof window.__autoweb === 'object' && typeof window.__agweb === 'undefined'")?.toBool() == true)
    let second = try evalJSON(context, PageScripts.snapshot())
    #expect(second["tree"] as? String == tree)

    // Verify refSeed & framePrefix support for cross-origin child frames.
    let childContext = try makeDOMContext("[makeEl('button', {}, [makeText('Pay')])]")
    let childSnap = try evalJSON(childContext, PageScripts.snapshot(refSeed: 10, framePrefix: "f1_"))
    let childTree = try #require(childSnap["tree"] as? String)
    #expect(childTree.contains(#"- button "Pay" [ref=f1_e11]"#))
    #expect(childSnap["next"] as? Int == 11)
}

@Test func resolveTargetSupportsRefsRoleTextCSSNthAndStrictAmbiguity() throws {
    let context = try makeDOMContext("""
    [
      makeEl('button', { id: 'first', class: 'act' }, [makeText('Save')]),
      makeEl('button', { id: 'second', class: 'act' }, [makeText('Save Draft')]),
      makeEl('div', {}, [], {
        shadowRoot: {
          childNodes: [makeEl('button', { id: 'shadow-go' }, [makeText('Go')])]
        }
      }),
    ]
    """)

    // Ambiguous role=button fails with candidate refs listed.
    let ambig = try evalJSON(context, PageScripts.resolveTarget("role=button[name=\"Save\"]"))
    #expect(ambig["ok"] as? Bool == false)
    let candidates = try #require(ambig["candidates"] as? [[String: Any]])
    #expect(candidates.count == 2)
    let firstRef = try #require(candidates[0]["ref"] as? String)

    // Disambiguate with >> nth=1 and >> nth=-1.
    let second = try evalJSON(context, PageScripts.resolveTarget("role=button[name=\"Save\"] >> nth=1"))
    #expect(second["ok"] as? Bool == true)
    #expect(second["name"] as? String == "Save Draft")

    // Exact text match resolves only "Save".
    let exact = try evalJSON(context, PageScripts.resolveTarget(#"text="Save""#))
    #expect(exact["ok"] as? Bool == true)
    #expect(exact["ref"] as? String == firstRef)

    // Ref resolution returns the same element and rect.
    let byRef = try evalJSON(context, PageScripts.resolveTarget(firstRef))
    #expect(byRef["ok"] as? Bool == true)
    #expect(byRef["tag"] as? String == "button")

    // CSS inside shadow DOM resolves when not found in light DOM.
    let shadow = try evalJSON(context, PageScripts.resolveTarget("#shadow-go"))
    #expect(shadow["ok"] as? Bool == true)
    #expect(shadow["name"] as? String == "Go")

    // Unknown ref reports stale snapshot error.
    let missing = try evalJSON(context, PageScripts.resolveTarget("e999"))
    #expect(missing["ok"] as? Bool == false)
    #expect((missing["error"] as? String ?? "").contains("take a new snapshot"))
}

@Test func evaluateWrapperHandlesExpressionsTargetFunctionsAndErrors() throws {
    let context = try makeDOMContext("[makeEl('button', { id: 'ok' }, [makeText('Confirm')])]")

    // Run async IIFE via JSC promise resolution hook.
    func runAsyncEval(_ script: String) throws -> [String: Any] {
        var resolved: String?
        let capture: @convention(block) (String) -> Void = { resolved = $0 }
        context.setObject(capture, forKeyedSubscript: "__capture" as NSString)
        context.evaluateScript("(\(script)).then(__capture)")
        let raw = try #require(resolved)
        return try #require(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
    }

    let sum = try runAsyncEval(PageScripts.evaluate("1 + 2 // trailing comment"))
    #expect(sum["ok"] as? Bool == true)
    #expect(sum["value"] as? String == "3")

    let targetFn = try runAsyncEval(PageScripts.evaluate("(el) => el.innerText", target: "#ok"))
    #expect(targetFn["ok"] as? Bool == true)
    #expect(targetFn["value"] as? String == #""Confirm""#)

    let asyncFn = try runAsyncEval(PageScripts.evaluate("async (el) => ({ tag: el.tagName, text: el.innerText })", target: "role=button[name=\"Confirm\"]"))
    #expect(asyncFn["ok"] as? Bool == true)
    #expect(asyncFn["value"] as? String == #"{"tag":"BUTTON","text":"Confirm"}"#)

    let failed = try runAsyncEval(PageScripts.evaluate("(() => { throw new Error('boom'); })()"))
    #expect(failed["ok"] as? Bool == false)
    #expect((failed["error"] as? String ?? "").contains("boom"))
}

@Test func markdownScriptReportsMissingDefuddleAndLoaderIsIdempotent() throws {
    let context = try makeDOMContext("[makeEl('p', {}, [makeText('Hello world')])]")
    let missing = try evalJSON(context, PageScripts.markdown(all: true))
    #expect(missing["ok"] as? Bool == false)
    #expect(missing["error"] as? String == "Defuddle is not loaded")

    // Verify defuddleLoader defines Defuddle once and does not re-execute on a second call.
    context.evaluateScript("window.__loadCount = 0;")
    let stubDefuddle = "window.__loadCount++; globalThis.Defuddle = { createMarkdownContent: (h) => h };"
    #expect(context.evaluateScript(PageScripts.defuddleLoader(stubDefuddle))?.toBool() == true)
    #expect(context.evaluateScript(PageScripts.defuddleLoader(stubDefuddle))?.toBool() == true)
    #expect(context.evaluateScript("window.__loadCount")?.toInt32() == 1)
}

// MARK: - Input scripts

/// Each input body shares a scope with `core`, so a name declared twice is a SyntaxError before anything runs.
@Test func inputScriptsParse() throws {
    let bodies = [
        PageScripts.inspectBody, PageScripts.revealBody, PageScripts.hitBody, PageScripts.focusBody, PageScripts.setValueBody,
        PageScripts.selectBody, PageScripts.markSecretBody, PageScripts.highlightBody, PageScripts.watchDropBody,
        PageScripts.droppedBody, PageScripts.html5DragBody, PageScripts.hasTextBody, PageScripts.loadStateBody,
        PageScripts.documentBytesBody,
    ]
    for source in bodies.map({ PageScripts.call($0, ["target": "e1"]) }) + [PageScripts.element("e1")] {
        let context = try #require(JSContext())
        // Compiled, not run: the page globals (document, window) are not here.
        context.evaluateScript("new Function(\(PageScripts.jsString("return " + source)))")
        #expect(context.exception == nil, "\(context.exception?.toString() ?? "") in \(source.prefix(200))")
    }
}

@Test func callPassesArgumentsAsJSON() {
    let script = PageScripts.call("return a;", ["values": ["a\"b"]], refSeed: 7)
    #expect(script.contains(##"{"values":["a\"b"]}"##))
    #expect(script.hasSuffix(", 7, \"\")"))
}
