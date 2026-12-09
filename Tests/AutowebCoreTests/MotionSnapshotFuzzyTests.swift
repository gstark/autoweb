import CoreGraphics
import Foundation
import Testing
import AutowebCore

@Test func seededMotionRepeatsExactly() {
    var a = Motion(seed: 42), b = Motion(seed: 42)
    let pa = a.path(from: .zero, to: CGPoint(x: 400, y: 300), targetSize: 40)
    let pb = b.path(from: .zero, to: CGPoint(x: 400, y: 300), targetSize: 40)
    #expect(pa.map(\.point) == pb.map(\.point))
    #expect(pa.map(\.pause) == pb.map(\.pause))
}

@Test func pathEndsExactlyOnTargetWithSixtyHertzSteps() {
    var motion = Motion(seed: 7)
    let target = CGPoint(x: 512, y: 384)
    let path = motion.path(from: CGPoint(x: 10, y: 10), to: target, targetSize: 30)
    #expect(path.last?.point == target)
    #expect(path.count > 5)
    let total = path.map(\.pause).reduce(0, +)
    #expect(total > 0.15 && total < 2)
    // A human curve never jumps: no step is more than a third of the whole distance.
    let distance = hypot(target.x - 10, target.y - 10)
    var previous = CGPoint(x: 10, y: 10)
    for step in path {
        #expect(hypot(step.point.x - previous.x, step.point.y - previous.y) < distance / 3)
        previous = step.point
    }
}

@Test func tinyMovesAreOneStep() {
    var motion = Motion(seed: 1)
    let path = motion.path(from: CGPoint(x: 5, y: 5), to: CGPoint(x: 5.2, y: 5), targetSize: 20)
    #expect(path.count == 1)
}

@Test func aimStaysInsideTheTarget() {
    var motion = Motion(seed: 3)
    for _ in 0..<500 {
        let p = motion.aim(center: CGPoint(x: 100, y: 50), size: CGSize(width: 60, height: 20))
        #expect(abs(p.x - 100) <= 24 && abs(p.y - 50) <= 8)
    }
}

@Test func timingsStayInHumanBounds() {
    var motion = Motion(seed: 9)
    for _ in 0..<500 {
        let key = motion.keyDelay(after: "a", next: "b")
        #expect(key >= 0.06 && key <= 2)
        let hold = motion.keyHold()
        #expect(hold >= 0.06 && hold <= 0.2)
        let dwell = motion.dwell()
        #expect(dwell >= 0.04 && dwell <= 1)
    }
    let ticks = motion.wheelTicks(-500)
    #expect(abs(ticks.map(\.delta).reduce(0, +) + 500) < 1e-9)
    #expect(ticks.allSatisfy { $0.delta < 0 })
}

@Test func snapshotDiffShowsChangesUnderTheirParents() {
    let old = """
    - main
      - heading "Cart" [level=1]
      - list
        - listitem "Apple"
      - button "Checkout" [ref=e5]
    """
    let new = """
    - main
      - heading "Cart" [level=1]
      - list
        - listitem "Apple"
        - listitem "Pear"
      - button "Checkout" [ref=e5] [focused]
    """
    #expect(Snapshot.diff(from: old, to: new) == "  - main\n    - list\n+     - listitem \"Pear\"")
    #expect(Snapshot.diff(from: old, to: old) == nil)
    #expect(Snapshot.diff(from: old, to: old.replacingOccurrences(of: "[ref=e5]", with: "[ref=e5] [focused]")) == nil)
    #expect(Snapshot.diff(from: "", to: "- a") == "+ - a")
}

@Test func snapshotDiffPreservesLiteralFocusedTextAndDeduplicatesAncestorsByIndex() {
    // Literal "[focused]" inside page text is NOT stripped, whereas trailing `[ref=...] [focused]` is.
    let before = """
    - main
      - heading "Stay today" [level=1] [ref=e1]
      - button "Go" [ref=e2]
    """
    let after = """
    - main
      - heading "Stay [focused] today" [level=1] [ref=e1]
      - button "Go" [ref=e2] [focused]
    """
    let diff = Snapshot.diff(from: before, to: after)
    #expect(diff == "  - main\n-   - heading \"Stay today\" [level=1] [ref=e1]\n+   - heading \"Stay [focused] today\" [level=1] [ref=e1]")

    // Identical sibling containers (`- list`) both emit their own context header when changes happen in each.
    let twoListsBefore = """
    - main
      - list
        - listitem "A"
      - list
        - listitem "B"
    """
    let twoListsAfter = """
    - main
      - list
        - listitem "A"
        - listitem "A2"
      - list
        - listitem "B"
        - listitem "B2"
    """
    let twoListsDiff = Snapshot.diff(from: twoListsBefore, to: twoListsAfter)
    #expect(twoListsDiff == "  - main\n    - list\n+     - listitem \"A2\"\n    - list\n+     - listitem \"B2\"")
}

@Test func snapshotChangesSectionSummarizesAndCapsDiffAndFetches() throws {
    let base = "- main\n  - button \"Save\" [ref=e1]"
    let focusedOnly = "- main\n  - button \"Save\" [ref=e1] [focused]"
    #expect(Snapshot.changesSection(before: base, after: focusedOnly) == nil)

    let updated = "- main\n  - button \"Save\" [ref=e1]\n  - text: \"Saved\""
    let section = try #require(Snapshot.changesSection(before: base, after: updated, fetches: ["POST /api/save 200"]))
    #expect(section.title == "Changes")
    #expect(section.key == "changes")
    #expect(section.context)
    #expect(section.text.contains("+   - text: \"Saved\""))
    #expect(section.text.contains("- Fetches: POST /api/save 200"))

    let manyLines = (1...30).map { "- text: \"line \($0)\"" }.joined(separator: "\n")
    let capped = try #require(Snapshot.changesSection(before: "", after: manyLines, maxDiffLines: 5))
    #expect(Output.lines(capped.text).count == 6)
    #expect(capped.text.hasSuffix("- (25 more lines; snapshot to see the full tree)"))

    let fetchesOnly = try #require(Snapshot.changesSection(before: base, after: base, fetches: ["GET /api/ping 200"]))
    #expect(fetchesOnly.text == "- Fetches: GET /api/ping 200")
}

@Test func snapshotFindKeepsMatchesWithAncestorsAndFollowers() throws {
    let tree = """
    - main
      - form "Login"
        - heading "Sign in"
        - textbox "Email" [ref=e3]
        - button "Go" [ref=e4]
      - footer
        - link "Help" [ref=e9]
    """
    let found = try #require(Snapshot.find("sign", in: tree, max: 10, after: 1))
    #expect(found.matches == 1)
    #expect(found.tree == "- main\n  - form \"Login\"\n    - heading \"Sign in\"\n    - textbox \"Email\" [ref=e3]")
    #expect(Snapshot.find("nothing", in: tree, max: 10) == nil)
    let capped = try #require(Snapshot.find("\"", in: tree, max: 1, after: 0))
    #expect(capped.tree.hasSuffix("- (4 more; --max-results to see them)"))
}

@Test func snapshotRefLabel() {
    let line: Substring = "  - button \"Save\" [ref=e12]"
    #expect(Snapshot.refLabel(line)?.label == "button \"Save\"")
    #expect(Snapshot.refLabel(line)?.ref == "e12")
    #expect(Snapshot.refLabel("- text \"see [ref=e3]\"") == nil)
    #expect(Snapshot.refLabel("- heading \"T\" [level=2] [ref=e7]")?.ref == "e7")
}

@Test func fuzzyMatchesWordsInOrder() {
    #expect(Fuzzy.score("gh", "logging github") != nil)
    #expect(Fuzzy.score("xyz", "github") == nil)
    // Each word matches on its own; letters within a word must keep their order.
    #expect(Fuzzy.score("hub git", "github") != nil)
    #expect(Fuzzy.score("buh", "github") == nil)
    #expect(Fuzzy.rank("gh", ["logging", "GitHub", "graph"]) == [1, 2])
    #expect(Fuzzy.rank("", ["a", "b"]) == [0, 1])
    // Starts of words beat letters in the middle.
    #expect(Fuzzy.score("sb", "Save Button")! > Fuzzy.score("sb", "subscribe")!)
    #expect(Fuzzy.step(0, by: -1, count: 3) == 2)
    #expect(Fuzzy.step(2, by: 1, count: 3) == 0)
}
