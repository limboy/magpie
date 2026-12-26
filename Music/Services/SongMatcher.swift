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
        text = text.replacing(
            /\s*[\(\[\{][^\)\]\}]*(?:remaster(?:ed)?|deluxe|explicit|clean|mono|stereo|single version|album version|radio edit|bonus track|anniversary|edition|feat\.?|ft\.?|with\s)[^\)\]\}]*[\)\]\}]\s*/,
            with: " "
        )
        text = text.replacing(
            /\s*[-–—]\s*(?:\d{4}\s+)?(?:remaster(?:ed)?(?:\s+\d{4})?|radio edit|single version|album version|explicit|clean|deluxe.*|mono|stereo)\s*$/,
            with: ""
        )
        return words(withoutFeatured(text))
    }

    static func artist(_ raw: String) -> String {
        words(withoutFeatured(fold(raw)))
    }

    /// Whether a library track and a recommendation with the same title are the same recording.
    static func sameArtist(_ a: String, _ aSeconds: TimeInterval, _ b: String, _ bSeconds: TimeInterval) -> Bool {
        let partsA = artistNames(a), partsB = artistNames(b)
        if !partsA.isDisjoint(with: partsB) { return true }
        // "Eason Chan" and "陳奕迅" can't be compared, but the same title at the same length is telling.
        guard isLatin(a) != isLatin(b), aSeconds > 0, bSeconds > 0 else { return false }
        return abs(aSeconds - bSeconds) <= 5
    }

    // MARK: Internals

    /// Every artist in a credit, romanized without spaces so "Pu Shu" and "朴树" meet.
    private static func artistNames(_ raw: String) -> Set<String> {
        let parts = fold(raw)
            .replacing(/\s*(?:,|&|\/|\bfeat\b\.?|\bft\b\.?|\bfeaturing\b|\band\b|\bx\b|·|、)\s*/, with: "\n")
            .split(separator: "\n").map(String.init)
        return Set((parts + [raw]).flatMap { name -> [String] in
            let latin = name.applyingTransform(.toLatin, reverse: false) ?? name
            return [name, latin].map { words(fold($0)).replacing(" ", with: "") }
        }.filter { !$0.isEmpty })
    }

    private static func isLatin(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { !$0.properties.isAlphabetic || $0.value < 0x2E80 }
    }

    private static func withoutFeatured(_ text: String) -> String {
        text.replacing(/\s+(?:feat\.?|ft\.?|featuring)\s+.*$/, with: "")
    }

    /// Lowercase, half width, no accents, simplified characters.
    private static func fold(_ raw: String) -> String {
        let half = raw.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? raw
        let simplified = half.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? half
        return simplified.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
    }

    private static func words(_ text: String) -> String {
        text.split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }
}
