import Foundation

/// Tells whether two differently written credits are the same song: "那些花兒 / Pu Shu" and
/// "那些花儿 / 朴树", or "Yesterday - Remastered 2009" and "Yesterday".
nonisolated enum SongMatcher {
    /// Identifies a song across a station, so versions of it don't come round twice.
    static func key(title: String, artist: String) -> String {
        "\(self.artist(artist))|\(self.title(title))"
    }

    static func title(_ raw: String) -> String {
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
        return words(withoutFeatured(text))
    }

    static func artist(_ raw: String) -> String {
        words(withoutFeatured(fold(raw)))
    }

    /// Splits a credit ("A & B", "A, B", "A feat. B") into its artists.
    static func artistParts(_ raw: String) -> [String] {
        let folded = fold(raw)
        let whole = [words(folded)].filter { !$0.isEmpty }
        guard folded.contains(where: { ",&/x·、".contains($0) })
                || folded.contains("feat") || folded.contains("ft") || folded.contains("and") else { return whole }
        let parts = folded
            .replacing(/\s*(?:,|&|\/|\bfeat\.?\b|\bft\.?\b|\bfeaturing\b|\band\b|\bx\b|·|、)\s*/, with: "\n")
            .split(separator: "\n")
            .map { words(String($0)) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? whole : parts
    }

    /// Whether two songs with the same title are the same recording.
    static func sameArtist(_ a: String, _ aSeconds: TimeInterval, _ b: String, _ bSeconds: TimeInterval) -> Bool {
        let partsA = romanizedParts(a), partsB = romanizedParts(b)
        if !partsA.isDisjoint(with: partsB) { return true }
        // "Eason Chan" and "陳奕迅" can't be compared, but the same title at the same length is telling.
        guard isLatin(a) != isLatin(b), aSeconds > 0, bSeconds > 0 else { return false }
        return abs(aSeconds - bSeconds) <= 5
    }

    /// Lowercase, half width, no accents, simplified characters.
    static func fold(_ raw: String) -> String {
        let half = raw.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? raw
        let simplified = half.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? half
        return simplified.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
    }

    // MARK: Internals

    /// Every artist in a credit, romanized without spaces so "Pu Shu" and "朴树" meet.
    private static func romanizedParts(_ raw: String) -> Set<String> {
        Set((artistParts(raw) + [raw]).flatMap { name -> [String] in
            let latin = name.applyingTransform(.toLatin, reverse: false) ?? name
            return [name, latin].map { words(fold($0)).replacing(" ", with: "") }
        }.filter { !$0.isEmpty })
    }

    private static func isLatin(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { !$0.properties.isAlphabetic || $0.value < 0x2E80 }
    }

    /// Cuts a trailing "feat. X" credit from folded text.
    private static func withoutFeatured(_ text: String) -> String {
        guard text.contains("feat") || text.contains("ft") else { return text }
        return text.replacing(/\s+(?:feat\.?|ft\.?|featuring)\s+.*$/, with: "")
    }

    private static func words(_ text: String) -> String {
        text.split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }
}
