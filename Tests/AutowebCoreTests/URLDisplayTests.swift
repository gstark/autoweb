import Testing
import AutowebCore

@Test func shortDropsSchemeAndRootSlash() {
    #expect(URLDisplay.short("https://example.com/") == "example.com")
    #expect(URLDisplay.short("https://example.com") == "example.com")
    #expect(URLDisplay.short("https://example.com/a/b?q=1#x") == "example.com/a/b")
}

@Test func shortKeepsPort() {
    #expect(URLDisplay.short("http://localhost:8080/app") == "localhost:8080/app")
    #expect(URLDisplay.short("http://127.0.0.1:3000/") == "127.0.0.1:3000")
}

@Test func shortIsEmptyForBlank() {
    #expect(URLDisplay.short("") == "")
    #expect(URLDisplay.short("about:blank") == "")
}

@Test func shortFallsBackWithoutHost() {
    #expect(URLDisplay.short("data:text/html,hi") == "data:text/html,hi")
    #expect(URLDisplay.short("file:///tmp/a.html") == "file:///tmp/a.html")
    #expect(URLDisplay.short("not a url") == "not a url")
}

@Test func hostKeepsPortAndDropsPath() {
    #expect(URLDisplay.host("https://example.com/a/b") == "example.com")
    #expect(URLDisplay.host("http://localhost:8080/app") == "localhost:8080")
    #expect(URLDisplay.host("") == "")
    #expect(URLDisplay.host("about:blank") == "")
    #expect(URLDisplay.host("data:text/html,hi") == "data:text/html,hi")
}

@Test func tabTitlePrefersTitleThenAddressThenNewTab() {
    #expect(URLDisplay.tabTitle(title: "Home", url: "https://example.com/") == "Home")
    #expect(URLDisplay.tabTitle(title: "", url: "https://example.com/docs") == "example.com/docs")
    #expect(URLDisplay.tabTitle(title: "", url: "about:blank") == "New Tab")
    #expect(URLDisplay.tabTitle(title: "", url: "") == "New Tab")
}

@Test func nextAvailableWorkspaceNameSkipsTaken() {
    #expect(WorkspaceName.nextAvailable(taking: []) == "workspace-1")
    #expect(WorkspaceName.nextAvailable(taking: ["workspace-1", "workspace-2"]) == "workspace-3")
    #expect(WorkspaceName.nextAvailable(taking: ["workspace-2", "user"]) == "workspace-1")
    #expect(WorkspaceName.isValid(WorkspaceName.nextAvailable(taking: [])))
}
