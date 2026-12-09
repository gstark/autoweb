import CoreFoundation
import Foundation

/// Playwright's `storageState` JSON: `cookies` plus per-origin `localStorage`, so `state save` output loads into
/// Playwright and back. Parsing checks JSON types strictly: JSONSerialization returns NSNumber for both numbers and
/// booleans, and `as? Bool` would quietly accept `1` as true.
public struct StorageState: Equatable, Sendable {
    public enum SameSite: String, Equatable, Sendable { case strict = "Strict", lax = "Lax", none = "None" }

    public struct Cookie: Equatable, Sendable {
        public var name: String
        public var value: String
        public var domain: String
        public var path: String
        /// Unix seconds, or nil for a session cookie (Playwright writes -1).
        public var expires: Double?
        public var secure: Bool
        public var httpOnly: Bool
        public var sameSite: SameSite

        public init(name: String, value: String, domain: String, path: String = "/", expires: Double? = nil,
                    secure: Bool = false, httpOnly: Bool = false, sameSite: SameSite = .lax) {
            (self.name, self.value, self.domain, self.path) = (name, value, domain, path)
            (self.expires, self.secure, self.httpOnly, self.sameSite) = (expires, secure, httpOnly, sameSite)
        }
    }

    public struct Item: Equatable, Sendable {
        public var name: String
        public var value: String
        public init(name: String, value: String) { (self.name, self.value) = (name, value) }
    }

    public struct Origin: Equatable, Sendable {
        public var origin: String
        public var localStorage: [Item]
        public init(origin: String, localStorage: [Item]) { (self.origin, self.localStorage) = (origin, localStorage) }
    }

    /// An entry left out of a load. The reason names the field and the expected type, never a value: cookie and
    /// storage values carry session tokens.
    public struct Skipped: Equatable, Sendable {
        public var location: String
        public var reason: String
        public var summary: String { "\(location): \(reason)" }
    }

    public var cookies: [Cookie]
    public var origins: [Origin]
    public var skipped: [Skipped]

    public init(cookies: [Cookie], origins: [Origin], skipped: [Skipped] = []) {
        (self.cookies, self.origins, self.skipped) = (cookies, origins, skipped)
    }

    public static func parse(_ json: String) throws -> StorageState {
        guard let state = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else {
            throw Failure("not storage-state JSON")
        }
        var result = StorageState(cookies: [], origins: [])
        if let raw = state["cookies"] {
            guard let list = raw as? [Any] else { throw Failure("storage-state cookies must be an array") }
            for (index, entry) in list.enumerated() {
                do { result.cookies.append(try cookie(entry)) } catch let failure as Failure {
                    result.skipped.append(Skipped(location: "cookie #\(index + 1)", reason: failure.description))
                }
            }
        }
        if let raw = state["origins"] {
            guard let list = raw as? [Any] else { throw Failure("storage-state origins must be an array") }
            for (index, entry) in list.enumerated() {
                let location = "origin #\(index + 1)"
                do {
                    guard let object = entry as? [String: Any] else { throw Failure("expected object") }
                    let name = try requiredString(object, "origin")
                    guard !name.isEmpty else { throw Failure("origin is empty") }
                    var items: [Item] = []
                    let rawItems = object["localStorage"] ?? [Any]()
                    guard let itemList = rawItems as? [Any] else { throw Failure("localStorage must be an array") }
                    for (itemIndex, rawItem) in itemList.enumerated() {
                        do {
                            guard let item = rawItem as? [String: Any] else { throw Failure("expected object") }
                            items.append(Item(name: try requiredString(item, "name"), value: try optionalString(item, "value") ?? ""))
                        } catch let failure as Failure {
                            result.skipped.append(Skipped(location: "\(location) localStorage #\(itemIndex + 1)", reason: failure.description))
                        }
                    }
                    // An origin whose every item was invalid must not wipe the page's storage with an empty list.
                    if items.isEmpty && !itemList.isEmpty { continue }
                    result.origins.append(Origin(origin: name, localStorage: items))
                } catch let failure as Failure {
                    result.skipped.append(Skipped(location: location, reason: failure.description))
                }
            }
        }
        return result
    }

    /// Playwright's shape, with sorted keys so saved files diff cleanly.
    public func json() -> String {
        let object: [String: Any] = [
            "cookies": cookies.map { cookie in
                [
                    "name": cookie.name, "value": cookie.value, "domain": cookie.domain, "path": cookie.path,
                    "expires": cookie.expires ?? -1, "httpOnly": cookie.httpOnly, "secure": cookie.secure,
                    "sameSite": cookie.sameSite.rawValue,
                ] as [String: Any]
            },
            "origins": origins.map { origin in
                ["origin": origin.origin, "localStorage": origin.localStorage.map { ["name": $0.name, "value": $0.value] }] as [String: Any]
            },
        ]
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    private static func cookie(_ raw: Any) throws -> Cookie {
        guard let entry = raw as? [String: Any] else { throw Failure("expected object") }
        let name = try requiredString(entry, "name")
        guard !name.isEmpty else { throw Failure("name is empty") }
        let value = try optionalString(entry, "value") ?? ""
        let domain = try requiredString(entry, "domain")
        guard !domain.isEmpty else { throw Failure("domain is empty") }
        var expires: Double?
        if let raw = entry["expires"] {
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { throw Failure("expires must be a number") }
            guard number.doubleValue.isFinite else { throw Failure("expires must be a finite number") }
            if number.doubleValue > 0 { expires = number.doubleValue }
        }
        var sameSite = SameSite.lax
        if let raw = try optionalString(entry, "sameSite") {
            guard let parsed = SameSite.allCases.first(where: { $0.rawValue.lowercased() == raw.lowercased() }) else {
                throw Failure("sameSite must be Strict, Lax or None")
            }
            sameSite = parsed
        }
        return Cookie(name: name, value: value, domain: domain, path: try optionalString(entry, "path") ?? "/", expires: expires,
                      secure: try bool(entry, "secure"), httpOnly: try bool(entry, "httpOnly"), sameSite: sameSite)
    }

    private static func requiredString(_ object: [String: Any], _ key: String) throws -> String {
        guard let raw = object[key] else { throw Failure("missing \(key)") }
        guard let value = raw as? String else { throw Failure("\(key) must be a string") }
        return value
    }

    private static func optionalString(_ object: [String: Any], _ key: String) throws -> String? {
        guard let raw = object[key] else { return nil }
        guard let value = raw as? String else { throw Failure("\(key) must be a string") }
        return value
    }

    // CFBoolean is how JSONSerialization marks a real JSON true or false.
    private static func bool(_ object: [String: Any], _ key: String) throws -> Bool {
        guard let raw = object[key] else { return false }
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { throw Failure("\(key) must be a boolean") }
        return number.boolValue
    }
}

extension StorageState.SameSite: CaseIterable {}
