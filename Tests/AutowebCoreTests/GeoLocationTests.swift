import Foundation
import JavaScriptCore
import Testing
import AutowebCore

/// A page with a real `Geolocation` that records its calls, and a `setTimeout` the test drains by hand.
private func makeGeoContext() throws -> JSContext {
    let context = try #require(JSContext())
    context.evaluateScript("""
    const realCalls = [];
    const timers = [];
    globalThis.setTimeout = (fn) => { timers.push(fn); return timers.length; };
    globalThis.flush = () => { while (timers.length) timers.shift()(); };
    function Geolocation() {}
    Geolocation.prototype.getCurrentPosition = function () { realCalls.push('get'); };
    Geolocation.prototype.watchPosition = function () { realCalls.push('watch'); return 7; };
    Geolocation.prototype.clearWatch = function (id) { realCalls.push('clear:' + id); };
    globalThis.geo = new Geolocation();
    """)
    return context
}

@Test func geoShimScriptIsValidJavaScript() throws {
    for geo in [nil, GeoLocation(latitude: 37.5, longitude: -122.25, accuracy: 3)] {
        let context = try #require(JSContext())
        context.evaluateScript("new Function(\(PageScripts.jsString(GeoLocation.shimScript(for: geo))))")
        #expect(context.exception == nil, "JS syntax error: \(context.exception?.toString() ?? "")")
    }
    #expect(GeoLocation.shimScript(for: nil).contains("__autowebSetGeo(null)"))
}

@Test func geoShimAnswersFromTheSetPositionAndUpdatesWatches() throws {
    let context = try makeGeoContext()
    context.evaluateScript(GeoLocation.shimScript(for: GeoLocation(latitude: 51.5, longitude: -0.125, accuracy: 4)))
    #expect(context.exception == nil)
    context.evaluateScript("""
    const got = [];
    geo.getCurrentPosition((p) => got.push(JSON.stringify(p)));
    const seen = [];
    const id = geo.watchPosition((p) => seen.push(p.coords.latitude));
    flush();
    """)
    #expect(context.evaluateScript("realCalls.length")?.toInt32() == 0)
    let position = try #require(context.evaluateScript("got[0]")?.toString())
    let decoded = try #require(try JSONSerialization.jsonObject(with: Data(position.utf8)) as? [String: Any])
    let coords = try #require(decoded["coords"] as? [String: Double])
    #expect(coords == ["latitude": 51.5, "longitude": -0.125, "accuracy": 4])
    #expect(context.evaluateScript("seen.join(',')")?.toString() == "51.5")

    // Running the shim again moves the position, and the live watch hears it.
    context.evaluateScript(GeoLocation.shimScript(for: GeoLocation(latitude: -33.75, longitude: 151, accuracy: 10)))
    context.evaluateScript("flush()")
    #expect(context.evaluateScript("seen.join(',')")?.toString() == "51.5,-33.75")

    // Clearing a fake watch stays in the shim.
    context.evaluateScript("geo.clearWatch(id)")
    #expect(context.evaluateScript("realCalls.length")?.toInt32() == 0)
}

@Test func geoShimWithNoPositionPassesToTheRealAPI() throws {
    let context = try makeGeoContext()
    context.evaluateScript(GeoLocation.shimScript(for: GeoLocation(latitude: 1, longitude: 2)))
    context.evaluateScript(GeoLocation.shimScript(for: nil))
    context.evaluateScript("""
    geo.getCurrentPosition(() => {});
    const realID = geo.watchPosition(() => {});
    geo.clearWatch(realID);
    flush();
    """)
    #expect(context.exception == nil)
    #expect(context.evaluateScript("realCalls.join(',')")?.toString() == "get,watch,clear:7")
}
