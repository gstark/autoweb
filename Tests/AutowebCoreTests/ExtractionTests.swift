import Foundation
import Testing
import AutowebCore

// MARK: - forms

@Test func formsListEachFormWithItsFieldsAndStates() {
    let form = Extraction.Form(
        name: "login", method: "post", action: "https://a.test/login", ref: "e2",
        fields: [
            Extraction.Field(tag: "input", type: "email", name: "email", label: "Email", value: "a@b.test",
                             required: true, ref: "e3"),
            Extraction.Field(tag: "input", type: "checkbox", name: "remember", label: "Remember me", value: "on", checked: true),
            Extraction.Field(tag: "select", type: "select-one", name: "plan", label: "Plan", value: "Pro",
                             options: ["Free", "Pro"], disabled: true),
            Extraction.Field(tag: "input", type: "text", name: "zip", label: "ZIP", value: "",
                             required: true, validationMessage: "Please fill out this field."),
        ])
    #expect(Extraction.formsText([form]) == """
    - form "login" [method=post] [action=https://a.test/login] [ref=e2]
      - input[email] "Email" name="email" value="a@b.test" [required] [ref=e3]
      - input[checkbox] "Remember me" name="remember" value="on" [checked]
      - select "Plan" name="plan" value="Pro" options=["Free","Pro"] [disabled]
      - input[text] "ZIP" name="zip" [required] [invalid: "Please fill out this field."]
    """)
}

@Test func formsMaskPasswordValuesEvenWhenThePageScriptDidNot() {
    let field = Extraction.Field(tag: "input", type: "password", name: "pw", label: "Password", value: "hunter2")
    let text = Extraction.formsText([Extraction.Form(fields: [field])])
    #expect(text.contains(#"value=<hidden>"#))
    #expect(!text.contains("hunter2"))
    // An empty password says nothing: there is nothing to hide.
    let empty = Extraction.Field(tag: "input", type: "password", name: "pw", label: "Password", value: "")
    #expect(!Extraction.formsText([Extraction.Form(fields: [empty])]).contains("value="))
}

@Test func formsGroupControlsOutsideAnyFormAndSayWhenThereAreNone() {
    let loose = Extraction.Form(standalone: true, fields: [Extraction.Field(tag: "textarea", type: "textarea", label: "Note", value: "a\nb")])
    #expect(Extraction.formsText([loose]) == """
    - (fields outside any form)
      - textarea "Note" value="a\\nb"
    """)
    #expect(Extraction.formsText([]) == "(no forms)")
    #expect(Extraction.formsText([Extraction.Form(name: "empty")]) == """
    - form "empty"
      - (no fields)
    """)
}

@Test func formsDecodeFromThePageScriptsJSON() throws {
    let json = #"{"forms":[{"name":"f","fields":[{"tag":"input","type":"password","value":"<hidden>","required":false,"disabled":false}]}]}"#
    let reply = try JSONDecoder().decode(Extraction.FormsReply.self, from: Data(json.utf8))
    #expect(reply.forms.count == 1)
    #expect(reply.forms[0].fields[0].type == "password")
}

// MARK: - tables

@Test func tablesBecomeGitHubMarkdownWithEscapedCells() {
    let table = Extraction.Table(caption: "Prices", headers: ["Plan", "Cost"],
                                 rows: [["Free", "$0"], ["Pro | Team", "line one\nline two"], ["Short"]])
    #expect(Extraction.tablesText([table]) == """
    Table 1: Prices
    | Plan | Cost |
    | --- | --- |
    | Free | $0 |
    | Pro \\| Team | line one line two |
    | Short |  |
    """)
}

@Test func tablesWithoutHeadersGetAnEmptyHeaderRowAndAreNumbered() {
    let a = Extraction.Table(rows: [["a", "b"]])
    let b = Extraction.Table(headers: ["x"], rows: [])
    #expect(Extraction.tablesText([a, b]) == """
    Table 1
    |  |  |
    | --- | --- |
    | a | b |

    Table 2
    | x |
    | --- |
    """)
    #expect(Extraction.tablesText([]) == "(no tables)")
}

// MARK: - links

@Test func linksListTextURLAndRefInPageOrderWithoutDuplicates() {
    let links = [
        Extraction.Link(text: "Home", href: "https://a.test/", ref: "e1"),
        Extraction.Link(text: "Docs", href: "https://a.test/docs"),
        Extraction.Link(text: "Home", href: "https://a.test/"),
        Extraction.Link(text: "", href: "https://a.test/logo"),
    ]
    let result = Extraction.linksText(links, limit: 100)
    #expect(result.text == """
    - "Home" https://a.test/ [ref=e1]
    - "Docs" https://a.test/docs
    - (no text) https://a.test/logo
    """)
    #expect(result.total == 3)
}

@Test func linksStopAtTheLimitAndSayHowManyMore() {
    let links = (1...5).map { Extraction.Link(text: "L\($0)", href: "https://a.test/\($0)") }
    let result = Extraction.linksText(links, limit: 2)
    #expect(result.text == """
    - "L1" https://a.test/1
    - "L2" https://a.test/2
    - (3 more not shown; --max-results 5 shows all)
    """)
    #expect(Extraction.linksText([], limit: 10).text == "(no links)")
}

// MARK: - page scripts

@Test func extractionScriptsCompile() throws {
    for script in [PageScripts.forms(), PageScripts.tables(), PageScripts.links(),
                   PageScripts.forms(target: TargetSelector(kind: .ref("e1")))] {
        try JSTestHarness.assertCompiles(script, asExpression: true)
    }
}

@Test func formsScriptMasksPasswordsAndReadsFieldStates() throws {
    let context = try JSTestHarness.makeDOMContext("""
    [
      makeEl('input', { type: 'password', name: 'pw', 'aria-label': 'Password' }, [],
             { type: 'password', name: 'pw', value: 'hunter2', autocomplete: '', required: true }),
      makeEl('input', { type: 'checkbox', name: 'agree', 'aria-label': 'Agree' }, [],
             { type: 'checkbox', name: 'agree', value: 'on', checked: true, autocomplete: '' }),
      makeEl('input', { type: 'hidden', name: 'csrf' }, [], { type: 'hidden', name: 'csrf', value: 'tok' }),
      makeEl('input', { type: 'email', name: 'mail', 'aria-label': 'Mail' }, [],
             { type: 'email', name: 'mail', value: 'x', autocomplete: '', validationMessage: 'Enter an email.' }),
    ]
    """)
    let raw = try #require(try JSTestHarness.run(context, PageScripts.forms())?.toString())
    #expect(!raw.contains("hunter2"))
    #expect(!raw.contains("csrf"))
    let reply = try JSONDecoder().decode(Extraction.FormsReply.self, from: Data(raw.utf8))
    let fields = try #require(reply.forms.first?.fields)
    #expect(reply.forms.first?.standalone == true)
    #expect(fields.map(\.name) == ["pw", "agree", "mail"])
    #expect(fields[0].value == "<hidden>")
    #expect(fields[0].required == true)
    #expect(fields[1].checked == true)
    #expect(fields[2].validationMessage == "Enter an email.")
}
