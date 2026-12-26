import Foundation

/// Host-side scoring and filtering for matching a recommended `TrackCandidate`
/// against local library tracks or external resolver search results.
nonisolated enum TrackMatcher {
    static let defaultExternalThreshold = 0.62
    static let defaultLocalThreshold = 0.74

    /// Variant terms heavily penalized unless the target candidate explicitly asks for them.
    private static let penaltyTerms: [String] = [
        "live", "cover", "karaoke", "instrumental", "remix", "acoustic",
        "sped up", "slowed", "reverb", "nightcore", "8d", "tribute",
        "lullaby", "piano version", "guitar version", "orchestral",
        "music box", "backing track", "ringtone", "dj mix",
        "伴奏", "翻唱", "现场", "纯音乐", "钢琴版", "串烧", "铃声", "消音",
    ]

    /// Canonical dedupe key for radio history / seed exclusion.
    static func dedupeKey(title: String, artist: String) -> String {
        "\(normalizeArtist(artist))|\(normalizeTitle(title))"
    }

    static func dedupeKey(_ track: Track) -> String {
        dedupeKey(title: track.title, artist: track.artist)
    }

    static func dedupeKey(_ candidate: TrackCandidate) -> String {
        dedupeKey(title: candidate.title, artist: candidate.artist)
    }

    static func normalizeTitle(_ raw: String) -> String {
        var text = fold(raw)
        // These regexes are slow and a whole library goes through here, so
        // each runs only on titles with a character or word it needs.
        if text.contains(where: { "([{".contains($0) }) {
            text = text.replacing(
                /\s*[\(\[\{][^\)\]\}]*(?:remaster(?:ed)?|deluxe|explicit|clean|mono|stereo|single version|album version|radio edit|bonus track|anniversary|edition|feat\.?|ft\.?|with\s)[^\)\]\}]*[\)\]\}]\s*/,
                with: " "
            )
        }
        if text.contains(where: { "-–—".contains($0) }) {
            text = text.replacing(
                /\s*[-–—]\s*(?:\d{4}\s+)?(?:remaster(?:ed)?(?:\s+\d{4})?|radio edit|single version|album version|explicit|clean|deluxe.*|mono|stereo)\s*$/,
                with: ""
            )
        }
        return cleanPunctuation(removingFeaturedArtists(text))
    }

    static func normalizeArtist(_ raw: String) -> String {
        cleanPunctuation(removingFeaturedArtists(fold(raw)))
    }

    /// Cuts a trailing "feat. X" credit from folded text.
    private static func removingFeaturedArtists(_ text: String) -> String {
        guard text.contains("feat") || text.contains("ft") else { return text }
        return text.replacing(/\s+(?:feat\.?|ft\.?|featuring)\s+.*$/, with: "")
    }

    /// Splits a multi-artist credit ("A & B", "A, B", "A / B") into normalized parts.
    static func artistParts(_ raw: String) -> [String] {
        let folded = fold(raw)
        guard folded.contains(where: { ",&/x·、".contains($0) })
                || folded.contains("feat") || folded.contains("ft") || folded.contains("and") else {
            return [cleanPunctuation(folded)].filter { !$0.isEmpty }
        }
        let separators = /\s*(?:,|&|\/|\bfeat\.?\b|\bft\.?\b|\bfeaturing\b|\band\b|\bx\b|·|、)\s*/
        let parts = folded
            .replacing(separators, with: "\n")
            .split(separator: "\n")
            .map { cleanPunctuation(String($0)) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? [cleanPunctuation(folded)].filter { !$0.isEmpty } : parts
    }

    /// Scores how well a candidate track matches a target recommendation (0...1).
    static func score(
        candidate: TrackCandidate,
        title: String,
        artist: String,
        album: String = "",
        duration: TimeInterval = 0,
        isPreview: Bool = false
    ) -> Double {
        let targetTitle = normalizeTitle(candidate.title)
        let actualTitle = normalizeTitle(title)
        guard !targetTitle.isEmpty, !actualTitle.isEmpty else { return 0 }

        let titleSim = similarity(targetTitle, actualTitle)
        if titleSim < 0.35 { return 0 }

        let targetArtist = normalizeArtist(candidate.artist)
        let actualArtist = normalizeArtist(artist)
        let artistSim: Double
        if targetArtist.isEmpty {
            artistSim = 0.5
        } else if actualArtist.isEmpty {
            artistSim = 0
        } else {
            artistSim = artistSimilarity(candidate.artist, artist)
        }

        // Weighted base score: title + artist (shift weight to title when candidate has no artist).
        var total: Double = targetArtist.isEmpty
            ? titleSim * 0.85 + 0.05
            : titleSim * 0.58 + artistSim * 0.32

        // Duration verification (skipped for short preview clips).
        if !isPreview, let targetDur = candidate.duration, targetDur > 0, duration > 0 {
            let diff = abs(duration - targetDur)
            if diff <= 6 {
                total += 0.10
            } else if diff <= 15 {
                total += 0.05
            } else if diff > 45 {
                total -= 0.45
            } else if diff > 25 {
                total -= 0.20
            }
        } else {
            total += 0.05
        }

        // Penalize unwanted variants (live / cover / remix / karaoke / instrumental / etc.).
        if hasUnwantedVariant(targetTitleRaw: candidate.title, candidateTitleRaw: title, candidateAlbumRaw: album) {
            total -= 0.55
        }

        // Guard against wrong artist matching a generic single-word title.
        // Relax when title + duration match tightly across scripts (e.g. "Ara Kimbo" vs "胡德夫").
        let crossScriptAlias = isCrossScript(targetArtist, actualArtist)
        let tightDurationMatch: Bool = {
            guard !isPreview, let targetDur = candidate.duration, targetDur > 0, duration > 0 else { return false }
            return abs(duration - targetDur) <= 8
        }()
        if !targetArtist.isEmpty, artistSim < 0.2 {
            if crossScriptAlias && titleSim >= 0.90 && tightDurationMatch && targetTitle.count >= 4 {
                total = max(total, 0.72)
            } else {
                total -= 0.35
            }
        }

        return min(1, max(0, total))
    }

    static func bestMatch(
        for candidate: TrackCandidate,
        in matches: [ResolverMatch],
        minimumScore: Double = defaultExternalThreshold
    ) -> ResolverMatch? {
        var best: (match: ResolverMatch, score: Double)?
        for match in matches {
            let value = score(
                candidate: candidate,
                title: match.title,
                artist: match.artist,
                album: match.album,
                duration: match.duration,
                isPreview: match.isPreview
            )
            guard value >= minimumScore else { continue }
            if best == nil || value > best!.score {
                best = (match, value)
            }
        }
        return best?.match
    }

    // MARK: Internals

    private static func hasUnwantedVariant(
        targetTitleRaw: String,
        candidateTitleRaw: String,
        candidateAlbumRaw: String
    ) -> Bool {
        let targetFolded = fold(targetTitleRaw)
        let candidateFolded = fold(candidateTitleRaw)
        let albumFolded = fold(candidateAlbumRaw)
        for term in penaltyTerms {
            if containsTerm(targetFolded, term: term) { continue }
            if containsTerm(candidateFolded, term: term) { return true }
            if (term == "karaoke" || term == "tribute" || term == "lullaby" || term == "伴奏")
                && containsTerm(albumFolded, term: term) {
                return true
            }
        }
        return false
    }

    private static func containsTerm(_ text: String, term: String) -> Bool {
        guard text.contains(term) else { return false }
        // Non-ASCII terms (e.g. CJK) don't have word boundaries.
        if term.unicodeScalars.contains(where: { !$0.isASCII }) {
            return true
        }
        let escaped = NSRegularExpression.escapedPattern(for: term)
        guard let regex = try? NSRegularExpression(pattern: "(?<![a-z0-9])\(escaped)(?![a-z0-9])") else {
            return text.contains(term)
        }
        let range = NSRange(text.startIndex..., in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }

    private static func artistSimilarity(_ a: String, _ b: String) -> Double {
        let normA = normalizeArtist(a)
        let normB = normalizeArtist(b)
        if normA == normB { return 1.0 }
        let partsA = artistParts(a)
        let partsB = artistParts(b)
        var best = similarity(normA, normB)
        for pa in partsA {
            for pb in partsB {
                best = max(best, similarity(pa, pb))
            }
        }
        return best
    }

    private static func similarity(_ a: String, _ b: String) -> Double {
        if a == b { return 1.0 }
        if a.isEmpty || b.isEmpty { return 0 }
        let shorter = min(a.count, b.count)
        let longer = max(a.count, b.count)
        if a.contains(b) || b.contains(a) {
            let ratio = Double(shorter) / Double(longer)
            if ratio >= 0.6 { return 0.80 + ratio * 0.15 }
            return max(0.45, ratio)
        }
        let tokensA = tokens(a)
        let tokensB = tokens(b)
        guard !tokensA.isEmpty, !tokensB.isEmpty else { return 0 }
        let intersection = tokensA.intersection(tokensB).count
        let union = tokensA.union(tokensB).count
        return Double(intersection) / Double(union)
    }

    private static func tokens(_ text: String) -> Set<String> {
        var result = Set<String>()
        for word in text.split(separator: " ") {
            let s = String(word)
            if s.unicodeScalars.contains(where: isCJK) {
                for ch in s { result.insert(String(ch)) }
            } else if !s.isEmpty {
                result.insert(s)
            }
        }
        return result
    }

    private static func isCJK(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x4E00...0x9FFF, 0x3400...0x4DBF, 0x3040...0x30FF, 0xAC00...0xD7AF: true
        default: false
        }
    }

    private static func isCrossScript(_ a: String, _ b: String) -> Bool {
        let aHasCJK = a.unicodeScalars.contains(where: isCJK)
        let bHasCJK = b.unicodeScalars.contains(where: isCJK)
        return aHasCJK != bHasCJK
    }

    private static func fold(_ raw: String) -> String {
        let halfwidth = raw.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? raw
        let simplified = halfwidth.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? halfwidth
        return simplified
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .lowercased()
    }

    private static func cleanPunctuation(_ text: String) -> String {
        let cleaned = text.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) || isCJK(scalar) {
                return Character(scalar)
            }
            return " "
        }
        return String(cleaned)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}
