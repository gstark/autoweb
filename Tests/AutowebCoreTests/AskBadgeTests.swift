import Testing
import AutowebCore

@Test func dockBadgeIsEmptyWithNobodyWaiting() {
    #expect(AskBadge.dockBadgeLabel(waitingCount: 0) == nil)
    #expect(AskBadge.dockBadgeLabel(waitingCount: -3) == nil)
}

@Test func dockBadgeShowsTheWaitingCount() {
    #expect(AskBadge.dockBadgeLabel(waitingCount: 1) == "1")
    #expect(AskBadge.dockBadgeLabel(waitingCount: 12) == "12")
}

@Test func notificationTitleNamesTheWorkspace() {
    #expect(AskBadge.notificationTitle(workspace: "login") == "Autoweb: login")
}

@Test func notificationIdentifierIsPerWorkspace() {
    #expect(AskBadge.notificationIdentifier(workspace: "login") == "ask-login")
}

@Test func notificationBodyIsOneTrimmedLine() {
    #expect(AskBadge.notificationBody(question: "  Please sign in\n\n  then   click\tDone  ") == "Please sign in then click Done")
}

@Test func notificationBodyTruncatesAt180Characters() {
    let body = AskBadge.notificationBody(question: String(repeating: "word ", count: 100))
    #expect(body.count <= 180)
    #expect(body.hasSuffix("…"))
    // Cut at a word boundary, not inside a word.
    #expect(body.dropLast().hasSuffix("word"))
}

@Test func notificationBodyKeepsAShortQuestionWhole() {
    let question = String(repeating: "a", count: 180)
    #expect(AskBadge.notificationBody(question: question) == question)
}

@Test func notificationBodyHidesSecrets() {
    let body = AskBadge.notificationBody(question: "Is hunter22 the right password?", secrets: ["hunter22"])
    #expect(body == "Is <hidden> the right password?")
}

@Test func transitionReportsANewWaitAsStarted() {
    let wait = AskBadge.Wait(workspace: "a", tabID: 3, question: "Sign in")
    let change = AskBadge.transition(from: [:], to: ["a": wait])
    #expect(change.started == [wait])
    #expect(change.ended.isEmpty)
}

@Test func transitionReportsAGoneWaitAsEnded() {
    let wait = AskBadge.Wait(workspace: "a", tabID: 3, question: "Sign in")
    let change = AskBadge.transition(from: ["a": wait], to: [:])
    #expect(change.started.isEmpty)
    #expect(change.ended == ["a"])
}

@Test func transitionIgnoresAnUnchangedWait() {
    let wait = AskBadge.Wait(workspace: "a", tabID: 3, question: "Sign in")
    let change = AskBadge.transition(from: ["a": wait], to: ["a": wait])
    #expect(change.started.isEmpty)
    #expect(change.ended.isEmpty)
}

@Test func transitionReportsANewQuestionInTheSameWorkspaceAsStarted() {
    let first = AskBadge.Wait(workspace: "a", tabID: 3, question: "Sign in")
    let second = AskBadge.Wait(workspace: "a", tabID: 4, question: "Enter the code")
    let change = AskBadge.transition(from: ["a": first], to: ["a": second])
    #expect(change.started == [second])
    #expect(change.ended.isEmpty)
}

@Test func transitionSortsStartedAndEndedByWorkspace() {
    let b = AskBadge.Wait(workspace: "b", tabID: 2, question: "q")
    let a = AskBadge.Wait(workspace: "a", tabID: 1, question: "q")
    let gone = AskBadge.Wait(workspace: "z", tabID: 9, question: "q")
    let gone2 = AskBadge.Wait(workspace: "y", tabID: 8, question: "q")
    let change = AskBadge.transition(from: ["z": gone, "y": gone2], to: ["b": b, "a": a])
    #expect(change.started == [a, b])
    #expect(change.ended == ["y", "z"])
}
