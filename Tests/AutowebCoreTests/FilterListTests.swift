import Foundation
import Testing
import AutowebCore

private let page = "https://news.example.org/article"

private func blocks(_ list: FilterList, _ url: String, page: String? = page, _ type: FilterResourceType = .script) -> Bool {
    list.shouldBlock(url: url, pageURL: page, resourceType: type)
}

@Test func aHostAnchorBlocksTheHostAndItsSubdomainsOnly() {
    let list = FilterList("||ads.example.com^")
    #expect(blocks(list, "https://ads.example.com/a.js"))
    #expect(blocks(list, "https://x.ads.example.com/a.js"))
    #expect(blocks(list, "https://ads.example.com:8443/x"))
    #expect(blocks(list, "http://user@ads.example.com/x"))
    #expect(blocks(list, "https://ads.example.com"))
    #expect(blocks(list, "wss://ads.example.com/socket", .websocket))
    #expect(!blocks(list, "https://badads.example.com/"))
    #expect(!blocks(list, "https://ads.example.com.evil.net/"))
    #expect(!blocks(list, "https://example.com/ads.example.com/"))
}

@Test func aHostAnchorWithAPathOrAPartialHost() {
    let path = FilterList("||example.com/track^")
    #expect(blocks(path, "https://example.com/track"))
    #expect(blocks(path, "https://example.com/track?x=1"))
    #expect(!blocks(path, "https://example.com/tracker"))
    let partial = FilterList("||ads.")
    #expect(blocks(partial, "https://ads.foo.com/x"))
    #expect(blocks(partial, "https://cdn.ads.foo.com/x"))
    #expect(!blocks(partial, "https://myads.foo.com/x"))
}

@Test func exceptionsOverrideBlocks() {
    let list = FilterList("""
    ||tracker.com^
    @@||tracker.com/allowed/
    @@||cdn.tracker.com^$image
    """)
    #expect(blocks(list, "https://tracker.com/pixel.gif", .image))
    #expect(!blocks(list, "https://tracker.com/allowed/lib.js"))
    #expect(!blocks(list, "https://cdn.tracker.com/a.png", .image))
    #expect(blocks(list, "https://cdn.tracker.com/a.js"))
    #expect(list.ruleCount == 1)
    #expect(list.exceptionCount == 2)
}

@Test func importantWinsOverExceptionsAndDocumentExceptionsWinOverAll() {
    let list = FilterList("""
    ||ads.com^$important
    @@||ads.com^
    ||tracker.com^
    @@||trusted.org^$document
    """)
    #expect(blocks(list, "https://ads.com/x.js"))
    #expect(blocks(list, "https://tracker.com/x.js", page: "https://other.org/"))
    #expect(!blocks(list, "https://tracker.com/x.js", page: "https://trusted.org/a"))
    #expect(!blocks(list, "https://ads.com/x.js", page: "https://www.trusted.org/a"))
}

@Test func wildcardsSeparatorsAndAnchors() {
    let list = FilterList("""
    /banner/*/ad_
    ||cdn.site.com^*/pixel.gif
    |https://start.com/ads
    .swf|
    &adtype=
    """)
    #expect(blocks(list, "https://x.com/banner/300x250/ad_1.png", .image))
    #expect(!blocks(list, "https://x.com/banner/ad_1.png", .image))
    #expect(blocks(list, "https://cdn.site.com/a/b/pixel.gif", .image))
    #expect(blocks(list, "https://cdn.site.com/a/b/pixel.gifx", .image))
    #expect(blocks(list, "https://start.com/ads/1"))
    #expect(!blocks(list, "https://x.com/?u=https://start.com/ads"))
    #expect(blocks(list, "https://x.com/movie.swf", .other))
    #expect(!blocks(list, "https://x.com/movie.swf?x=1", .other))
    #expect(blocks(list, "https://x.com/q?a=1&adtype=banner", .xmlhttprequest))
}

@Test func aSeparatorMatchesPunctuationAndTheEndButNotWordCharacters() {
    let list = FilterList("||example.com^ad^")
    #expect(blocks(list, "https://example.com/ad/"))
    #expect(blocks(list, "https://example.com/ad"))
    #expect(blocks(list, "https://example.com/ad?x"))
    #expect(!blocks(list, "https://example.com/ad-x"))
    #expect(!blocks(list, "https://example.com/ad.js"))
    #expect(!blocks(list, "https://example.com/ads"))
}

@Test func matchingIgnoresCase() {
    let list = FilterList("||Ads.Example.com/Banner")
    #expect(blocks(list, "HTTPS://ADS.EXAMPLE.COM/banner.png", .image))
}

@Test func thirdPartyAndFirstParty() {
    let list = FilterList("""
    ||widgets.com^$third-party
    ||self.com/track$~third-party
    """)
    #expect(blocks(list, "https://widgets.com/w.js", page: "https://blog.org/"))
    #expect(!blocks(list, "https://widgets.com/w.js", page: "https://widgets.com/"))
    #expect(!blocks(list, "https://cdn.widgets.com/w.js", page: "https://www.widgets.com/"))
    #expect(blocks(list, "https://self.com/track", page: "https://www.self.com/"))
    #expect(!blocks(list, "https://self.com/track", page: "https://blog.org/"))
    // Different sites under the same two-label public suffix.
    #expect(blocks(FilterList("||a.co.uk^$third-party"), "https://a.co.uk/x", page: "https://b.co.uk/"))
    #expect(!blocks(FilterList("||a.co.uk^$third-party"), "https://cdn.a.co.uk/x", page: "https://www.a.co.uk/"))
    // Multi-label platform suffixes from the shared Domain PSL (e.g. s3.amazonaws.com, up.railway.app).
    #expect(blocks(FilterList("||a.s3.amazonaws.com^$third-party"), "https://a.s3.amazonaws.com/x", page: "https://b.s3.amazonaws.com/"))
    #expect(blocks(FilterList("||a.up.railway.app^$third-party"), "https://a.up.railway.app/x", page: "https://b.up.railway.app/"))
}

@Test func resourceTypes() {
    let list = FilterList("""
    ||s.com^$script
    ||i.com^$image
    ||c.com^$stylesheet
    ||x.com^$xmlhttprequest
    ||x2.com^$xhr
    ||f.com^$subdocument
    ||fo.com^$font
    ||m.com^$media
    ||n.com^$~image
    ||multi.com^$script,image
    """)
    #expect(blocks(list, "https://s.com/a", .script))
    #expect(!blocks(list, "https://s.com/a", .image))
    #expect(blocks(list, "https://i.com/a", .image))
    #expect(!blocks(list, "https://i.com/a", .script))
    #expect(blocks(list, "https://c.com/a", .stylesheet))
    #expect(blocks(list, "https://x.com/a", .xmlhttprequest))
    #expect(blocks(list, "https://x2.com/a", .xmlhttprequest))
    #expect(!blocks(list, "https://x.com/a", .script))
    #expect(blocks(list, "https://f.com/a", .subdocument))
    #expect(!blocks(list, "https://f.com/a", .script))
    #expect(blocks(list, "https://fo.com/a", .font))
    #expect(blocks(list, "https://m.com/a", .media))
    #expect(blocks(list, "https://n.com/a", .script))
    #expect(!blocks(list, "https://n.com/a", .image))
    #expect(blocks(list, "https://multi.com/a", .image))
    #expect(!blocks(list, "https://multi.com/a", .font))
}

@Test func aFilterWithoutATypeNeverBlocksTheTopFrame() {
    let list = FilterList("||site.com^\n||bad.com^$document")
    #expect(!list.shouldBlock(url: "https://site.com/", pageURL: nil, resourceType: .document))
    #expect(list.shouldBlock(url: "https://site.com/frame", pageURL: page, resourceType: .subdocument))
    #expect(list.shouldBlock(url: "https://bad.com/", pageURL: nil, resourceType: .document))
}

@Test func domainOptionAllowsAndDenies() {
    let list = FilterList("""
    ||cdn.com/ad.js$domain=a.com|b.com
    ||cdn.com/pixel$domain=~safe.com
    ||cdn.com/mixed$domain=site.com|~www.site.com
    """)
    #expect(blocks(list, "https://cdn.com/ad.js", page: "https://a.com/"))
    #expect(blocks(list, "https://cdn.com/ad.js", page: "https://sub.b.com/"))
    #expect(!blocks(list, "https://cdn.com/ad.js", page: "https://c.com/"))
    #expect(!blocks(list, "https://cdn.com/ad.js", page: "https://nota.com/"))
    #expect(!blocks(list, "https://cdn.com/ad.js", page: nil))
    #expect(blocks(list, "https://cdn.com/pixel", page: "https://other.com/"))
    #expect(!blocks(list, "https://cdn.com/pixel", page: "https://shop.safe.com/"))
    #expect(blocks(list, "https://cdn.com/mixed", page: "https://m.site.com/"))
    #expect(!blocks(list, "https://cdn.com/mixed", page: "https://www.site.com/"))
    // An exception limited to one site.
    let scoped = FilterList("||t.com^\n@@||t.com^$domain=partner.com")
    #expect(!blocks(scoped, "https://t.com/x", page: "https://partner.com/"))
    #expect(blocks(scoped, "https://t.com/x", page: "https://else.com/"))
}

@Test func commentsCosmeticAndUnsupportedFiltersAreSkipped() {
    let list = FilterList("""
    [Adblock Plus 2.0]
    ! Title: test
    ! ||commented.com^
    example.com##.ad-banner
    ##.sponsored
    example.com#@#.ad
    example.com#?#div:has-text(Ad)
    example.com##+js(nowebrtc)
    example.com$$script[data-ad]
    /ads[0-9]+\\.js/
    ||redirected.com^$redirect=noopjs
    ||csp.com^$csp=script-src 'none'
    ||entity.com^$domain=example.*
    *
    $third-party

    ||kept.com^
    """)
    #expect(list.ruleCount == 1)
    #expect(list.exceptionCount == 0)
    #expect(blocks(list, "https://kept.com/x"))
    #expect(!blocks(list, "https://commented.com/x"))
    #expect(!blocks(list, "https://redirected.com/x"))
    #expect(!blocks(list, "https://entity.com/x", page: "https://example.com/"))
    #expect(!blocks(list, "https://x.com/ads12.js"))
}

@Test func duplicatesCountOnceAcrossLists() {
    var list = FilterList("||a.com^\n||a.com^")
    list.add("||a.com^\n||b.com^")
    #expect(list.ruleCount == 2)
    #expect(FilterList(lists: ["||a.com^", "@@||a.com/ok"]).exceptionCount == 1)
}

@Test func nonWebAddressesAreNeverBlocked() {
    let list = FilterList("||ads.com^\n/ad.js")
    #expect(!blocks(list, "data:text/javascript,ad.js"))
    #expect(!blocks(list, "chrome-extension://ads.com/ad.js"))
    #expect(!blocks(list, "not a url"))
    #expect(blocks(list, "https://x.com/ad.js"))
}

@Test func theBuiltInListBlocksCommonAdsAndTrackers() {
    let list = FilterList.builtIn
    #expect(list.ruleCount > 50)
    #expect(list.ruleCount == FilterList(FilterList.defaultRules).ruleCount)
    #expect(blocks(list, "https://securepubads.g.doubleclick.net/tag/js/gpt.js"))
    #expect(blocks(list, "https://pagead2.googlesyndication.com/pagead/js/adsbygoogle.js"))
    #expect(blocks(list, "https://www.google-analytics.com/analytics.js"))
    #expect(blocks(list, "https://www.googletagmanager.com/gtm.js?id=GTM-X"))
    #expect(blocks(list, "https://connect.facebook.net/en_US/fbevents.js"))
    #expect(blocks(list, "https://www.facebook.com/tr?id=1&ev=PageView", .image))
    #expect(blocks(list, "https://example.org/pagead/js/adsbygoogle.js"))
    #expect(!blocks(list, "https://www.googletagmanager.com/gtm.js", page: "https://www.googletagmanager.com/"))
    #expect(!blocks(list, "https://www.facebook.com/", page: nil, .document))
    #expect(!blocks(list, "https://connect.facebook.net/en_US/sdk.js"))
    #expect(!blocks(list, "https://news.example.org/app.js"))
    #expect(!blocks(list, "https://cdnjs.cloudflare.com/ajax/libs/react/18.3.1/react.js"))
}

@Test func aLargeListMatchesRulesExceptionsAndCleanURLs() {
    var text = (0..<20_000).map { "||ads\($0).tracker\($0 % 97).com^" }
    text += (0..<5_000).map { "/banner\($0)/*/ad_" }
    text += (0..<1_000).map { "@@||ok\($0).com^" }
    let list = FilterList(text.joined(separator: "\n"))
    #expect(list.ruleCount == 25_000)
    #expect(list.exceptionCount == 1_000)

    #expect(blocks(list, "https://x.ads19999.tracker17.com/a.js"))
    #expect(blocks(list, "https://x.com/banner4999/300/ad_1.png", .image))
    // Exception rule @@||ok500.com^ overrides the matching /banner4999/*/ad_ block rule.
    #expect(!blocks(list, "https://ok500.com/banner4999/300/ad_1.png", .image))

    let cleanURLs = (0..<2_000).map { "https://cdn\($0).site.com/assets/app/main.\($0).js?v=1&q=banner" }
    #expect(cleanURLs.allSatisfy { !blocks(list, $0) })
}
