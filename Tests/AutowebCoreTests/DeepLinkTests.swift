import Foundation
import Testing
import AutowebCore

@Test func deepLinkParsesTabs() {
    #expect(DeepLink.parse("autoweb://tab/1") == .tab(1))
    #expect(DeepLink.parse("autoweb://tab/42") == .tab(42))
    #expect(DeepLink.parse("autoweb://tab/42/") == .tab(42))
    #expect(DeepLink.parse("autoweb://tab/%31") == .tab(1))
    #expect(DeepLink.parse("  autoweb://tab/7\n") == .tab(7))
    #expect(DeepLink.parse(URL(string: "autoweb://tab/9")!) == .tab(9))
}

@Test(arguments: [
    "autoweb://tab", "autoweb://tab/", "autoweb://tab/0", "autoweb://tab/-1", "autoweb://tab/+3", "autoweb://tab/abc",
    "autoweb://tab/1.5", "autoweb://tab/1e3", "autoweb://tab/١", "autoweb://tab/3/4",
    "autoweb://tab/99999999999999999999999",
])
func deepLinkRejectsBadTabIds(_ text: String) {
    #expect(DeepLink.parse(text) == nil)
}

@Test func deepLinkParsesSettings() {
    #expect(DeepLink.parse("autoweb://settings") == .settings(.general))
    #expect(DeepLink.parse("autoweb://settings/") == .settings(.general))
    for section in SettingsSection.allCases {
        #expect(DeepLink.parse("autoweb://settings/\(section.rawValue)") == .settings(section))
    }
    #expect(DeepLink.parse("autoweb://settings/Passkeys") == .settings(.passkeys))
}

@Test(arguments: ["autoweb://settings/privacy", "autoweb://settings/general/extra", "autoweb://settings/%20", "autoweb://setting"])
func deepLinkRejectsBadSettings(_ text: String) {
    #expect(DeepLink.parse(text) == nil)
}

@Test func deepLinkIgnoresCaseOfSchemeAndHost() {
    #expect(DeepLink.parse("AUTOWEB://TAB/3") == .tab(3))
    #expect(DeepLink.parse("AutoWeb://Settings/Appearance") == .settings(.appearance))
    #expect(DeepLink.parse("HTTPS://Example.com/a") == .web(URL(string: "HTTPS://Example.com/a")!))
}

@Test func deepLinkParsesWebPages() {
    for text in ["http://example.com", "https://example.com/a?b=1#c", "https://user@example.com:8443/x", "http://[::1]:8080/"] {
        #expect(DeepLink.parse(text) == .web(URL(string: text)!))
    }
}

@Test(arguments: [
    "javascript:alert(1)", "JavaScript://alert(1)", "file:///etc/passwd", "data:text/html,<b>x</b>", "vbscript:x",
    "ftp://example.com", "about:blank", "mailto:a@example.com", "https:", "http:///path", "autoweb:tab/1",
    "autoweb://unknown/1", "autoweb://", "example.com", "", "   ",
])
func deepLinkRejectsOtherUrls(_ text: String) {
    #expect(DeepLink.parse(text) == nil)
}

@Test func deepLinkBuildsUrlsThatParseBack() {
    #expect(DeepLink.url(forTab: 12).absoluteString == "autoweb://tab/12")
    #expect(DeepLink.parse(DeepLink.url(forTab: 12)) == .tab(12))
    #expect(DeepLink.url(forSettings: .extensions).absoluteString == "autoweb://settings/extensions")
    for section in SettingsSection.allCases {
        #expect(DeepLink.parse(DeepLink.url(forSettings: section)) == .settings(section))
    }
}

@Test func settingsSectionIsCodableAsItsName() throws {
    let data = try JSONEncoder().encode([SettingsSection.passkeys])
    #expect(String(decoding: data, as: UTF8.self) == #"["passkeys"]"#)
    #expect(try JSONDecoder().decode([SettingsSection].self, from: data) == [.passkeys])
}
