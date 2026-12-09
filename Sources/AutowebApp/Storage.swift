import AutowebCore
import Foundation

extension Tab {
    /// Installs or removes a `Page.addScriptToEvaluateOnNewDocument` hook that populates `localStorage` for any
    /// origin waiting in `workspace.pendingStorage` before page scripts run.
    func syncPendingStorageScript() async {
        guard !isClosed, isAttached, let session else { return }
        let cdp = session.cdp
        if let oldID = session.pendingStorageScriptID {
            session.pendingStorageScriptID = nil
            _ = try? await cdp.send("Page.removeScriptToEvaluateOnNewDocument", ["identifier": oldID], timeout: .seconds(5))
        }
        guard let pending = workspace?.pendingStorage, !pending.isEmpty else { return }
        var map: [String: [[String]]] = [:]
        for (origin, items) in pending {
            map[origin] = items.map { [$0.name, $0.value] }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: map, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        let json = String(decoding: data, as: UTF8.self)
        let source = """
            (() => {
              const data = \(json);
              const items = data[location.origin];
              if (!items) return;
              for (const [k, v] of items) {
                try { localStorage.setItem(k, v); } catch {}
              }
            })();
            """
        _ = try? await cdp.send("Page.enable", [:], timeout: .seconds(5))
        if let reply = try? await cdp.send("Page.addScriptToEvaluateOnNewDocument", ["source": source], timeout: .seconds(5)),
           let id = reply["identifier"] as? String {
            session.pendingStorageScriptID = id
        }
    }

    /// Consumes a seeded origin once a load on it finishes, so future reloads keep edits the page made afterwards.
    func consumePendingStorage(for urlString: String) {
        guard let origin = Self.webOrigin(of: urlString),
              let workspace, workspace.pendingStorage[origin] != nil else { return }
        workspace.pendingStorage[origin] = nil
        Task { @MainActor [weak workspace] in
            guard let workspace else { return }
            for tab in workspace.tabs {
                await tab.syncPendingStorageScript()
            }
        }
    }

    static func webOrigin(of urlString: String) -> String? {
        guard let parts = URLComponents(string: urlString),
              let scheme = parts.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = parts.host else { return nil }
        return Address.webOrigin(scheme: scheme, host: host, port: parts.port)
    }
}

/// `cookie` (`list`, `get`, `set`, `delete`, `clear`) and `state` (`save`, `load`).
extension Browser {
    func cookie(_ request: Request) async throws -> Response {
        let (workspace, tab) = try currentTab(request)
        let session = try tab.loadedSession()
        try await session.cdp.start()
        let options = request.options

        switch request.command {
        case "cookie list":
            let cookies = try await readCookies(tab, domain: options["domain"])
            let body = cookies.isEmpty ? "(no cookies)" : cookies.map(Self.formatCookie).joined(separator: "\n")
            return Response(ok: true, sections: [Section("Cookies", body, format: .lines)] + (await context(tab, in: workspace)))

        case "cookie get":
            let name = request.args[0]
            let cookies = try await readCookies(tab, domain: options["domain"]).filter { $0.name == name }
            guard !cookies.isEmpty else { throw Failure("no cookie named \(name)") }
            return Response(ok: true, sections: [Section("Cookies", cookies.map(Self.formatCookie).joined(separator: "\n"), format: .lines)] + (await context(tab, in: workspace)))

        case "cookie set":
            let name = request.args[0]
            let value = request.args[1]
            let domain = options["domain"] ?? URL(string: tab.url)?.host
            guard let domain, !domain.isEmpty else {
                throw Failure("no page to take the domain from; pass --domain")
            }
            let path = options["path"] ?? "/"
            var expires: Double?
            if let rawExpires = options["expires"] {
                guard let seconds = Double(rawExpires), seconds.isFinite else {
                    throw Failure("--expires must be a finite unix timestamp in seconds")
                }
                expires = seconds
            }
            var sameSite = StorageState.SameSite.lax
            if let rawSameSite = options["same-site"] {
                guard let parsed = StorageState.SameSite.allCases.first(where: { $0.rawValue.lowercased() == rawSameSite.lowercased() }) else {
                    throw Failure("--same-site must be Strict, Lax, or None")
                }
                sameSite = parsed
            }
            let cookie = StorageState.Cookie(
                name: name,
                value: value,
                domain: domain,
                path: path,
                expires: expires,
                secure: options["secure"] != nil,
                httpOnly: options["http-only"] != nil,
                sameSite: sameSite
            )
            try await setCookie(tab, cookie)
            return Response(ok: true, sections: [.result("set \(Self.formatCookie(cookie))")] + (await context(tab, in: workspace)))

        case "cookie delete":
            let name = request.args[0]
            let pathFilter = options["path"]
            let matching = try await readCookies(tab, domain: options["domain"]).filter {
                $0.name == name && (pathFilter == nil || $0.path == pathFilter)
            }
            for cookie in matching {
                try await deleteCookie(tab, cookie)
            }
            return Response(ok: true, sections: [.result("deleted \(matching.count) cookie\(matching.count == 1 ? "" : "s")")] + (await context(tab, in: workspace)))

        case "cookie clear":
            if let domain = options["domain"] {
                let matching = try await readCookies(tab, domain: domain)
                for cookie in matching {
                    try await deleteCookie(tab, cookie)
                }
                return Response(ok: true, sections: [.result("cleared \(matching.count) cookie\(matching.count == 1 ? "" : "s") for \(domain)")] + (await context(tab, in: workspace)))
            }
            let count = (try? await readCookies(tab, domain: nil).count) ?? 0
            // Network.clearBrowserCookies scopes to the tab's StoragePartition (AWProfile); Storage.clearCookies hits CEF's global context.
            _ = try await session.cdp.send("Network.clearBrowserCookies")
            return Response(ok: true, sections: [.result("cleared \(count) cookie\(count == 1 ? "" : "s")")] + (await context(tab, in: workspace)))

        default:
            throw Failure("unknown cookie command '\(request.command)'")
        }
    }

    func state(_ request: Request) async throws -> Response {
        let (workspace, tab) = try currentTab(request)
        let session = try tab.loadedSession()
        try await session.cdp.start()

        switch request.command {
        case "state save":
            let cookies = try await readCookies(tab, domain: nil)
            var originMap: [String: [StorageState.Item]] = workspace.pendingStorage
            for openTab in workspace.tabs where Tab.webOrigin(of: openTab.url) != nil {
                guard let json = try? await openTab.liveSession?.cdp.evaluate(Self.readLocalStorageScript, timeout: .seconds(5)),
                      let parsed = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? JSONObject,
                      let origin = parsed["origin"] as? String,
                      let rawItems = parsed["items"] as? [[String]] else { continue }
                originMap[origin] = rawItems.compactMap { pair in
                    pair.count == 2 ? StorageState.Item(name: pair[0], value: pair[1]) : nil
                }
            }
            let origins = originMap.keys.sorted().map { StorageState.Origin(origin: $0, localStorage: originMap[$0] ?? []) }
            let encoded = StorageState(cookies: cookies, origins: origins).json()
            return Response(ok: true, sections: [Section("State", encoded, format: .json)] + (await context(tab, in: workspace)))

        case "state load":
            let parsed = try StorageState.parse(request.args[0])
            var loadedCookies = 0
            for cookie in parsed.cookies {
                try await setCookie(tab, cookie)
                loadedCookies += 1
            }
            var seededNow: [String] = []
            var deferred: [String] = []
            for entry in parsed.origins {
                // An unloaded tab gets the origin's items from `pendingStorage` when it loads again.
                let matchingTabs = workspace.tabs.compactMap { Tab.webOrigin(of: $0.url) == entry.origin ? $0.liveSession : nil }
                if !matchingTabs.isEmpty {
                    let pairs = entry.localStorage.map { [$0.name, $0.value] }
                    let data = try JSONSerialization.data(withJSONObject: pairs, options: [.withoutEscapingSlashes])
                    let itemsJSON = String(decoding: data, as: UTF8.self)
                    let script = """
                        (() => {
                          for (const [k, v] of \(itemsJSON)) { localStorage.setItem(k, v); }
                          return "ok";
                        })()
                        """
                    for openSession in matchingTabs {
                        _ = try await openSession.cdp.evaluate(script, timeout: .seconds(5))
                    }
                    workspace.pendingStorage[entry.origin] = nil
                    seededNow.append(entry.origin)
                } else {
                    workspace.pendingStorage[entry.origin] = entry.localStorage
                    deferred.append(entry.origin)
                }
            }
            for openTab in workspace.tabs where !openTab.isClosed {
                await openTab.syncPendingStorageScript()
            }
            var parts = ["loaded \(loadedCookies) cookie\(loadedCookies == 1 ? "" : "s")"]
            if !seededNow.isEmpty { parts.append("seeded localStorage for \(seededNow.joined(separator: ", "))") }
            if !deferred.isEmpty { parts.append("queued localStorage for \(deferred.joined(separator: ", "))") }
            if !parsed.skipped.isEmpty {
                parts.append("skipped \(parsed.skipped.count) invalid entry/entries")
            }
            return Response(ok: true, sections: [.result(parts.joined(separator: "; "))] + (await context(tab, in: workspace)))

        default:
            throw Failure("unknown state command '\(request.command)'")
        }
    }

    private func readCookies(_ tab: Tab, domain: String?) async throws -> [StorageState.Cookie] {
        let session = try tab.loadedSession()
        // Network.getAllCookies reads the tab's own StoragePartition (AWProfile); Storage.getCookies without
        // browserContextId reads CEF's global context, which misses ephemeral and named profiles.
        let reply = try await session.cdp.send("Network.getAllCookies")
        let raw = reply["cookies"] as? [JSONObject] ?? []
        let all = raw.compactMap(Self.parseCDPCookie)
        guard let domain, !domain.isEmpty else { return all }
        return all.filter { Address.cookieDomain($0.domain, matches: domain) }
    }

    private func setCookie(_ tab: Tab, _ cookie: StorageState.Cookie) async throws {
        let session = try tab.loadedSession()
        var params: JSONObject = [
            "name": cookie.name,
            "value": cookie.value,
            "domain": cookie.domain,
            "path": cookie.path,
            "secure": cookie.secure,
            "httpOnly": cookie.httpOnly,
            "sameSite": cookie.sameSite.rawValue,
        ]
        if let expires = cookie.expires, expires.isFinite, expires > 0 {
            params["expires"] = expires
        }
        let reply = try await session.cdp.send("Network.setCookie", params)
        if let ok = reply["success"] as? Bool, !ok {
            throw Failure("Chrome rejected cookie \(cookie.name) for \(cookie.domain)")
        }
    }

    private func deleteCookie(_ tab: Tab, _ cookie: StorageState.Cookie) async throws {
        let session = try tab.loadedSession()
        _ = try await session.cdp.send("Network.deleteCookies", [
            "name": cookie.name,
            "domain": cookie.domain,
            "path": cookie.path,
        ])
    }

    private static func parseCDPCookie(_ obj: JSONObject) -> StorageState.Cookie? {
        guard let name = obj["name"] as? String,
              let value = obj["value"] as? String,
              let domain = obj["domain"] as? String else { return nil }
        let path = obj["path"] as? String ?? "/"
        let isSession = obj["session"] as? Bool ?? false
        let rawExpires = (obj["expires"] as? NSNumber)?.doubleValue
        let expires: Double? = (isSession || (rawExpires ?? -1) <= 0) ? nil : rawExpires
        let secure = obj["secure"] as? Bool ?? false
        let httpOnly = obj["httpOnly"] as? Bool ?? false
        let rawSameSite = obj["sameSite"] as? String
        let sameSite = rawSameSite.flatMap { raw in
            StorageState.SameSite.allCases.first { $0.rawValue.lowercased() == raw.lowercased() }
        } ?? .lax
        return StorageState.Cookie(
            name: name,
            value: value,
            domain: domain,
            path: path,
            expires: expires,
            secure: secure,
            httpOnly: httpOnly,
            sameSite: sameSite
        )
    }

    private static func formatCookie(_ c: StorageState.Cookie) -> String {
        var parts = ["\(c.name)=\(c.value)", "domain=\(c.domain)", "path=\(c.path)"]
        if let expires = c.expires {
            parts.append("expires=\(Int64(expires.rounded()))")
        } else {
            parts.append("session")
        }
        if c.httpOnly { parts.append("httpOnly") }
        if c.secure { parts.append("secure") }
        parts.append("sameSite=\(c.sameSite.rawValue)")
        return "- " + parts.joined(separator: "; ")
    }

    private static let readLocalStorageScript = """
        (() => {
          const items = [];
          for (let i = 0; i < localStorage.length; i++) {
            const k = localStorage.key(i);
            if (k !== null) items.push([k, localStorage.getItem(k) ?? ""]);
          }
          items.sort((a, b) => a[0].localeCompare(b[0]));
          return JSON.stringify({ origin: location.origin, items });
        })()
        """
}
