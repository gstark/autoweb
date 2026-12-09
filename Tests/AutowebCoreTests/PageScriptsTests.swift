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
        PageScripts.html5DragBody,
    ]
    let lite = [PageScripts.droppedBody, PageScripts.hasTextBody, PageScripts.loadStateBody, PageScripts.documentBytesBody]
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
