import Darwin
import Foundation

/// `autoweb update check|install`: asks GitHub for the latest release and downloads its disk image. It never launches
/// or talks to the app, and it never installs anything itself.
public enum Updater {
    public static func run(install: Bool, updatesFolder: URL) throws -> [Section] {
        let release = try UpdatePolicy.parseRelease(try fetch(UpdatePolicy.latestReleaseURL, timeout: 20))
        let newer = UpdatePolicy.isNewer(release.tag, than: Autoweb.version)
        var fields = ["- Current: \(Autoweb.version)", "- Latest: \(release.version)", "- Disk image: \(release.dmgURL.absoluteString)"]
        guard install, newer else {
            let answer = newer ? "autoweb \(release.version) is available; run autoweb update install" : "autoweb \(Autoweb.version) is up to date"
            return [.result(answer), Section("Update", fields.joined(separator: "\n"), format: .fields, context: true)]
        }
        let expected = try release.checksum ?? {
            guard let url = release.sha256URL,
                  let digest = UpdatePolicy.parseChecksumFile(String(decoding: try fetch(url, timeout: 20), as: UTF8.self)) else {
                throw Failure("the release's .sha256 file holds no SHA-256 digest; not downloaded")
            }
            return digest
        }()
        try PrivateFile.createDirectory(updatesFolder)
        let path = updatesFolder.appendingPathComponent("Autoweb-\(release.version).dmg").path
        try download(release.dmgURL, to: path, expectedSHA256: expected, timeout: 600)
        fields.append("- SHA-256: \(expected) (verified)")
        fields.append("- Next: open the disk image and drag Autoweb.app to /Applications, then quit and reopen Autoweb")
        return [.result(path), Section("Update", fields.joined(separator: "\n"), format: .fields, context: true)]
    }

    /// Checks every redirect before it is followed: a hop that leaves GitHub's release hosts is never requested.
    final class RedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var refusedURL: URL?
        var refused: URL? { lock.withLock { refusedURL } }

        static func allows(_ url: URL?) -> Bool {
            guard let url else { return false }
            return (try? UpdatePolicy.validateAssetURL(url)) != nil
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            guard Self.allows(request.url) else {
                lock.withLock { refusedURL = request.url }
                task.cancel()
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    private static func session(_ guardian: RedirectGuard, timeout: TimeInterval) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = timeout
        return URLSession(configuration: config, delegate: guardian, delegateQueue: nil)
    }

    private static func request(_ url: URL, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: min(timeout, 60))
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("autoweb-cli", forHTTPHeaderField: "User-Agent")
        return request
    }

    /// The failure for a finished task, or nil when it answered 200.
    private static func problem(_ url: URL, _ response: URLResponse?, _ error: Error?, _ guardian: RedirectGuard) -> Failure? {
        let host = url.host ?? "GitHub"
        if let refused = guardian.refused { return Failure("refusing a redirect to \(refused.host ?? "an unknown host")") }
        if let error { return Failure("could not reach \(host): \(error.localizedDescription)") }
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            return Failure("\(host) answered HTTP \(http.statusCode) for \(url.path)")
        }
        return nil
    }

    static func fetch(_ url: URL, timeout: TimeInterval) throws -> Data {
        let guardian = RedirectGuard()
        let session = session(guardian, timeout: timeout)
        defer { session.finishTasksAndInvalidate() }
        let done = DispatchSemaphore(value: 0)
        let result = LockedBox<Result<Data, Failure>>(.failure(Failure("no answer from \(url.host ?? "GitHub")")))
        session.dataTask(with: request(url, timeout: timeout)) { data, response, error in
            result.value = problem(url, response, error, guardian).map { .failure($0) } ?? .success(data ?? Data())
            done.signal()
        }.resume()
        done.wait()
        return try result.value.get()
    }

    /// Streams the file to disk next to `path`, hashes it there in 1 MB reads, and renames it into place only when the
    /// digest matches. The image never sits in memory whole.
    static func download(_ url: URL, to path: String, expectedSHA256: String, timeout: TimeInterval) throws {
        let target = try PrivateFile.validateTarget(path)
        let partial = target.deletingLastPathComponent().appendingPathComponent(".autoweb-download-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: partial) }
        let guardian = RedirectGuard()
        let session = session(guardian, timeout: timeout)
        defer { session.finishTasksAndInvalidate() }
        let done = DispatchSemaphore(value: 0)
        let failure = LockedBox<Failure?>(Failure("no answer from \(url.host ?? "GitHub")"))
        session.downloadTask(with: request(url, timeout: timeout)) { location, response, error in
            if let problem = problem(url, response, error, guardian) {
                failure.value = problem
            } else if let location {
                // The system removes `location` once this handler returns.
                do {
                    try FileManager.default.moveItem(at: location, to: partial)
                    chmod(partial.path, 0o600)
                    failure.value = nil
                } catch {
                    failure.value = Failure("could not keep the download: \(error.localizedDescription)")
                }
            }
            done.signal()
        }.resume()
        done.wait()
        if let problem = failure.value { throw problem }
        try UpdatePolicy.verifyChecksum(expectedHex: expectedSHA256, actualHex: try UpdatePolicy.sha256Hex(ofFileAt: partial.path))
        _ = try PrivateFile.validateTarget(path)
        guard rename(partial.path, path) == 0 else { throw Failure("could not save \(path): \(String(cString: strerror(errno)))") }
    }
}
