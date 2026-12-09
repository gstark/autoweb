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

private func makeDOMContext(_ bodyElementsJS: String) throws -> JSContext {
    try JSTestHarness.makeDOMContext(bodyElementsJS)
}

private func evalJSON(_ context: JSContext, _ script: String) throws -> [String: Any] {
    try JSTestHarness.evalJSON(context, script)
}

private func selector(_ raw: String) throws -> TargetSelector {
    try TargetSelector.parse(raw)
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
    let ambig = try evalJSON(context, PageScripts.resolveTarget(try selector("role=button[name=\"Save\"]")))
    #expect(ambig["ok"] as? Bool == false)
    let candidates = try #require(ambig["candidates"] as? [[String: Any]])
    #expect(candidates.count == 2)
    let firstRef = try #require(candidates[0]["ref"] as? String)

    // Disambiguate with >> nth=1 and >> nth=-1.
    let second = try evalJSON(context, PageScripts.resolveTarget(try selector("role=button[name=\"Save\"] >> nth=1")))
    #expect(second["ok"] as? Bool == true)
    #expect(second["name"] as? String == "Save Draft")

    // Exact text match resolves only "Save".
    let exact = try evalJSON(context, PageScripts.resolveTarget(try selector(#"text="Save""#)))
    #expect(exact["ok"] as? Bool == true)
    #expect(exact["ref"] as? String == firstRef)

    // Ref resolution returns the same element and rect.
    let byRef = try evalJSON(context, PageScripts.resolveTarget(try selector(firstRef)))
    #expect(byRef["ok"] as? Bool == true)
    #expect(byRef["tag"] as? String == "button")

    // CSS inside shadow DOM resolves when not found in light DOM.
    let shadow = try evalJSON(context, PageScripts.resolveTarget(try selector("#shadow-go")))
    #expect(shadow["ok"] as? Bool == true)
    #expect(shadow["name"] as? String == "Go")

    // Unknown ref reports stale snapshot error.
    let missing = try evalJSON(context, PageScripts.resolveTarget(try selector("e999")))
    #expect(missing["ok"] as? Bool == false)
    #expect((missing["error"] as? String ?? "").contains("take a new snapshot"))
}

@Test func evaluateWrapperHandlesExpressionsTargetFunctionsAndErrors() throws {
    let context = try makeDOMContext("[makeEl('button', { id: 'ok' }, [makeText('Confirm')])]")

    func runAsyncEval(_ script: String) throws -> [String: Any] {
        try JSTestHarness.evalAsyncJSONString(context, script)
    }

    let sum = try runAsyncEval(PageScripts.evaluate("1 + 2 // trailing comment"))
    #expect(sum["ok"] as? Bool == true)
    #expect(sum["value"] as? String == "3")

    let targetFn = try runAsyncEval(PageScripts.evaluate("(el) => el.innerText", target: try selector("#ok")))
    #expect(targetFn["ok"] as? Bool == true)
    #expect(targetFn["value"] as? String == #""Confirm""#)

    let asyncFn = try runAsyncEval(PageScripts.evaluate("async (el) => ({ tag: el.tagName, text: el.innerText })", target: try selector("role=button[name=\"Confirm\"]")))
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
        PageScripts.html5DragBody, PageScripts.collectAnnotationsBody, PageScripts.annotateBody,
    ]
    let lite = [PageScripts.droppedBody, PageScripts.hasTextBody, PageScripts.loadStateBody, PageScripts.documentBytesBody, PageScripts.removeAnnotationsBody]
    let sources = bodies.map { PageScripts.callWithCore($0, ["target": "e1"]) } + lite.map { PageScripts.callLite($0) }
        + [PageScripts.element(TargetSelector(kind: .ref("e1"))), PageScripts.framePath()]
    for source in sources {
        // Compiled, not run: the page globals (document, window) are not here.
        try JSTestHarness.assertCompiles(source, asExpression: true)
    }
    #expect(try !JSTestHarness.compiles(PageScripts.callWithCore("const W = 1;"), asExpression: true))
}

@Test func callWithCorePassesArgumentsAsJSON() {
    let script = PageScripts.callWithCore("return a;", ["values": ["a\"b"]], refSeed: 7)
    #expect(script.contains(##"{"values":["a\"b"]}"##))
    #expect(script.hasSuffix(", 7, \"\")"))
}

// MARK: - TargetSelector edge cases and JSON

@Test func targetSelectorRejectsEmptyExactTextAndMalformedNthAndLevel() throws {
    for raw in [#"text="""#, #"text="   ""#, "text=   ", "button >> nth=abc", "button >> nth=+2", "button >> nth=", "role=heading[level=+2]",
                "role=heading[level= 2]", "role=heading[level=٢]", "button >> nth=٢"] {
        #expect(throws: Failure.self, "\(raw)") { try TargetSelector.parse(raw) }
    }
    #expect(try TargetSelector.parse("button >> nth=0   ") == TargetSelector(kind: .css("button"), nth: 0))
    #expect(try TargetSelector.parse("role=heading[level=-1]") == TargetSelector(kind: .role(role: "heading", name: nil, level: -1)))
    #expect(throws: Failure(#"invalid selector text="  ": text= requires a value"#)) { try TargetSelector.parse(#"text="  ""#) }
    #expect(throws: Failure("invalid selector a >> nth=+2: use >> nth=N with an integer N")) { try TargetSelector.parse("a >> nth=+2") }
}

@Test func targetSelectorEncodesFlatJSONAndRoundTrips() throws {
    let cases: [(TargetSelector, String)] = [
        (TargetSelector(kind: .ref("f1_e3")), #"{"kind":"ref","ref":"f1_e3"}"#),
        (TargetSelector(kind: .role(role: "heading", name: "Intro", level: 2), nth: -1),
         #"{"kind":"role","level":2,"name":"Intro","nth":-1,"role":"heading"}"#),
        (TargetSelector(kind: .role(role: "button", name: nil, level: nil)), #"{"kind":"role","role":"button"}"#),
        (TargetSelector(kind: .text(value: "Save", exact: true), nth: 0), #"{"exact":true,"kind":"text","nth":0,"value":"Save"}"#),
        (TargetSelector(kind: .css("a[href='/x']")), #"{"kind":"css","selector":"a[href='/x']"}"#),
    ]
    for (selector, json) in cases {
        #expect(JSLiteral.encode(selector) == json)
        #expect(try JSONDecoder().decode(TargetSelector.self, from: Data(json.utf8)) == selector)
    }
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(TargetSelector.self, from: Data(#"{"kind":"xpath"}"#.utf8)) }
}

@Test func resolveTargetLabelsSelectorsInErrors() throws {
    let context = try makeDOMContext("[makeEl('button', {}, [makeText('Go')]), makeEl('button', {}, [makeText('Go')])]")
    let ambiguous = try evalJSON(context, PageScripts.resolveTarget(try selector(#"role=button[name="Go"]"#)))
    #expect((ambiguous["error"] as? String ?? "").hasPrefix(#"role=button[name="Go"] matches 2 elements"#))
    let none = try evalJSON(context, PageScripts.resolveTarget(try selector("text=Nope >> nth=0")))
    #expect(none["error"] as? String == "no visible element matches text=Nope >> nth=0: text=Nope matches 0")
    let exact = try evalJSON(context, PageScripts.resolveTarget(try selector(#"text="Stop""#)))
    #expect(exact["error"] as? String == #"no visible element matches text="Stop""#)
}

// MARK: - Accessible names from content

@Test func contentNamesSkipAriaHiddenAndHiddenElementsButLabelledByStillSpeaks() throws {
    let context = try makeDOMContext("""
    [
      makeEl('button', { id: 'a' }, [makeText('Save '), makeEl('span', { 'aria-hidden': 'true' }, [makeText('Save')])]),
      makeEl('button', { id: 'b' }, [makeEl('span', { 'aria-hidden': 'true' }, [makeText('Save')]), makeText(' Save')]),
      makeEl('button', { id: 'c' }, [makeText('Saved '), makeEl('span', { 'aria-hidden': 'true' }, [makeText('Save')])]),
      makeEl('button', { id: 'd' }, [makeText('Save '), makeEl('span', {}, [makeText('hidden')], { _display: 'none' })]),
      makeEl('button', { id: 'e' }, [makeText('Save '), makeEl('style', {}, [makeText('.x{}')])]),
      makeEl('span', { id: 'lbl' }, [makeText('Label text')], { _display: 'none' }),
      makeEl('button', { id: 'f', 'aria-labelledby': 'lbl' }, [makeText('ignored')]),
    ]
    """)
    for (id, name) in [("a", "Save"), ("b", "Save"), ("c", "Saved"), ("d", "Save"), ("e", "Save"), ("f", "Label text")] {
        let reply = try evalJSON(context, PageScripts.resolveTarget(try selector("#\(id)")))
        #expect(reply["name"] as? String == name, "#\(id)")
    }
}

// MARK: - Lite probes

@Test func callLiteShipsNoCoreAndRunsProbeBodies() throws {
    for body in [PageScripts.hasTextBody, PageScripts.loadStateBody, PageScripts.droppedBody, PageScripts.documentBytesBody] {
        let script = PageScripts.callLite(body, ["text": "x"])
        #expect(!script.contains("window.__autoweb ="))
        #expect(!script.contains("roleOf"))
    }

    let context = try makeDOMContext("[makeEl('p', {}, [makeText('Hello world')])]")
    try JSTestHarness.run(context, """
    document.readyState = 'complete';
    document.contentType = 'application/pdf';
    globalThis.performance = { getEntriesByType: () => [{}, {}] };
    globalThis.location = { href: 'https://example.com/a.pdf' };
    globalThis.fetch = async () => ({ blob: async () => 'PDF' });
    globalThis.FileReader = class { readAsDataURL() { this.result = 'data:application/pdf;base64,UERG'; this.onload(); } };
    """)
    func run(_ body: String, _ args: [String: Any] = [:]) throws -> Any? {
        try JSTestHarness.evalAsyncJSONString(context, "(\(PageScripts.callLite(body, args))).then(v => JSON.stringify({ v: JSON.parse(v) }))")["v"]
    }
    #expect(try run(PageScripts.hasTextBody, ["text": "world"]) as? Bool == true)
    #expect(try run(PageScripts.hasTextBody, ["text": "absent"]) as? Bool == false)
    #expect(try run(PageScripts.droppedBody) as? Bool == false)
    try JSTestHarness.run(context, "window.__autoweb = { dropped: true };")
    #expect(try run(PageScripts.droppedBody) as? Bool == true)
    let state = try #require(try run(PageScripts.loadStateBody) as? [String: Any])
    #expect(state["ready"] as? String == "complete")
    #expect(state["resources"] as? Int == 2)
    let bytes = try #require(try run(PageScripts.documentBytesBody) as? [String: Any])
    #expect(bytes["type"] as? String == "application/pdf")
    #expect(bytes["data"] as? String == "UERG")
}

// MARK: - Annotation overlay scripts

@Test func annotateOverlayRendersClampedBadgesForVisibleInteractiveRefsAndCleansUp() throws {
    let context = try makeDOMContext("""
    [
      makeEl('h1', { id: 'title' }, [makeText('Heading')], { _rect: { left: 10, top: 10, right: 200, bottom: 40, width: 190, height: 30 } }),
      makeEl('button', { id: 'ok-btn' }, [makeText('Save')], { _rect: { left: 20, top: 50, right: 140, bottom: 82, width: 120, height: 32 } }),
      makeEl('a', { id: 'edge-link', href: '/home' }, [makeText('Home')], { _rect: { left: -10, top: -8, right: 80, bottom: 20, width: 90, height: 28 } }),
      makeEl('input', { id: 'corner-input', type: 'text' }, [], { type: 'text', value: '', _rect: { left: 795, top: 595, right: 810, bottom: 610, width: 15, height: 15 } }),
      makeEl('button', { id: 'below-fold' }, [makeText('Load More')], { _rect: { left: 20, top: 1200, right: 120, bottom: 1230, width: 100, height: 30 } }),
      makeEl('button', { id: 'hidden-btn' }, [makeText('Hidden')], { _hidden: true }),
      makeEl('button', { id: 'zero-btn' }, [makeText('Zero')], { _rect: { left: 50, top: 50, right: 50, bottom: 50, width: 0, height: 0 } }),
      makeEl('button', { id: 'transparent-btn' }, [makeText('Invisible')], { _opacity: '0', _rect: { left: 60, top: 60, right: 160, bottom: 90, width: 100, height: 30 } }),
    ]
    """)

    // Add minimal DOM creation/mutation stubs needed by the overlay scripts.
    try JSTestHarness.run(context, """
    window.innerWidth = 800;
    window.innerHeight = 600;
    window.scrollX = 0;
    window.scrollY = 0;
    body.scrollWidth = 800;
    body.scrollHeight = 1400;
    const wireMutation = (node) => {
      node.style = node.style || { cssText: '' };
      node.setAttribute = (k, v) => {
        node.attrs[k] = String(v);
        if (k === 'id') node.id = String(v);
      };
      node.appendChild = (child) => {
        child.parentElement = node;
        child.ownerDocument = document;
        node.childNodes.push(child);
        if (child.nodeType === 1) node.children.push(child);
        return child;
      };
      node.remove = () => {
        if (!node.parentElement) return;
        node.parentElement.childNodes = node.parentElement.childNodes.filter(c => c !== node);
        node.parentElement.children = node.parentElement.children.filter(c => c !== node);
        node.parentElement = null;
      };
      return node;
    };
    wireMutation(body);
    document.createElement = (tag) => {
      const el = makeEl(tag, {}, [], {
        id: '',
        _rect: { left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0 },
      });
      Object.defineProperty(el, 'id', {
        get() { return this.attrs.id || ''; },
        set(v) { this.attrs.id = String(v); },
      });
      Object.defineProperty(el, 'textContent', {
        get() { return this._text || ''; },
        set(v) { this._text = String(v); },
      });
      return wireMutation(el);
    };
    """)

    // 1. Populate snapshot refs first, as screenshot --annotate does.
    _ = try evalJSON(context, PageScripts.snapshot(limit: 0))
    let okResolved = try evalJSON(context, PageScripts.resolveTarget(try selector("#ok-btn")))
    let okRef = try #require(okResolved["ref"] as? String)
    let belowResolved = try evalJSON(context, PageScripts.resolveTarget(try selector("#below-fold")))
    let belowRef = try #require(belowResolved["ref"] as? String)

    // 2. Viewport annotation renders badges only for the 3 visible non-zero interactive elements in 800x600.
    let annotated = try JSTestHarness.evalAsyncJSONString(context, PageScripts.annotate())
    #expect(annotated["count"] as? Int == 3)
    let refs = try #require(annotated["refs"] as? [String])
    #expect(refs.contains(okRef))
    #expect(!refs.contains(belowRef))

    // Verify single overlay container properties and clamped badge positions.
    let inspectOverlay = try evalJSON(context, """
    (() => {
      const overlays = document.querySelectorAll('#\(PageScripts.annotateOverlayID)');
      const ov = overlays[0];
      const badges = ov ? ov.children.map(b => {
        const left = parseFloat((/left:([-\\d.]+)px/.exec(b.style.cssText) || [])[1]);
        const top = parseFloat((/top:([-\\d.]+)px/.exec(b.style.cssText) || [])[1]);
        return { ref: b.getAttribute('data-ref'), text: b.textContent, left, top };
      }) : [];
      return JSON.stringify({
        overlayCount: overlays.length,
        ariaHidden: ov ? ov.getAttribute('aria-hidden') : null,
        css: ov ? ov.style.cssText : '',
        badges,
      });
    })()
    """)
    #expect(inspectOverlay["overlayCount"] as? Int == 1)
    #expect(inspectOverlay["ariaHidden"] as? String == "true")
    let css = try #require(inspectOverlay["css"] as? String)
    #expect(css.contains("pointer-events:none"))
    #expect(css.contains("z-index:2147483647"))
    let badges = try #require(inspectOverlay["badges"] as? [[String: Any]])
    #expect(badges.count == 3)
    for badge in badges {
        let left = try #require(badge["left"] as? Double)
        let top = try #require(badge["top"] as? Double)
        #expect(left >= 0 && left <= 800)
        #expect(top >= 0 && top <= 600)
        #expect(badge["ref"] as? String == badge["text"] as? String)
    }
    // Corner input at (795, 595) must be clamped inward so badge stays inside 800x600.
    let cornerResolved = try evalJSON(context, PageScripts.resolveTarget(try selector("#corner-input")))
    let cornerRef = try #require(cornerResolved["ref"] as? String)
    let cornerBadge = try #require(badges.first { $0["ref"] as? String == cornerRef })
    #expect((cornerBadge["left"] as? Double ?? 999) < 795)
    #expect((cornerBadge["top"] as? Double ?? 999) < 595)

    // 3. Re-annotating with fullPage + extra cross-origin box replaces the single overlay and includes offscreen + extra.
    let full = try JSTestHarness.evalAsyncJSONString(
        context,
        PageScripts.annotate(fullPage: true, extra: [["ref": "e99", "x": 40, "y": 40, "width": 50, "height": 20]])
    )
    #expect(full["count"] as? Int == 5)
    let fullRefs = try #require(full["refs"] as? [String])
    #expect(fullRefs.contains(belowRef))
    #expect(fullRefs.contains("e99"))
    #expect(try JSTestHarness.run(context, "document.querySelectorAll('#\(PageScripts.annotateOverlayID)').length")?.toInt32() == 1)

    // 4. Removal cleans up all overlay nodes, is idempotent, and leaves eN refs valid.
    let removed = try JSTestHarness.evalAsyncJSONString(
        context,
        "(\(PageScripts.removeAnnotations())).then(v => JSON.stringify({ v: JSON.parse(v) }))"
    )
    #expect(removed["v"] as? Bool == true)
    #expect(try JSTestHarness.run(context, "document.querySelectorAll('#\(PageScripts.annotateOverlayID)').length")?.toInt32() == 0)

    let removedAgain = try JSTestHarness.evalAsyncJSONString(
        context,
        "(\(PageScripts.removeAnnotations())).then(v => JSON.stringify({ v: JSON.parse(v) }))"
    )
    #expect(removedAgain["v"] as? Bool == false)

    let stillValid = try evalJSON(context, PageScripts.resolveTarget(try selector(okRef)))
    #expect(stillValid["ok"] as? Bool == true)
    #expect(stillValid["ref"] as? String == okRef)
}

@Test func annotateOverlayClipRegionScrollOffsetAndEmptyPage() throws {
    let context = try makeDOMContext("""
    [
      makeEl('button', { id: 'in-clip' }, [makeText('Inside')], { _rect: { left: 100, top: 80, right: 200, bottom: 110, width: 100, height: 30 } }),
      makeEl('div', { id: 'tab-card', tabindex: '0' }, [makeText('Card')], { _rect: { left: 120, top: 130, right: 220, bottom: 160, width: 100, height: 30 } }),
      makeEl('button', { id: 'out-clip' }, [makeText('Outside')], { _rect: { left: 400, top: 300, right: 500, bottom: 330, width: 100, height: 30 } }),
    ]
    """)

    try JSTestHarness.run(context, """
    window.innerWidth = 800;
    window.innerHeight = 600;
    window.scrollX = 50;
    window.scrollY = 200;
    const wireMutation = (node) => {
      node.style = node.style || { cssText: '' };
      node.setAttribute = (k, v) => {
        node.attrs[k] = String(v);
        if (k === 'id') node.id = String(v);
      };
      node.appendChild = (child) => {
        child.parentElement = node;
        child.ownerDocument = document;
        node.childNodes.push(child);
        if (child.nodeType === 1) node.children.push(child);
        return child;
      };
      node.remove = () => {
        if (!node.parentElement) return;
        node.parentElement.childNodes = node.parentElement.childNodes.filter(c => c !== node);
        node.parentElement.children = node.parentElement.children.filter(c => c !== node);
        node.parentElement = null;
      };
      return node;
    };
    wireMutation(body);
    document.createElement = (tag) => {
      const el = makeEl(tag, {}, [], {
        id: '',
        // Simulate scrolled <html>: overlay at document (0,0) sits at (-scrollX, -scrollY) in viewport coordinates.
        _rect: { left: -50, top: -200, right: -50, bottom: -200, width: 0, height: 0 },
      });
      Object.defineProperty(el, 'id', {
        get() { return this.attrs.id || ''; },
        set(v) { this.attrs.id = String(v); },
      });
      Object.defineProperty(el, 'textContent', {
        get() { return this._text || ''; },
        set(v) { this._text = String(v); },
      });
      return wireMutation(el);
    };
    """)

    _ = try evalJSON(context, PageScripts.snapshot(limit: 0))

    // collectAnnotations includes both native button and tabindex=0 interactive element.
    let collected = try JSTestHarness.evalAsyncJSONString(
        context,
        "(\(PageScripts.collectAnnotations())).then(v => JSON.stringify({ items: JSON.parse(v) }))"
    )
    let items = try #require(collected["items"] as? [[String: Any]])
    #expect(items.count == 3)

    // Clip region in document coords (scrollX=50, scrollY=200) matching viewport box (90..260, 70..200).
    let clipped = try JSTestHarness.evalAsyncJSONString(
        context,
        PageScripts.annotate(clip: (x: 140, y: 270, width: 170, height: 130))
    )
    #expect(clipped["count"] as? Int == 2)

    // Badge for #in-clip (viewport 100, 80) must land at document coords (150, 280) inside the overlay.
    let inClipRef = try #require(try evalJSON(context, PageScripts.resolveTarget(try selector("#in-clip")))["ref"] as? String)
    let pos = try evalJSON(context, """
    (() => {
      const b = document.querySelector('#\(PageScripts.annotateOverlayID)').children.find(n => n.getAttribute('data-ref') === \(PageScripts.jsString(inClipRef)));
      return JSON.stringify({
        left: parseFloat((/left:([-\\d.]+)px/.exec(b.style.cssText) || [])[1]),
        top: parseFloat((/top:([-\\d.]+)px/.exec(b.style.cssText) || [])[1]),
      });
    })()
    """)
    #expect(pos["left"] as? Double == 150)
    #expect(pos["top"] as? Double == 280)

    // Clip region with no matching elements creates zero overlay nodes and removes any previous overlay.
    let empty = try JSTestHarness.evalAsyncJSONString(
        context,
        PageScripts.annotate(clip: (x: 2000, y: 2000, width: 100, height: 100))
    )
    #expect(empty["count"] as? Int == 0)
    #expect(try JSTestHarness.run(context, "document.querySelectorAll('#\(PageScripts.annotateOverlayID)').length")?.toInt32() == 0)
}
