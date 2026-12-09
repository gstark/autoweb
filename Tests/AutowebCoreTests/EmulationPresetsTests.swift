import Foundation
import Testing
import AutowebCore

private func parseRun(_ argv: String...) throws -> Invocation {
    guard case .run(let invocation) = try CLIParser.parse(argv) else {
        Issue.record("expected a command for \(argv)")
        return Invocation(command: "")
    }
    return invocation
}

private func parseError(_ argv: String...) -> String? {
    do {
        _ = try CLIParser.parse(argv)
        return nil
    } catch {
        return "\(error)"
    }
}

@Test func devicePresetLookupMatchesAllBuiltInDevices() throws {
    let expectedIPhoneUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    guard case .preset(let iphone) = try EmulationPresets.device("iphone") else {
        Issue.record("expected preset for iphone")
        return
    }
    #expect(iphone.name == "iphone")
    #expect(iphone.width == 390)
    #expect(iphone.height == 844)
    #expect(iphone.deviceScaleFactor == 3)
    #expect(iphone.mobile == true)
    #expect(iphone.touch == true)
    #expect(iphone.maxTouchPoints == 5)
    #expect(iphone.userAgent == expectedIPhoneUA)
    #expect(iphone.platform == "iPhone")

    guard case .preset(let ipad) = try EmulationPresets.device("ipad") else {
        Issue.record("expected preset for ipad")
        return
    }
    #expect(ipad.name == "ipad")
    #expect(ipad.width == 820)
    #expect(ipad.height == 1180)
    #expect(ipad.deviceScaleFactor == 2)
    #expect(ipad.mobile == true)
    #expect(ipad.touch == true)
    #expect(ipad.maxTouchPoints == 5)
    #expect(ipad.userAgent.contains("iPad"))
    #expect(ipad.platform == "iPad")

    guard case .preset(let pixel) = try EmulationPresets.device("pixel") else {
        Issue.record("expected preset for pixel")
        return
    }
    #expect(pixel.name == "pixel")
    #expect(pixel.width == 412)
    #expect(pixel.height == 915)
    #expect(pixel.deviceScaleFactor == 2.625)
    #expect(pixel.mobile == true)
    #expect(pixel.touch == true)
    #expect(pixel.maxTouchPoints == 5)
    #expect(pixel.userAgent.contains("Pixel"))
    #expect(pixel.userAgent.contains("Android"))
    #expect(pixel.userAgent.contains("Chrome/"))
    #expect(pixel.platform == "Linux armv8l")

    guard case .preset(let desktop) = try EmulationPresets.device("desktop") else {
        Issue.record("expected preset for desktop")
        return
    }
    #expect(desktop.name == "desktop")
    #expect(desktop.width == 1440)
    #expect(desktop.height == 900)
    #expect(desktop.deviceScaleFactor == 1)
    #expect(desktop.mobile == false)
    #expect(desktop.touch == false)
    #expect(desktop.maxTouchPoints == 0)
    #expect(desktop.userAgent == "")
    #expect(desktop.platform == nil)

    #expect(try EmulationPresets.device("off") == .off)
}

@Test func devicePresetLookupIsCaseInsensitiveAndRejectsUnknown() throws {
    if case .preset(let p) = try EmulationPresets.device("  IPhone ") {
        #expect(p.name == "iphone")
    } else {
        Issue.record("expected iphone preset")
    }
    if case .preset(let p) = try EmulationPresets.device("PIXEL") {
        #expect(p.name == "pixel")
    } else {
        Issue.record("expected pixel preset")
    }
    #expect(try EmulationPresets.device("OFF") == .off)

    for bad in ["nokia", "tablet", ""] {
        do {
            _ = try EmulationPresets.device(bad)
            Issue.record("expected error for device '\(bad)'")
        } catch {
            let msg = "\(error)"
            for name in ["iphone", "ipad", "pixel", "desktop", "off"] {
                #expect(msg.contains(name), "error '\(msg)' should mention '\(name)'")
            }
        }
    }
}

@Test func reducedMotionValidationAndAutoReset() throws {
    let reduce = try EmulationPresets.reducedMotion("reduce")
    #expect(reduce == .reduce)
    #expect(reduce.cdpValue == "reduce")

    let noPref = try EmulationPresets.reducedMotion(" NO-PREFERENCE ")
    #expect(noPref == .noPreference)
    #expect(noPref.cdpValue == "no-preference")

    let auto = try EmulationPresets.reducedMotion("Auto")
    #expect(auto == .auto)
    #expect(auto.cdpValue == nil)

    for bad in ["none", "reduced", "yes", ""] {
        do {
            _ = try EmulationPresets.reducedMotion(bad)
            Issue.record("expected error for reduced-motion '\(bad)'")
        } catch {
            let msg = "\(error)"
            #expect(msg.contains("reduce"))
            #expect(msg.contains("no-preference"))
            #expect(msg.contains("auto"))
        }
    }
}

@Test func colorSchemeValidationAndCombinedMediaFeatures() throws {
    #expect(try EmulationPresets.colorScheme("DARK") == .dark)
    #expect(try EmulationPresets.colorScheme("light").cdpValue == "light")
    #expect(try EmulationPresets.colorScheme("auto").cdpValue == nil)
    #expect(throws: Failure.self) {
        _ = try EmulationPresets.colorScheme("sepia")
    }

    #expect(EmulationPresets.emulatedMediaFeatures(colorScheme: nil, reducedMotion: nil).isEmpty)
    #expect(EmulationPresets.emulatedMediaFeatures(colorScheme: "dark", reducedMotion: nil) == [
        ["name": "prefers-color-scheme", "value": "dark"],
    ])
    #expect(EmulationPresets.emulatedMediaFeatures(colorScheme: nil, reducedMotion: "reduce") == [
        ["name": "prefers-reduced-motion", "value": "reduce"],
    ])
    #expect(EmulationPresets.emulatedMediaFeatures(colorScheme: "dark", reducedMotion: "reduce") == [
        ["name": "prefers-color-scheme", "value": "dark"],
        ["name": "prefers-reduced-motion", "value": "reduce"],
    ])
}

@Test func timezoneLocaleAndUserAgentOverrideParsing() throws {
    #expect(try EmulationPresets.timezone("America/New_York") == "America/New_York")
    #expect(try EmulationPresets.timezone("  Asia/Tokyo ") == "Asia/Tokyo")
    #expect(try EmulationPresets.timezone("auto") == nil)
    #expect(try EmulationPresets.timezone("AUTO") == nil)
    #expect(throws: Failure.self) { _ = try EmulationPresets.timezone("") }
    #expect(throws: Failure.self) { _ = try EmulationPresets.timezone("   ") }

    #expect(try EmulationPresets.locale("fr-FR") == "fr-FR")
    #expect(try EmulationPresets.locale(" ja-JP ") == "ja-JP")
    #expect(try EmulationPresets.locale("auto") == nil)
    #expect(throws: Failure.self) { _ = try EmulationPresets.locale("") }

    #expect(try EmulationPresets.userAgent("CustomBot/2.0") == "CustomBot/2.0")
    #expect(try EmulationPresets.userAgent("auto") == nil)
    #expect(try EmulationPresets.userAgent(" AUTO ") == nil)
    #expect(throws: Failure.self) { _ = try EmulationPresets.userAgent("") }
    #expect(throws: Failure.self) { _ = try EmulationPresets.userAgent("Bad\r\nAgent") }
    #expect(throws: Failure.self) { _ = try EmulationPresets.userAgent("Bad\nAgent") }
}

@Test func permissionNameNormalizationAndValidation() throws {
    let expectedMappings: [(String, String)] = [
        ("geolocation", "geolocation"),
        ("notifications", "notifications"),
        ("clipboard-read", "clipboardReadWrite"),
        ("clipboard-write", "clipboardSanitizedWrite"),
        ("camera", "videoCapture"),
        ("microphone", "audioCapture"),
        ("midi", "midi"),
        ("midi-sysex", "midiSysex"),
        ("sensors", "sensors"),
        ("background-sync", "backgroundSync"),
    ]
    for (cliName, cdpName) in expectedMappings {
        #expect(try EmulationPresets.cdpPermission(cliName) == cdpName)
    }

    // Normalization: trimming, lowercasing, underscore -> hyphen, deduplication preserving order.
    #expect(try EmulationPresets.cdpPermission("  Geolocation ") == "geolocation")
    #expect(try EmulationPresets.cdpPermission("clipboard_read") == "clipboardReadWrite")
    #expect(try EmulationPresets.cdpPermission("BACKGROUND_SYNC") == "backgroundSync")
    #expect(try EmulationPresets.cdpPermissions(["camera", "microphone", "CAMERA", "clipboard_read"]) == [
        "videoCapture", "audioCapture", "clipboardReadWrite",
    ])

    // Empty list or unknown permission fails cleanly with valid names.
    #expect(throws: Failure.self) { _ = try EmulationPresets.cdpPermissions([]) }
    do {
        _ = try EmulationPresets.cdpPermissions(["geolocation", "telepathy"])
        Issue.record("expected error for unknown permission 'telepathy'")
    } catch {
        let msg = "\(error)"
        #expect(msg.contains("telepathy"))
        for valid in ["geolocation", "notifications", "clipboard-read", "camera", "microphone"] {
            #expect(msg.contains(valid), "error '\(msg)' should list '\(valid)'")
        }
    }
}

@Test func originExtractionAndValidation() throws {
    #expect(try EmulationPresets.origin(from: "https://example.com/path?q=1#frag") == "https://example.com")
    #expect(try EmulationPresets.origin(from: "HTTP://127.0.0.1:8080/page") == "http://127.0.0.1:8080")
    #expect(try EmulationPresets.origin(from: "http://[::1]:3000/app") == "http://[::1]:3000")

    for bad in ["about:blank", "javascript:alert(1)", "not-a-url", "ftp://files.example.com", ""] {
        #expect(throws: Failure.self) {
            _ = try EmulationPresets.origin(from: bad)
        }
    }
}

@Test func cliParsingForViewportEmulateAndPermissions() throws {
    let emu = try parseRun(
        "viewport", "emulate",
        "--device", "pixel",
        "--color-scheme", "dark",
        "--timezone", "America/New_York",
        "--locale", "fr-FR",
        "--reduced-motion", "reduce",
        "--user-agent", "TestAgent/1.0"
    )
    #expect(emu.command == "viewport emulate")
    #expect(emu.args.isEmpty)
    #expect(emu.options == [
        "color-scheme": "dark",
        "device": "pixel",
        "locale": "fr-FR",
        "reduced-motion": "reduce",
        "timezone": "America/New_York",
        "user-agent": "TestAgent/1.0",
    ])

    let grant = try parseRun("permissions", "grant", "geolocation", "notifications", "--origin", "https://example.com")
    #expect(grant.command == "permissions grant")
    #expect(grant.args == ["geolocation", "notifications"])
    #expect(grant.options == ["origin": "https://example.com"])

    let grantNoOrigin = try parseRun("permissions", "grant", "clipboard-read")
    #expect(grantNoOrigin.command == "permissions grant")
    #expect(grantNoOrigin.args == ["clipboard-read"])
    #expect(grantNoOrigin.options.isEmpty)

    let reset = try parseRun("permissions", "reset")
    #expect(reset.command == "permissions reset")
    #expect(reset.args.isEmpty)

    // Error cases
    #expect(parseError("permissions") == "permissions needs a command: grant, reset; run autoweb help permissions")
    #expect(parseError("permissions", "grant") == "usage: autoweb permissions grant <permission>...")
    #expect(parseError("permissions", "reset", "extra") == "usage: autoweb permissions reset")
    #expect(parseError("permissions", "reset", "--origin", "https://example.com")
            == "permissions reset does not take --origin; run autoweb help permissions reset")
    #expect(parseError("viewport", "emulate", "--origin", "https://example.com")
            == "viewport emulate does not take --origin; run autoweb help viewport emulate")

    // Help & overview coverage
    let helpPerms = try CommandRegistry.help(["permissions"])
    #expect(helpPerms.contains("permissions grant"))
    #expect(helpPerms.contains("permissions reset"))
    let helpEmu = try CommandRegistry.help(["viewport", "emulate"])
    for opt in ["--device", "--color-scheme", "--timezone", "--locale", "--reduced-motion", "--user-agent"] {
        #expect(helpEmu.contains(opt), "viewport emulate help missing \(opt)")
    }
}
