import Foundation

nonisolated struct LyricLine: Codable, Hashable, Identifiable, Sendable {
    /// Its place among the lines.
    let id: Int
    let time: TimeInterval
    let text: String
}

nonisolated extension [LyricLine] {
    /// The line being sung at `time`, or nil before the first one.
    func activeIndex(at time: TimeInterval) -> Int? {
        var low = 0, high = count - 1, found: Int?
        while low <= high {
            let mid = (low + high) / 2
            if self[mid].time <= time {
                found = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return found
    }
}

/// Reads `.lrc` lyrics.
nonisolated enum LRC {
    /// The timed lines in order. A line without words marks a pause.
    static func parse(_ text: String) -> [LyricLine] {
        let stamp = /\[(\d+):(\d+(?:[.:]\d+)?)\]/
        var entries: [(TimeInterval, String)] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = String(raw)
            let stamps = line.matches(of: stamp)
            guard !stamps.isEmpty else { continue }
            let lyric = line.replacing(stamp, with: "").trimmingCharacters(in: .whitespaces)
            for match in stamps {
                let minutes = Double(match.output.1) ?? 0
                let seconds = Double(match.output.2.replacingOccurrences(of: ":", with: ".")) ?? 0
                entries.append((minutes * 60 + seconds, lyric))
            }
        }
        return entries
            .sorted { $0.0 < $1.0 }
            .enumerated()
            .map { LyricLine(id: $0.offset, time: $0.element.0, text: $0.element.1) }
    }

    /// The text without its timestamps and `[ar:…]`-style tag lines.
    static func plainText(_ text: String) -> String {
        let tag = /^\s*\[[A-Za-z#]+:[^\]]*\]\s*$/
        return text
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map(String.init)
            .filter { !$0.contains(tag) }
            .map { $0.replacing(/\[\d+:\d+(?:[.:]\d+)?\]/, with: "").trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Reads a text file of unknown encoding: UTF-8 or a BOM-marked UTF-16
    /// first, then the legacy encodings, accepting only a lossless decode.
    static func decode(_ data: Data) -> String? {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            return String(data: data.dropFirst(3), encoding: .utf8)
        }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16)
        }
        if let text = String(data: data, encoding: .utf8) { return text }

        var converted: NSString?
        var lossy: ObjCBool = false
        let detected = NSString.stringEncoding(
            for: data,
            encodingOptions: [
                .suggestedEncodingsKey: legacyEncodings.map { NSNumber(value: $0.rawValue) },
                .useOnlySuggestedEncodingsKey: true,
                .allowLossyKey: false,
            ],
            convertedString: &converted,
            usedLossyConversion: &lossy
        )
        guard detected != 0, !lossy.boolValue, let converted else { return nil }
        return converted as String
    }

    /// Legacy encodings common for hand-made .lrc files, most likely first.
    private static let legacyEncodings: [String.Encoding] = [
        encoding(.GB_18030_2000), encoding(.big5), .shiftJIS, encoding(.EUC_KR),
    ]

    private static func encoding(_ cf: CFStringEncodings) -> String.Encoding {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(cf.rawValue)))
    }
}
