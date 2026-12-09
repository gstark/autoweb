import Foundation

/// A built-in device emulation profile applied via CDP `Emulation.*` methods.
public struct DevicePreset: Equatable, Sendable {
    public let name: String
    public let width: Int
    public let height: Int
    public let deviceScaleFactor: Double
    public let mobile: Bool
    public let touch: Bool
    public let maxTouchPoints: Int
    /// User-Agent string to send to `Emulation.setUserAgentOverride`; empty resets to Chromium's native desktop UA.
    public let userAgent: String
    public let platform: String?

    public init(name: String, width: Int, height: Int, deviceScaleFactor: Double,
                mobile: Bool, touch: Bool, maxTouchPoints: Int, userAgent: String, platform: String?) {
        self.name = name
        self.width = width
        self.height = height
        self.deviceScaleFactor = deviceScaleFactor
        self.mobile = mobile
        self.touch = touch
        self.maxTouchPoints = maxTouchPoints
        self.userAgent = userAgent
        self.platform = platform
    }
}

public enum DeviceEmulation: Equatable, Sendable {
    case preset(DevicePreset)
    case off
}

public enum ColorSchemeEmulation: String, CaseIterable, Equatable, Sendable {
    case dark
    case light
    case auto

    /// Value for CDP `prefers-color-scheme`, or `nil` when resetting to automatic.
    public var cdpValue: String? {
        self == .auto ? nil : rawValue
    }
}

public enum ReducedMotionEmulation: String, CaseIterable, Equatable, Sendable {
    case reduce
    case noPreference = "no-preference"
    case auto

    /// Value for CDP `prefers-reduced-motion`, or `nil` when resetting to automatic.
    public var cdpValue: String? {
        self == .auto ? nil : rawValue
    }
}

/// Pure-Swift device presets, media/environment override validation, and CDP permission mapping.
public enum EmulationPresets {
    public static let iphone = DevicePreset(
        name: "iphone",
        width: 390,
        height: 844,
        deviceScaleFactor: 3,
        mobile: true,
        touch: true,
        maxTouchPoints: 5,
        userAgent: "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
        platform: "iPhone"
    )

    public static let ipad = DevicePreset(
        name: "ipad",
        width: 820,
        height: 1180,
        deviceScaleFactor: 2,
        mobile: true,
        touch: true,
        maxTouchPoints: 5,
        userAgent: "Mozilla/5.0 (iPad; CPU OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
        platform: "iPad"
    )

    public static let pixel = DevicePreset(
        name: "pixel",
        width: 412,
        height: 915,
        deviceScaleFactor: 2.625,
        mobile: true,
        touch: true,
        maxTouchPoints: 5,
        userAgent: "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Mobile Safari/537.36",
        platform: "Linux armv8l"
    )

    public static let desktop = DevicePreset(
        name: "desktop",
        width: 1440,
        height: 900,
        deviceScaleFactor: 1,
        mobile: false,
        touch: false,
        maxTouchPoints: 0,
        userAgent: "",
        platform: nil
    )

    public static let allDevices: [DevicePreset] = [iphone, ipad, pixel, desktop]

    private static let devicesByName: [String: DevicePreset] = Dictionary(
        uniqueKeysWithValues: allDevices.map { ($0.name, $0) }
    )

    /// Ordered CLI permission name to CDP `Browser.PermissionType` mapping.
    private static let permissionEntries: [(cli: String, cdp: String)] = [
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
        ("background-fetch", "backgroundFetch"),
        ("idle-detection", "idleDetection"),
        ("payment-handler", "paymentHandler"),
        ("periodic-background-sync", "periodicBackgroundSync"),
        ("storage-access", "storageAccess"),
        ("local-fonts", "localFonts"),
        ("window-management", "windowManagement"),
        ("display-capture", "displayCapture"),
        ("screen-wake-lock", "wakeLockScreen"),
        ("persistent-storage", "durableStorage"),
    ]

    public static let validPermissionNames: [String] = permissionEntries.map(\.cli)

    private static let permissionsByCLI: [String: String] = Dictionary(
        uniqueKeysWithValues: permissionEntries.map { ($0.cli, $0.cdp) }
    )

    public static func device(_ raw: String) throws -> DeviceEmulation {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value == "off" { return .off }
        if let preset = devicesByName[value] { return .preset(preset) }
        throw Failure("--device must be iphone, ipad, pixel, desktop, or off")
    }

    public static func colorScheme(_ raw: String) throws -> ColorSchemeEmulation {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let parsed = ColorSchemeEmulation(rawValue: value) else {
            throw Failure("--color-scheme must be dark, light, or auto")
        }
        return parsed
    }

    public static func reducedMotion(_ raw: String) throws -> ReducedMotionEmulation {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let parsed = ReducedMotionEmulation(rawValue: value) else {
            throw Failure("--reduced-motion must be reduce, no-preference, or auto")
        }
        return parsed
    }

    /// Builds the `features` array for CDP `Emulation.setEmulatedMedia` so setting one media query never clobbers the other.
    public static func emulatedMediaFeatures(colorScheme: String?, reducedMotion: String?) -> [[String: String]] {
        var features: [[String: String]] = []
        if let colorScheme {
            features.append(["name": "prefers-color-scheme", "value": colorScheme])
        }
        if let reducedMotion {
            features.append(["name": "prefers-reduced-motion", "value": reducedMotion])
        }
        return features
    }

    /// Returns an IANA timezone ID to override, or `nil` when `auto` resets the override.
    public static func timezone(_ raw: String) throws -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw Failure("--timezone cannot be empty; use auto to reset")
        }
        if trimmed.lowercased() == "auto" { return nil }
        return trimmed
    }

    /// Returns a BCP 47 locale tag to override, or `nil` when `auto` resets the override.
    public static func locale(_ raw: String) throws -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw Failure("--locale cannot be empty; use auto to reset")
        }
        if trimmed.lowercased() == "auto" { return nil }
        return trimmed
    }

    /// Returns a User-Agent override string, or `nil` when `auto` resets the override.
    public static func userAgent(_ raw: String) throws -> String? {
        guard !raw.utf8.contains(UInt8(ascii: "\r")), !raw.utf8.contains(UInt8(ascii: "\n")) else {
            throw Failure("--user-agent must not contain CR or LF")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw Failure("--user-agent cannot be empty; use auto to reset")
        }
        if trimmed.lowercased() == "auto" { return nil }
        return trimmed
    }

    /// Normalizes a CLI permission name and maps it to CDP `Browser.PermissionType`.
    public static func cdpPermission(_ raw: String) throws -> String {
        let normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        guard let cdp = permissionsByCLI[normalized] else {
            throw Failure("unknown permission '\(raw)'; valid permissions: \(validPermissionNames.joined(separator: ", "))")
        }
        return cdp
    }

    /// Validates and maps a non-empty list of CLI permission names to unique CDP `Browser.PermissionType` values, preserving order.
    public static func cdpPermissions(_ raw: [String]) throws -> [String] {
        guard !raw.isEmpty else {
            throw Failure("at least one permission is required; valid permissions: \(validPermissionNames.joined(separator: ", "))")
        }
        var seen: Set<String> = []
        var result: [String] = []
        for item in raw {
            let mapped = try cdpPermission(item)
            if seen.insert(mapped).inserted {
                result.append(mapped)
            }
        }
        return result
    }

    /// Extracts a normalized `scheme://host[:port]` origin from an `http://` or `https://` URL.
    public static func origin(from raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let rawHost = components.host, !rawHost.isEmpty else {
            throw Failure("origin must be an http:// or https:// URL (e.g. https://example.com)")
        }
        let host = rawHost.contains(":") && !rawHost.hasPrefix("[") ? "[\(rawHost)]" : rawHost
        if let port = components.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }
}
