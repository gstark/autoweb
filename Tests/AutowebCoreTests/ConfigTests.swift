import Foundation
import Testing
import AutowebCore

@Test func configKeysCoverAllNineSettingsWithExpectedDefaults() throws {
    let expectedRawValues = [
        "autoplay",
        "back-forward-cache",
        "background-audio",
        "images",
        "unload",
        "unload-minutes",
        "close-unused-days",
        "adblock",
        "proxy",
    ]
    #expect(ConfigKey.allCases.map(\.rawValue) == expectedRawValues)

    #expect(ConfigKey.autoplay.defaultValue == .bool(false))
    #expect(ConfigKey.backForwardCache.defaultValue == .bool(true))
    #expect(ConfigKey.backgroundAudio.defaultValue == .bool(false))
    #expect(ConfigKey.images.defaultValue == .bool(true))
    #expect(ConfigKey.unload.defaultValue == .bool(true))
    #expect(ConfigKey.unloadMinutes.defaultValue == .int(30))
    #expect(ConfigKey.closeUnusedDays.defaultValue == .int(7))
    #expect(ConfigKey.adblock.defaultValue == .bool(false))
    #expect(ConfigKey.proxy.defaultValue == .proxy(nil))

    #expect(ConfigKey.autoplay.defaultDisplayValue == "off")
    #expect(ConfigKey.backForwardCache.defaultDisplayValue == "on")
    #expect(ConfigKey.backgroundAudio.defaultDisplayValue == "off")
    #expect(ConfigKey.images.defaultDisplayValue == "on")
    #expect(ConfigKey.unload.defaultDisplayValue == "on")
    #expect(ConfigKey.unloadMinutes.defaultDisplayValue == "30")
    #expect(ConfigKey.closeUnusedDays.defaultDisplayValue == "7")
    #expect(ConfigKey.adblock.defaultDisplayValue == "off")
    #expect(ConfigKey.proxy.defaultDisplayValue == "direct")

    for key in ConfigKey.allCases {
        #expect(try ConfigKey.parse(key.rawValue) == key)
    }

    let unknown = #expect(throws: Failure.self) {
        _ = try ConfigKey.parse("unknown-setting")
    }
    #expect(unknown?.description.contains("unknown-setting") == true)
    #expect(unknown?.description.contains("back-forward-cache") == true)
}

@Test func configValidationAcceptsAndRejectsEveryToggleKey() throws {
    let toggleKeys: [ConfigKey] = [
        .autoplay, .backForwardCache, .backgroundAudio, .images, .unload, .adblock,
    ]
    for key in toggleKeys {
        #expect(try ConfigValue.validate(key: key, rawValue: "on") == .bool(true))
        #expect(try ConfigValue.validate(key: key, rawValue: "ON") == .bool(true))
        #expect(try ConfigValue.validate(key: key, rawValue: "  true ") == .bool(true))
        #expect(try ConfigValue.validate(key: key, rawValue: "off") == .bool(false))
        #expect(try ConfigValue.validate(key: key, rawValue: "OFF") == .bool(false))
        #expect(try ConfigValue.validate(key: key, rawValue: "false") == .bool(false))

        for bad in ["", "   ", "yes", "no", "1", "0", "enabled"] {
            let err = #expect(throws: Failure.self) {
                _ = try ConfigValue.validate(key: key, rawValue: bad)
            }
            #expect(err?.description.contains(key.rawValue) == true)
        }

        #expect(throws: Failure.self) {
            _ = try ConfigValue.validate(key: key, value: .int(1))
        }
        #expect(throws: Failure.self) {
            _ = try ConfigValue.validate(key: key, value: .proxy(nil))
        }
    }
}

@Test func configValidationEnforcesIntegerBounds() throws {
    // unload-minutes: 1...1440
    #expect(try ConfigValue.validate(key: .unloadMinutes, rawValue: "1") == .int(1))
    #expect(try ConfigValue.validate(key: .unloadMinutes, rawValue: "30") == .int(30))
    #expect(try ConfigValue.validate(key: .unloadMinutes, rawValue: " 1440 ") == .int(1440))

    for bad in ["", "  ", "0", "-1", "1441", "30.5", "abc", "on"] {
        let err = #expect(throws: Failure.self) {
            _ = try ConfigValue.validate(key: .unloadMinutes, rawValue: bad)
        }
        #expect(err?.description.contains("unload-minutes") == true)
        #expect(err?.description.contains("1") == true)
        #expect(err?.description.contains("1440") == true)
    }
    #expect(throws: Failure.self) {
        _ = try ConfigValue.validate(key: .unloadMinutes, value: .int(0))
    }
    #expect(throws: Failure.self) {
        _ = try ConfigValue.validate(key: .unloadMinutes, value: .int(1441))
    }
    #expect(throws: Failure.self) {
        _ = try ConfigValue.validate(key: .unloadMinutes, value: .bool(true))
    }

    // close-unused-days: 0...365 (0 disables)
    #expect(try ConfigValue.validate(key: .closeUnusedDays, rawValue: "0") == .int(0))
    #expect(try ConfigValue.validate(key: .closeUnusedDays, rawValue: "7") == .int(7))
    #expect(try ConfigValue.validate(key: .closeUnusedDays, rawValue: "365") == .int(365))

    for bad in ["", "  ", "-1", "366", "7.5", "never", "off"] {
        let err = #expect(throws: Failure.self) {
            _ = try ConfigValue.validate(key: .closeUnusedDays, rawValue: bad)
        }
        #expect(err?.description.contains("close-unused-days") == true)
        #expect(err?.description.contains("0") == true)
        #expect(err?.description.contains("365") == true)
    }
    #expect(throws: Failure.self) {
        _ = try ConfigValue.validate(key: .closeUnusedDays, value: .int(-1))
    }
    #expect(throws: Failure.self) {
        _ = try ConfigValue.validate(key: .closeUnusedDays, value: .int(366))
    }
    #expect(throws: Failure.self) {
        _ = try ConfigValue.validate(key: .closeUnusedDays, value: .bool(false))
    }
}

@Test func configValidationHandlesProxyAndDirect() throws {
    let directValues = ["", "   ", "direct", "DIRECT", " Direct "]
    for raw in directValues {
        let value = try ConfigValue.validate(key: .proxy, rawValue: raw)
        #expect(value == .proxy(nil))
        #expect(value.isDirectProxy)
        #expect(value.proxyValue == nil)
        #expect(value.displayValue == "direct")
    }

    let socks = try ConfigValue.validate(key: .proxy, rawValue: "socks5://127.0.0.1:1080")
    #expect(socks.proxyValue == ProxySpec(kind: .socks5, host: "127.0.0.1", port: 1080))
    #expect(socks.displayValue == "socks5://127.0.0.1:1080")
    #expect(!socks.isDirectProxy)

    let socks5h = try ConfigValue.validate(key: .proxy, rawValue: "socks5h://proxy.example:1080")
    #expect(socks5h.proxyValue?.kind == .socks5)

    let ipv6 = try ConfigValue.validate(key: .proxy, rawValue: "https://[::1]:8443")
    #expect(ipv6.proxyValue == ProxySpec(kind: .https, host: "::1", port: 8443))

    // Username without password allowed unless requireCompleteProxyCredentials is true.
    let userOnly = try ConfigValue.validate(key: .proxy, rawValue: "http://alice@proxy.example:8080")
    #expect(userOnly.proxyValue?.username == "alice")
    #expect(throws: Failure.self) {
        _ = try ConfigValue.validate(
            key: .proxy,
            rawValue: "http://alice@proxy.example:8080",
            requireCompleteProxyCredentials: true
        )
    }

    #expect(throws: Failure.self) {
        _ = try ConfigValue.validate(key: .proxy, value: .bool(false))
    }
}

@Test func proxyPasswordNeverLeaksInErrorsOrDisplayStrings() throws {
    let secret = "Sup3rS3cret-Proxy-P@ss!"
    let authed = try ConfigValue.validate(key: .proxy, rawValue: "http://alice:\(secret)@proxy.example:8080")
    #expect(authed.proxyValue?.password == secret)
    #expect(authed.displayValue == "http://alice@proxy.example:8080")
    #expect(!authed.displayValue.contains(secret))
    #expect(!authed.description.contains(secret))

    let resolved = ConfigResolver.resolve(
        key: .proxy,
        profile: ScopedConfig(name: "work", values: [.proxy: authed])
    )
    #expect(resolved.value == "http://alice@proxy.example:8080")
    #expect(!resolved.value.contains(secret))
    #expect(!resolved.description.contains(secret))
    #expect(!ConfigResolver.formatLine(resolved).contains(secret))

    let badProxyInputs = [
        "ftp://alice:\(secret)@proxy.example:21",
        "http://alice:\(secret)@proxy.example",
        "http://alice:\(secret)@proxy.example:99999",
        "http://:\(secret)@proxy.example:8080",
        "http://alice:\(secret)@proxy.example:8080/path",
        "socks5://alice:\(secret)@:1080",
        "not-a-url-\(secret)",
        "socks5://alice:\(String(repeating: "x", count: 260))@proxy.example:1080",
    ]
    for input in badProxyInputs {
        do {
            _ = try ConfigValue.validate(key: .proxy, rawValue: input)
            Issue.record("expected validation failure for \(input)")
        } catch {
            let message = "\(error)"
            #expect(!message.contains(secret), "password leaked in error: \(message)")
            #expect(!message.contains(String(repeating: "x", count: 20)), "long password leaked in error: \(message)")
        }
    }

    // Passing a proxy ConfigValue with password to a non-proxy key must never echo the password either.
    do {
        _ = try ConfigValue.validate(key: .autoplay, value: authed)
        Issue.record("expected validation failure")
    } catch {
        #expect(!"\(error)".contains(secret))
    }
    do {
        _ = try ConfigValue.validate(key: .unloadMinutes, value: authed)
        Issue.record("expected validation failure")
    } catch {
        #expect(!"\(error)".contains(secret))
    }
}

@Test func precedenceFollowsWorkspaceOverProfileOverGlobalOverDefaultForAllKeys() throws {
    let globalProxy = try ProxySpec.parse("http://global.example:8080")
    let profileProxy = try ProxySpec.parse("socks5://profile.example:1080")
    let workspaceProxy = try ProxySpec.parse("https://workspace.example:8443")

    let globalOverrides: [ConfigKey: ConfigValue] = [
        .autoplay: .bool(true),
        .backForwardCache: .bool(false),
        .backgroundAudio: .bool(true),
        .images: .bool(false),
        .unload: .bool(false),
        .unloadMinutes: .int(60),
        .closeUnusedDays: .int(14),
        .adblock: .bool(true),
        .proxy: .proxy(globalProxy),
    ]
    let profileOverrides = ScopedConfig(name: "work", values: [
        .autoplay: .bool(false),
        .backForwardCache: .bool(true),
        .backgroundAudio: .bool(false),
        .images: .bool(true),
        .unload: .bool(true),
        .unloadMinutes: .int(45),
        .closeUnusedDays: .int(3),
        .adblock: .bool(false),
        .proxy: .proxy(profileProxy),
    ])
    let workspaceOverrides = ScopedConfig(name: "research", values: [
        .autoplay: .bool(true),
        .backForwardCache: .bool(false),
        .backgroundAudio: .bool(true),
        .images: .bool(false),
        .unload: .bool(false),
        .unloadMinutes: .int(15),
        .closeUnusedDays: .int(0),
        .adblock: .bool(true),
        .proxy: .proxy(workspaceProxy),
    ])

    for key in ConfigKey.allCases {
        // Level 4: default
        let d = ConfigResolver.resolve(key: key)
        #expect(d.source == .default)
        #expect(d.typedValue == key.defaultValue)
        #expect(d.value == key.defaultDisplayValue)

        // Level 3: global overrides default
        let g = ConfigResolver.resolve(key: key, global: globalOverrides)
        #expect(g.source == .global)
        #expect(g.typedValue == globalOverrides[key])

        // Level 2: profile overrides global
        let p = ConfigResolver.resolve(key: key, profile: profileOverrides, global: globalOverrides)
        #expect(p.source == .profile("work"))
        #expect(p.typedValue == profileOverrides.values[key])

        // Level 1: workspace overrides profile and global
        let w = ConfigResolver.resolve(
            key: key,
            workspace: workspaceOverrides,
            profile: profileOverrides,
            global: globalOverrides
        )
        #expect(w.source == .workspace("research"))
        #expect(w.typedValue == workspaceOverrides.values[key])

        // Workspace also wins directly over global when no profile is present
        let wg = ConfigResolver.resolve(key: key, workspace: workspaceOverrides, global: globalOverrides)
        #expect(wg.source == .workspace("research"))
        #expect(wg.typedValue == workspaceOverrides.values[key])
    }
}

@Test func explicitDirectProxyAtWorkspaceOverridesProfileProxy() throws {
    let profileProxy = try ProxySpec.parse("socks5://127.0.0.1:1080")
    let profile = ScopedConfig(name: "corp", values: [.proxy: .proxy(profileProxy)])
    let directWorkspace = ScopedConfig(name: "local", values: [.proxy: .proxy(nil)])
    let inheritWorkspace = ScopedConfig(name: "remote", values: [:])

    let directResolved = ConfigResolver.resolve(key: .proxy, workspace: directWorkspace, profile: profile)
    #expect(directResolved.source == .workspace("local"))
    #expect(directResolved.value == "direct")
    #expect(directResolved.typedValue == .proxy(nil))

    let inheritResolved = ConfigResolver.resolve(key: .proxy, workspace: inheritWorkspace, profile: profile)
    #expect(inheritResolved.source == .profile("corp"))
    #expect(inheritResolved.value == "socks5://127.0.0.1:1080")
    #expect(inheritResolved.typedValue == .proxy(profileProxy))
}

@Test func invalidOverrideFallsThroughToNextValidScope() {
    let badWorkspace = ScopedConfig(name: "w", values: [
        .unloadMinutes: .int(9999),
        .autoplay: .int(1),
    ])
    let goodProfile = ScopedConfig(name: "p", values: [
        .unloadMinutes: .int(45),
    ])

    let minutes = ConfigResolver.resolve(key: .unloadMinutes, workspace: badWorkspace, profile: goodProfile)
    #expect(minutes.source == .profile("p"))
    #expect(minutes.typedValue == .int(45))

    let autoplay = ConfigResolver.resolve(key: .autoplay, workspace: badWorkspace, profile: goodProfile)
    #expect(autoplay.source == .default)
    #expect(autoplay.typedValue == .bool(false))
}

@Test func effectiveTabConfigBuildsTypedSnapshotAcrossScopes() throws {
    #expect(ConfigResolver.effective() == .defaults)
    #expect(EffectiveTabConfig.defaults.autoplay == false)
    #expect(EffectiveTabConfig.defaults.backForwardCache == true)
    #expect(EffectiveTabConfig.defaults.backgroundAudio == false)
    #expect(EffectiveTabConfig.defaults.images == true)
    #expect(EffectiveTabConfig.defaults.unload == true)
    #expect(EffectiveTabConfig.defaults.unloadMinutes == 30)
    #expect(EffectiveTabConfig.defaults.closeUnusedDays == 7)
    #expect(EffectiveTabConfig.defaults.adblock == false)
    #expect(EffectiveTabConfig.defaults.proxy == nil)

    let proxy = try ProxySpec.parse("http://user:pw@proxy.example:8080")
    let effective = ConfigResolver.effective(
        workspace: ScopedConfig(name: "w1", values: [
            .autoplay: .bool(true),
            .images: .bool(false),
        ]),
        profile: ScopedConfig(name: "work", values: [
            .images: .bool(true),
            .adblock: .bool(true),
            .proxy: .proxy(proxy),
        ]),
        global: [
            .unloadMinutes: .int(120),
            .closeUnusedDays: .int(0),
            .adblock: .bool(false),
        ]
    )

    #expect(effective.autoplay == true)          // workspace
    #expect(effective.backForwardCache == true)  // default
    #expect(effective.backgroundAudio == false)  // default
    #expect(effective.images == false)           // workspace beats profile
    #expect(effective.unload == true)            // default
    #expect(effective.unloadMinutes == 120)      // global
    #expect(effective.closeUnusedDays == 0)      // global
    #expect(effective.adblock == true)           // profile beats global
    #expect(effective.proxy == proxy)            // profile

    let resolvedAll = ConfigResolver.resolveAll(
        workspace: ScopedConfig(name: "w1", values: [.autoplay: .bool(true)]),
        profile: ScopedConfig(name: "work", values: [.adblock: .bool(true)]),
        global: [.unloadMinutes: .int(120)]
    )
    #expect(resolvedAll.count == ConfigKey.allCases.count)
    #expect(resolvedAll.first(where: { $0.key == .autoplay })?.source == .workspace("w1"))
    #expect(resolvedAll.first(where: { $0.key == .adblock })?.source == .profile("work"))
    #expect(resolvedAll.first(where: { $0.key == .unloadMinutes })?.source == .global)
    #expect(resolvedAll.first(where: { $0.key == .images })?.source == .default)
}

@Test func codableRoundTripForCoreConfigTypes() throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let decoder = JSONDecoder()

    // ConfigScope round-trip
    let scopes: [ConfigScope] = [.default, .global, .profile("work"), .workspace("main")]
    #expect(try decoder.decode([ConfigScope].self, from: encoder.encode(scopes)) == scopes)
    #expect(ConfigScope.default.precedence < ConfigScope.global.precedence)
    #expect(ConfigScope.global.precedence < ConfigScope.profile("p").precedence)
    #expect(ConfigScope.profile("p").precedence < ConfigScope.workspace("w").precedence)

    // ConfigValue round-trip preserves bool vs int distinction (0/1 vs false/true) and direct vs proxy
    let proxy = try ProxySpec.parse("socks5://bob:pw@127.0.0.1:1080")
    let values: [ConfigKey: ConfigValue] = [
        .autoplay: .bool(false),
        .images: .bool(true),
        .unloadMinutes: .int(1),
        .closeUnusedDays: .int(0),
        .proxy: .proxy(nil),
    ]
    let encodedDict = try encoder.encode(values)
    // Verify CodingKeyRepresentable produces a JSON object, not an alternating array.
    let jsonObject = try #require(try JSONSerialization.jsonObject(with: encodedDict) as? [String: Any])
    #expect(jsonObject["close-unused-days"] as? Int == 0)
    #expect(jsonObject["proxy"] as? String == "direct")
    #expect(try decoder.decode([ConfigKey: ConfigValue].self, from: encodedDict) == values)

    let withProxy: [ConfigKey: ConfigValue] = [.proxy: .proxy(proxy)]
    #expect(try decoder.decode([ConfigKey: ConfigValue].self, from: encoder.encode(withProxy)) == withProxy)

    // ResolvedConfig and EffectiveTabConfig round-trip
    let resolved = ConfigResolver.resolve(key: .proxy, profile: ScopedConfig(name: "work", values: withProxy))
    #expect(try decoder.decode(ResolvedConfig.self, from: encoder.encode(resolved)) == resolved)

    let effective = ConfigResolver.effective(profile: ScopedConfig(name: "work", values: withProxy))
    #expect(try decoder.decode(EffectiveTabConfig.self, from: encoder.encode(effective)) == effective)
}

@Test func activeClockIgnoresSleepAndStoppedTimeAcrossLaunches() throws {
    var clock = ActiveClock(accumulatedSeconds: 0, running: true, uptime: 1_000)
    #expect(clock.isRunning)
    #expect(clock.elapsed(at: 1_000) == 0)
    #expect(clock.elapsed(at: 4_600) == 3_600)

    // Sleep for 100_000 seconds: pause before sleep, resume after wake.
    clock.pause(at: 4_600)
    #expect(!clock.isRunning)
    #expect(clock.elapsed(at: 104_600) == 3_600)

    // Calling pause again while paused is a no-op.
    clock.pause(at: 50_000)
    #expect(clock.elapsed(at: 104_600) == 3_600)

    clock.resume(at: 104_600)
    #expect(clock.isRunning)
    #expect(clock.elapsed(at: 104_600) == 3_600)
    #expect(clock.elapsed(at: 105_000) == 4_000)

    // Calling resume again while running does not reset runningSinceUptime.
    clock.resume(at: 105_000)
    #expect(clock.elapsed(at: 105_500) == 4_500)

    // Checkpoint folds active seconds while remaining running.
    let folded = clock.checkpoint(at: 105_500)
    #expect(folded == 4_500)
    #expect(clock.accumulatedSeconds == 4_500)
    #expect(clock.isRunning)
    #expect(clock.elapsed(at: 106_000) == 5_000)

    // Persist before quitting; simulate app stopped for 2 weeks and system reboot (uptime resets to 20).
    let snapshot = clock.persisted(at: 106_000)
    #expect(!snapshot.isRunning)
    #expect(snapshot.accumulatedSeconds == 5_000)

    let data = try JSONEncoder().encode(snapshot)
    var restored = try JSONDecoder().decode(ActiveClock.self, from: data)
    #expect(restored == snapshot)
    #expect(!restored.isRunning)
    #expect(restored.elapsed(at: 20) == 5_000)

    restored.resume(at: 20)
    #expect(restored.elapsed(at: 20) == 5_000)
    #expect(restored.elapsed(at: 120) == 5_100)

    // Resumed factory helper starts running immediately at the new uptime.
    let quick = ActiveClock.resumed(from: snapshot.accumulatedSeconds, at: 20)
    #expect(quick.isRunning)
    #expect(quick.elapsed(at: 120) == 5_100)
}

@Test func activeClockClampsNegativeAndBackwardsUptime() throws {
    let clock = ActiveClock(accumulatedSeconds: -50, running: true, uptime: 500)
    #expect(clock.accumulatedSeconds == 0)
    // Backwards uptime must not yield negative elapsed time.
    #expect(clock.elapsed(at: 400) == 0)

    let corrupt = Data(#"{"accumulatedSeconds":-123.5}"#.utf8)
    let decoded = try JSONDecoder().decode(ActiveClock.self, from: corrupt)
    #expect(decoded.accumulatedSeconds == 0)
}

@Test func activeClockCloseUnusedDaysExpiration() {
    let day = ActiveClock.secondsPerDay
    var clock = ActiveClock(accumulatedSeconds: 0, running: true, uptime: 100)
    let tabUsedAt = clock.elapsed(at: 100) // 0

    // 6 active days -> not expired for 7-day threshold.
    let sixDaysUptime = 100 + 6 * day
    #expect(!clock.isExpired(lastActiveAt: tabUsedAt, closeUnusedDays: 7, at: sixDaysUptime))

    // App sleeps/pauses for 30 days -> still only 6 active days, so NOT expired!
    clock.pause(at: sixDaysUptime)
    let afterMonthSleep = sixDaysUptime + 30 * day
    #expect(!clock.isExpired(lastActiveAt: tabUsedAt, closeUnusedDays: 7, at: afterMonthSleep))

    // Resume and run 1 day minus 1 second -> still not expired.
    clock.resume(at: afterMonthSleep)
    #expect(!clock.isExpired(lastActiveAt: tabUsedAt, closeUnusedDays: 7, at: afterMonthSleep + day - 1))

    // 1 second later -> exactly 7 active days -> expired!
    #expect(clock.isExpired(lastActiveAt: tabUsedAt, closeUnusedDays: 7, at: afterMonthSleep + day))

    // close-unused-days = 0 disables automatic closing regardless of elapsed active time.
    #expect(!clock.isExpired(lastActiveAt: tabUsedAt, closeUnusedDays: 0, at: afterMonthSleep + 1_000 * day))
    #expect(!clock.isExpired(lastActiveAt: tabUsedAt, closeUnusedDays: -1, at: afterMonthSleep + 1_000 * day))

    // A future timestamp never reports negative unused duration or expires.
    #expect(clock.unusedDuration(since: 999_999_999, at: afterMonthSleep + day) == 0)
    #expect(!clock.isExpired(lastActiveAt: 999_999_999, closeUnusedDays: 1, at: afterMonthSleep + day))
}

@Test func configFileReadsWritesPreservesUnknownKeysAndProtectsPermissions() throws {
    let dir = TempDir("config")
    defer { dir.cleanup() }

    let start = Data(#"""
    {
      "global": {
        "adblock": true,
        "unload-minutes": 45,
        "close-unused-days": 30.5,
        "autoplay": 1,
        "future-key": "keep-me"
      },
      "profiles": {
        "work": {
          "autoplay": true,
          "proxy": {"kind": "socks5", "host": "127.0.0.1", "port": 1080}
        },
        "broken": {
          "proxy": {"kind": "ftp", "host": "bad", "port": 21}
        },
        "corrupt-section": 42
      },
      "workspaces": {
        "dev": {
          "proxy": "direct",
          "images": false
        }
      }
    }
    """#.utf8)

    let parsed = try #require(ConfigFile.read(start))
    // Valid entries kept; float for int, int for bool, and unknown future keys skipped cleanly.
    #expect(parsed.global == [.adblock: .bool(true), .unloadMinutes: .int(45)])
    #expect(parsed.profiles["work"] == [
        .autoplay: .bool(true),
        .proxy: .proxy(ProxySpec(kind: .socks5, host: "127.0.0.1", port: 1080)),
    ])
    #expect(parsed.workspaces["dev"] == [.proxy: .proxy(nil), .images: .bool(false)])
    #expect(parsed.unreadableProxies == ["broken", "corrupt-section"])

    // Resolve directly through ConfigFile.
    #expect(parsed.resolve(key: .proxy, workspace: "dev", profile: "work").value == "direct")
    #expect(parsed.resolve(key: .proxy, workspace: "dev", profile: "work").source == .workspace("dev"))
    #expect(parsed.resolve(key: .autoplay, workspace: "dev", profile: "work").source == .profile("work"))
    #expect(parsed.resolve(key: .unloadMinutes, workspace: "dev", profile: "work").source == .global)
    #expect(parsed.effective(workspace: "dev", profile: "work").images == false)

    // Updating a setting preserves unknown future keys and unreadable profile entries.
    let updated = try ConfigFile.setting(.backgroundAudio, to: .bool(true), scope: .workspace("dev"), in: start)
    let rawObject = try #require(try JSONSerialization.jsonObject(with: updated) as? [String: Any])
    #expect((rawObject["global"] as? [String: Any])?["future-key"] as? String == "keep-me")
    let updatedFile = try #require(ConfigFile.read(updated))
    #expect(updatedFile.workspaces["dev"]?[.backgroundAudio] == .bool(true))
    #expect(updatedFile.unreadableProxies == ["broken", "corrupt-section"])

    // Removing a profile drops it cleanly.
    let withoutBroken = try ConfigFile.removing(profile: "broken", in: updated)
    #expect(ConfigFile.read(withoutBroken)?.unreadableProxies == ["corrupt-section"])

    // Modifying default scope or corrupt JSON is refused.
    #expect(throws: Failure.self) {
        _ = try ConfigFile.setting(.autoplay, to: .bool(true), scope: .default, in: start)
    }
    #expect(throws: Failure.self) {
        _ = try ConfigFile.setting(.autoplay, to: .bool(true), scope: .global, in: Data("{".utf8))
    }
    #expect(ConfigFile.read(Data("{".utf8)) == nil)
    #expect(ConfigFile.read(Data(#"{"global": 5}"#.utf8)) == nil)

    // Save writes 0600 via PrivateFile.
    let target = dir.file("config.json")
    try ConfigFile.save(updated, to: target)
    #expect(mode(target.path) == 0o600)
}

@Test func workspaceNameValidatesAllowedCharactersAndLength() throws {
    for valid in ["default", "work_1", "a.b-c", "A", String(repeating: "a", count: 64)] {
        #expect(WorkspaceName.isValid(valid))
        try WorkspaceName.validate(valid)
    }

    for invalid in ["", " ", "a b", "a/b", "work:1", String(repeating: "a", count: 65)] {
        #expect(!WorkspaceName.isValid(invalid))
        let err = #expect(throws: Failure.self) {
            try WorkspaceName.validate(invalid)
        }
        #expect(err?.description == "a workspace name is 1 to 64 letters, digits, dots, dashes or underscores; not '\(invalid)'")
    }
}

@Test func effectiveTabConfigDefaultsMatchConfigKeyDefaults() {
    let d = EffectiveTabConfig.defaults
    #expect(ConfigValue.bool(d.autoplay) == ConfigKey.autoplay.defaultValue)
    #expect(ConfigValue.bool(d.backForwardCache) == ConfigKey.backForwardCache.defaultValue)
    #expect(ConfigValue.bool(d.backgroundAudio) == ConfigKey.backgroundAudio.defaultValue)
    #expect(ConfigValue.bool(d.images) == ConfigKey.images.defaultValue)
    #expect(ConfigValue.bool(d.unload) == ConfigKey.unload.defaultValue)
    #expect(ConfigValue.int(d.unloadMinutes) == ConfigKey.unloadMinutes.defaultValue)
    #expect(ConfigValue.int(d.closeUnusedDays) == ConfigKey.closeUnusedDays.defaultValue)
    #expect(ConfigValue.bool(d.adblock) == ConfigKey.adblock.defaultValue)
    #expect(ConfigValue.proxy(d.proxy) == ConfigKey.proxy.defaultValue)
}

@Test func resolvedConfigValueReflectsTypedValueAndDecodesLegacyPayload() throws {
    var resolved = ResolvedConfig(key: .autoplay, typedValue: .bool(false), source: .default)
    #expect(resolved.value == "off")
    resolved.typedValue = .bool(true)
    #expect(resolved.value == "on")

    // Encoding omits redundant stored `value`, while decoding tolerates older JSON that included it.
    let encoded = try JSONEncoder().encode(resolved)
    let raw = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    #expect(raw["value"] == nil)
    #expect(try JSONDecoder().decode(ResolvedConfig.self, from: encoded) == resolved)

    let legacy = Data(#"{"key":"unload-minutes","value":"stale","typedValue":45,"source":{"global":{}}}"#.utf8)
    let decoded = try JSONDecoder().decode(ResolvedConfig.self, from: legacy)
    #expect(decoded.key == .unloadMinutes)
    #expect(decoded.typedValue == .int(45))
    #expect(decoded.value == "45")
    #expect(decoded.source == .global)
}

@Test func configFileTracksUnreadableProxiesAcrossAllScopes() throws {
    let raw = Data(#"""
    {
      "global": {
        "proxy": {"kind": "ftp", "host": "bad-global", "port": 21}
      },
      "profiles": {
        "ok-prof": { "autoplay": true },
        "bad-prof": { "proxy": 123 },
        "corrupt-prof": "not-an-object"
      },
      "workspaces": {
        "ok-ws": { "images": false },
        "bad-ws": { "proxy": {"kind": "http", "host": "", "port": 0} },
        "corrupt-ws": [1, 2, 3]
      }
    }
    """#.utf8)

    let parsed = try #require(ConfigFile.read(raw))
    #expect(parsed.unreadableProxyScopes == [
        .global,
        .profile("bad-prof"),
        .profile("corrupt-prof"),
        .workspace("bad-ws"),
        .workspace("corrupt-ws"),
    ])
    #expect(parsed.unreadableProxies == ["bad-prof", "corrupt-prof"])
    #expect(parsed.hasUnreadableProxy())
    #expect(parsed.hasUnreadableProxy(workspace: "ok-ws", profile: "ok-prof"))

    // Without a broken global proxy, checks isolate to the requested workspace/profile.
    let scoped = Data(#"""
    {
      "profiles": {
        "ok-prof": { "autoplay": true },
        "bad-prof": { "proxy": "not-direct" }
      },
      "workspaces": {
        "ok-ws": { "images": true },
        "bad-ws": { "proxy": {"kind": "http", "host": "x", "port": 99999} },
        "corrupt-ws": 99
      }
    }
    """#.utf8)

    let parsedScoped = try #require(ConfigFile.read(scoped))
    #expect(parsedScoped.unreadableProxyScopes == [
        .profile("bad-prof"),
        .workspace("bad-ws"),
        .workspace("corrupt-ws"),
    ])
    #expect(!parsedScoped.hasUnreadableProxy(workspace: "ok-ws", profile: "ok-prof"))
    #expect(parsedScoped.hasUnreadableProxy(workspace: "ok-ws", profile: "bad-prof"))
    #expect(parsedScoped.hasUnreadableProxy(workspace: "bad-ws", profile: "ok-prof"))
    #expect(parsedScoped.hasUnreadableProxy(workspace: "corrupt-ws", profile: "ok-prof"))
}

@Test func configFileSettingRejectsNonObjectTopLevelSections() {
    for corrupt in [#"{"global": 5}"#, #"{"profiles": []}"#, #"{"workspaces": "bad"}"#, #"[]"#] {
        #expect(ConfigFile.read(Data(corrupt.utf8)) == nil)
        #expect(throws: Failure.self) {
            _ = try ConfigFile.setting(.autoplay, to: .bool(true), scope: .global, in: Data(corrupt.utf8))
        }
    }
}

@Test func globalProxyIsTheFallbackForNamedProfilesAndEphemeralWorkspaces() throws {
    let json = """
    {
      "global": {"proxy": {"kind": "http", "host": "127.0.0.1", "port": 3128}},
      "profiles": {"local": {"proxy": "direct"}, "corp": {"proxy": {"kind": "socks5", "host": "10.0.0.1", "port": 1080}}},
      "workspaces": {"scratch": {"proxy": {"kind": "http", "host": "10.0.0.2", "port": 8080}}}
    }
    """
    let file = try #require(ConfigFile.read(Data(json.utf8)))

    let named = file.resolve(key: .proxy, profile: "shop")
    #expect(named.source == .global)
    #expect(named.value == "http://127.0.0.1:3128")

    let ephemeral = file.resolve(key: .proxy, workspace: "agent")
    #expect(ephemeral.source == .global)
    #expect(ephemeral.value == "http://127.0.0.1:3128")

    // `direct` on a profile is a value of its own, so it wins over the global proxy.
    let direct = file.resolve(key: .proxy, profile: "local")
    #expect(direct.source == .profile("local"))
    #expect(direct.typedValue.isDirectProxy)

    #expect(file.resolve(key: .proxy, profile: "corp").value == "socks5://10.0.0.1:1080")
    #expect(file.resolve(key: .proxy, workspace: "scratch").value == "http://10.0.0.2:8080")
}

@Test func unreadableGlobalProxyFailsClosedForEveryWorkspaceAndProfile() throws {
    let json = #"{"global": {"proxy": {"kind": "http"}}}"#
    let file = try #require(ConfigFile.read(Data(json.utf8)))
    #expect(file.unreadableProxyScopes.contains(.global))
    #expect(file.hasUnreadableProxy(workspace: "agent"))
    #expect(file.hasUnreadableProxy(profile: "shop"))
    #expect(file.hasUnreadableProxy())
}

@Test func runtimePageKeysResolveFromConfigFileAcrossScopes() throws {
    let json = """
    {
      "global": {"images": false},
      "profiles": {"shop": {"back-forward-cache": false}},
      "workspaces": {"media": {"autoplay": true, "images": true}}
    }
    """
    let file = try #require(ConfigFile.read(Data(json.utf8)))

    let plain = file.effective(workspace: "agent")
    #expect(plain.images == false)
    #expect(plain.autoplay == false)
    #expect(plain.backForwardCache == true)

    let shop = file.effective(workspace: "agent", profile: "shop")
    #expect(shop.backForwardCache == false)
    #expect(shop.images == false)

    let media = file.effective(workspace: "media", profile: "shop")
    #expect(media.autoplay == true)
    #expect(media.images == true)
    #expect(media.backForwardCache == false)
}
