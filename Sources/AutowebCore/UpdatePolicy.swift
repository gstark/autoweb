import CryptoKit
import Foundation

/// A semantic version: `major.minor.patch`, an optional leading `v`, an optional `-pre.release`, and `+build`
/// metadata that never counts. Ordered by the SemVer 2.0 rules.
public struct SemVer: Comparable, CustomStringConvertible, Sendable {
    public let major: Int
    public let minor: Int
    public let patch: Int
    /// The dot-separated identifiers after `-`; empty for a release.
    public let prerelease: [String]

    public init?(_ text: String) {
        var rest = Substring(text.trimmingCharacters(in: .whitespaces))
        if rest.first == "v" || rest.first == "V" { rest = rest.dropFirst() }
        if let plus = rest.firstIndex(of: "+") { rest = rest[..<plus] }
        var pre: [String] = []
        if let dash = rest.firstIndex(of: "-") {
            pre = rest[rest.index(after: dash)...].split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard pre.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") } }) else { return nil }
            rest = rest[..<dash]
        }
        let core = rest.split(separator: ".", omittingEmptySubsequences: false)
        guard core.count == 3, core.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let major = Int(core[0]), let minor = Int(core[1]), let patch = Int(core[2]) else { return nil }
        (self.major, self.minor, self.patch, self.prerelease) = (major, minor, patch, pre)
    }

    public var isPrerelease: Bool { !prerelease.isEmpty }

    public var description: String {
        "\(major).\(minor).\(patch)" + (prerelease.isEmpty ? "" : "-" + prerelease.joined(separator: "."))
    }

    public static func == (a: SemVer, b: SemVer) -> Bool {
        (a.major, a.minor, a.patch) == (b.major, b.minor, b.patch) && a.prerelease == b.prerelease
    }

    public static func < (a: SemVer, b: SemVer) -> Bool {
        if (a.major, a.minor, a.patch) != (b.major, b.minor, b.patch) { return (a.major, a.minor, a.patch) < (b.major, b.minor, b.patch) }
        // A pre-release comes before its release.
        if a.prerelease.isEmpty || b.prerelease.isEmpty { return !a.prerelease.isEmpty && b.prerelease.isEmpty }
        for (x, y) in zip(a.prerelease, b.prerelease) where x != y {
            switch (Int(x), Int(y)) {
            case let (i?, j?): return i < j
            case (.some, nil): return true  // numeric identifiers sort before alphanumeric ones
            case (nil, .some): return false
            case (nil, nil): return x < y
            }
        }
        return a.prerelease.count < b.prerelease.count
    }
}

/// One GitHub release, reduced to what a manual self-update needs.
public struct ReleaseInfo: Equatable, Sendable {
    public let tag: String
    public let version: SemVer
    public let dmgURL: URL
    /// A `<dmg>.sha256` asset, when the release has one.
    public let sha256URL: URL?
    /// The lowercase hex digest GitHub reports for the disk image's asset, when it reports one.
    public let checksum: String?
}

/// Where `autoweb update` looks, and the checks a downloaded release must pass before anything installs it.
public enum UpdatePolicy {
    public static let repository = "gstark/autoweb"
    public static let latestReleaseURL = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!

    /// Hosts a release asset may come from: github.com serves the download link and redirects to GitHub's asset
    /// storage. release-assets.githubusercontent.com replaced objects.githubusercontent.com as that storage in 2025.
    public static let assetHosts: Set<String> = ["github.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com"]

    /// True when `candidate` is a strictly newer version than `current`. A version that does not parse is never newer.
    public static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let candidate = SemVer(candidate), let current = SemVer(current) else { return false }
        return candidate > current
    }

    /// Refuses anything but HTTPS from GitHub's hosts. A github.com link must be one of this repository's release
    /// downloads, so another repository's asset cannot stand in for autoweb's.
    public static func validateAssetURL(_ url: URL) throws {
        guard url.scheme?.lowercased() == "https" else { throw Failure("refusing \(url.absoluteString): not HTTPS") }
        guard url.user == nil, url.password == nil, url.port == nil || url.port == 443 else {
            throw Failure("refusing \(url.absoluteString): unexpected credentials or port")
        }
        guard let host = url.host?.lowercased(), assetHosts.contains(host) else {
            throw Failure("refusing \(url.absoluteString): \(url.host ?? "no host") is not a GitHub download host")
        }
        if host == "github.com", !url.path.hasPrefix("/\(repository)/releases/download/") {
            throw Failure("refusing \(url.absoluteString): not a \(repository) release download")
        }
    }

    /// Reads a GitHub `releases/latest` response. Refuses a draft, a tag that is not a version, a release without
    /// exactly one disk image, a release without a checksum, and any asset URL that fails `validateAssetURL`.
    public static func parseRelease(_ json: Data) throws -> ReleaseInfo {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: String
            let digest: String?
        }
        struct Release: Decodable {
            let tag_name: String
            let draft: Bool?
            let assets: [Asset]
        }
        let release: Release
        do {
            release = try JSONDecoder().decode(Release.self, from: json)
        } catch {
            throw Failure("could not read the release from GitHub: \(error.localizedDescription)")
        }
        guard release.draft != true else { throw Failure("release \(release.tag_name) is a draft") }
        guard let version = SemVer(release.tag_name) else { throw Failure("release tag \(release.tag_name) is not a version") }

        let dmgs = release.assets.filter { $0.name.lowercased().hasSuffix(".dmg") }
        guard dmgs.count == 1, let dmg = dmgs.first else {
            throw Failure("release \(release.tag_name) has \(dmgs.count) disk images; expected one")
        }
        let dmgURL = try url(dmg.browser_download_url)

        let sidecar = release.assets.first { $0.name == dmg.name + ".sha256" }
        let sha256URL = try sidecar.map { try url($0.browser_download_url) }
        var checksum: String?
        if let digest = dmg.digest {
            guard digest.lowercased().hasPrefix("sha256:"), let hex = normalizedHex(String(digest.dropFirst(7))) else {
                throw Failure("release \(release.tag_name) reports a digest that is not SHA-256: \(digest)")
            }
            checksum = hex
        }
        guard sha256URL != nil || checksum != nil else {
            throw Failure("release \(release.tag_name) has no SHA-256 checksum for \(dmg.name); not installed")
        }
        return ReleaseInfo(tag: release.tag_name, version: version, dmgURL: dmgURL, sha256URL: sha256URL, checksum: checksum)
    }

    /// The digest in a `.sha256` file: `<hex>` alone, or `shasum -a 256` output (`<hex>  <name>`).
    public static func parseChecksumFile(_ text: String) -> String? {
        guard let first = text.split(whereSeparator: \.isWhitespace).first else { return nil }
        return normalizedHex(String(first))
    }

    /// Throws unless both are 64-digit SHA-256 hex strings and they match, ignoring case and surrounding whitespace.
    public static func verifyChecksum(expectedHex: String, actualHex: String) throws {
        guard let expected = normalizedHex(expectedHex) else { throw Failure("the expected checksum is not a SHA-256 hex digest") }
        guard let actual = normalizedHex(actualHex) else { throw Failure("the computed checksum is not a SHA-256 hex digest") }
        guard expected == actual else { throw Failure("checksum mismatch: expected \(expected), got \(actual); the download was not installed") }
    }

    public static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Hashes a file in 1 MB reads, so a large disk image never sits in memory whole.
    public static func sha256Hex(ofFileAt path: String) throws -> String {
        guard let handle = FileHandle(forReadingAtPath: path) else { throw Failure("could not read \(path)") }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func normalizedHex(_ text: String) -> String? {
        let hex = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return hex.count == 64 && hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) ? hex : nil
    }

    private static func url(_ text: String) throws -> URL {
        guard let url = URL(string: text) else { throw Failure("refusing \(text): not a URL") }
        try validateAssetURL(url)
        return url
    }
}
