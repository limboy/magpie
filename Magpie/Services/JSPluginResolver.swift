import Foundation

/// Adapts a `JSPluginRuntime` into a `TrackResolver`, normalizing both Magpie
/// and MyGo-style `search` / `stream` payloads and applying `requestHeaders`.
nonisolated final class JSPluginResolver: TrackResolver, @unchecked Sendable {
    let id: String
    let displayName: String
    let runtime: JSPluginRuntime

    init(runtime: JSPluginRuntime) {
        self.runtime = runtime
        self.id = runtime.manifest.id
        self.displayName = runtime.manifest.name
    }

    func updateState(_ record: PluginStateRecord) {
        runtime.updateState(record)
    }

    func invalidate() {
        runtime.invalidate()
    }

    func search(_ candidate: TrackCandidate) async throws -> [ResolverMatch] {
        let query = [candidate.artist, candidate.title]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !query.isEmpty else { return [] }

        var payload: [String: Any] = [
            "query": query,
            "kind": "tracks",
            "offset": 0,
            "title": candidate.title,
            "artist": candidate.artist,
        ]
        if let album = candidate.album { payload["album"] = album }
        if let duration = candidate.duration { payload["duration"] = duration }

        let argData = try JSONSerialization.data(withJSONObject: payload)
        let argJSON = String(data: argData, encoding: .utf8) ?? "{}"
        let responseJSON = try await runtime.call(function: "search", argumentJSON: argJSON, timeout: 12)
        return parseSearchResults(responseJSON)
    }

    func resolveStream(externalID: String) async throws -> ResolvedStream {
        let payload: [String: Any] = [
            "id": externalID,
            "quality": "high",
        ]
        let argData = try JSONSerialization.data(withJSONObject: payload)
        let argJSON = String(data: argData, encoding: .utf8) ?? "{}"
        // Long enough for a source to retry and then fall back to a command, which gets 20 s itself.
        let responseJSON = try await runtime.call(function: "stream", argumentJSON: argJSON, timeout: 35)
        return try parseStreamResult(responseJSON)
    }

    func recommend(seeds: [TrackCandidate], count: Int) async throws -> [ResolverMatch] {
        guard runtime.hasFunction("recommend"), !seeds.isEmpty else { return [] }
        let seedPayloads: [[String: Any]] = seeds.map { seed in
            var dict: [String: Any] = [
                "title": seed.title,
                "artist": seed.artist,
            ]
            if let album = seed.album { dict["album"] = album }
            if let duration = seed.duration { dict["duration"] = duration }
            return dict
        }
        let payload: [String: Any] = [
            "seeds": seedPayloads,
            "count": count,
        ]
        let argData = try JSONSerialization.data(withJSONObject: payload)
        let argJSON = String(data: argData, encoding: .utf8) ?? "{}"
        let responseJSON = try await runtime.call(function: "recommend", argumentJSON: argJSON, timeout: 18)
        return parseSearchResults(responseJSON)
    }

    // MARK: Payload Parsing

    private func parseSearchResults(_ json: String) -> [ResolverMatch] {
        guard let data = json.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data) else {
            return []
        }
        let items: [[String: Any]]
        if let list = raw as? [[String: Any]] {
            items = list
        } else if let dict = raw as? [String: Any], let tracks = dict["tracks"] as? [[String: Any]] {
            items = tracks
        } else {
            return []
        }

        let (settings, storage) = runtime.currentSettingsAndStorage()
        var matches: [ResolverMatch] = []
        for item in items {
            guard let idVal = item["id"] ?? item["externalID"] ?? item["trackId"] else { continue }
            let externalID = Self.stringValue(idVal)
            guard !externalID.isEmpty else { continue }

            let title = (item["title"] as? String ?? item["name"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }

            let artist = Self.extractArtist(from: item)
            let album = Self.extractAlbum(from: item)
            let duration = Self.extractDuration(from: item)
            let artworkURL = Self.extractArtworkURL(from: item)
            let artworkHeaders = artworkURL.map {
                PluginPolicy.requestHeaders(
                    for: $0,
                    kind: "image",
                    manifest: runtime.manifest,
                    settings: settings,
                    storage: storage
                )
            } ?? [:]
            let pageURL = (item["pageUrl"] as? String ?? item["externalPageURL"] as? String)
                .flatMap(URL.init(string:))
                .flatMap { url -> URL? in
                    guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
                    return url
                }
            let isPreview = item["isPreview"] as? Bool ?? false

            matches.append(ResolverMatch(
                externalID: externalID,
                title: title,
                artist: artist,
                album: album,
                duration: duration,
                artworkURL: artworkURL,
                artworkHeaders: artworkHeaders,
                externalPageURL: pageURL,
                isPreview: isPreview
            ))
        }
        return matches
    }

    private func parseStreamResult(_ json: String) throws -> ResolvedStream {
        guard let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let urlString = dict["url"] as? String,
              let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw PluginHostError.invalidReturnValue("stream() must return an object with an http(s) url")
        }

        let (settings, storage) = runtime.currentSettingsAndStorage()
        guard PluginPolicy.isHostAllowed(url.host, patterns: runtime.manifest.permissions.network, settings: settings) else {
            throw PluginHostError.networkPermissionDenied(url.host ?? urlString)
        }

        var headers = PluginPolicy.requestHeaders(
            for: url,
            kind: "audio",
            manifest: runtime.manifest,
            settings: settings,
            storage: storage
        )
        if let returned = dict["headers"] as? [String: Any] {
            for (k, v) in returned {
                headers[k] = String(describing: v)
            }
        }

        let contentType = (dict["contentType"] as? String)
            ?? (dict["type"] as? String).flatMap(Self.mimeType(forShortType:))

        var expiresAt: Date?
        if let seconds = dict["expiresIn"] as? Double, seconds > 0 {
            expiresAt = Date().addingTimeInterval(seconds)
        } else if let ts = dict["expiresAt"] as? Double, ts > 0 {
            // Accept either epoch seconds or epoch milliseconds.
            expiresAt = Date(timeIntervalSince1970: ts > 10_000_000_000 ? ts / 1000 : ts)
        }

        return ResolvedStream(
            url: url,
            headers: headers,
            contentType: contentType,
            expiresAt: expiresAt,
            isPreview: dict["isPreview"] as? Bool ?? false
        )
    }

    private static func stringValue(_ raw: Any) -> String {
        if let s = raw as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let n = raw as? NSNumber { return n.stringValue }
        return String(describing: raw).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractArtist(from item: [String: Any]) -> String {
        if let artist = item["artist"] as? String, !artist.isEmpty {
            return artist.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let artistObj = item["artist"] as? [String: Any], let name = artistObj["name"] as? String {
            return name.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let artists = item["artists"] as? [[String: Any]] {
            return artists.compactMap { $0["name"] as? String }.joined(separator: ", ")
        }
        if let artists = item["artists"] as? [String] {
            return artists.joined(separator: ", ")
        }
        return ""
    }

    private static func extractAlbum(from item: [String: Any]) -> String {
        if let album = item["album"] as? String {
            return album.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let albumObj = item["album"] as? [String: Any], let name = albumObj["name"] as? String ?? albumObj["title"] as? String {
            return name.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ""
    }

    private static func extractDuration(from item: [String: Any]) -> TimeInterval {
        if let ms = item["durationMs"] as? Double, ms > 0 { return ms / 1000 }
        if let raw = item["duration"] as? Double, raw > 0 {
            // MyGo plugins report duration in milliseconds; normal songs are < 10,000 seconds.
            return raw > 10_000 ? raw / 1000 : raw
        }
        return 0
    }

    private static func extractArtworkURL(from item: [String: Any]) -> URL? {
        let raw = item["artworkUrl"] as? String
            ?? item["imageUrl"] as? String
            ?? item["coverUrl"] as? String
            ?? (item["album"] as? [String: Any])?["imageUrl"] as? String
        guard let raw, !raw.isEmpty else { return nil }
        let sized = raw
            .replacingOccurrences(of: "{size}", with: "600")
            .replacingOccurrences(of: "%7Bsize%7D", with: "600", options: .caseInsensitive)
        return URL(string: sized)
    }

    private static func mimeType(forShortType type: String) -> String? {
        switch type.lowercased() {
        case "mp3": "audio/mpeg"
        case "m4a", "mp4": "audio/mp4"
        case "aac": "audio/aac"
        case "flac": "audio/flac"
        case "wav": "audio/wav"
        case "m3u8", "hls": "application/vnd.apple.mpegurl"
        default: nil
        }
    }
}
