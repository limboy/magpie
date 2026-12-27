import Foundation

@main struct SortChecks {
    static func track(_ id: String, _ title: String, _ artist: String = "", _ album: String = "", _ seconds: Double = 0) -> Track {
        Track(id: id, title: title, artist: artist, album: album, seconds: seconds, fileName: id)
    }

    static func main() {
        let tracks = [
            track("Songs/Loose.mp3", "loose", "", "", 0),
            track("Songs/B/10.mp3", "Track 10", "Beta", "One", 100),
            track("Songs/B/2.mp3", "Track 2", "beta", "One", 300),
            track("Songs/A/1.mp3", "Alpha", "Beta", "Another", 200),
            track("Songs/C/1.mp3", "Zulu", "Alpha", "Two", 50),
        ]
        // Newest first, as the library hands them over. When the first was added isn't known.
        let added = Dictionary(uniqueKeysWithValues: tracks.enumerated().map {
            ($1.id, $0 == 0 ? Date.distantPast : Date(timeIntervalSince1970: Double(100 - $0)))
        })
        func check(_ key: TrackOrder.Key, _ ascending: Bool, _ expected: [Int]) {
            let order = TrackOrder(key: key, ascending: ascending)
            for input in [tracks, tracks.reversed()] {
                let result = order.sorted(input) { added[$0.id]! }
                precondition(result == expected.map { tracks[$0] }, "\(key) \(ascending): \(result.map(\.id))")
            }
        }
        precondition(TrackOrder().sorted(tracks) { added[$0.id]! } == tracks)
        // Numbers count as numbers.
        check(.title, true, [3, 0, 2, 1, 4])
        check(.title, false, [4, 1, 2, 0, 3])
        // Within an artist by album, then file. Upside down, only the artists change places.
        check(.artist, true, [4, 3, 2, 1, 0])
        check(.artist, false, [3, 2, 1, 4, 0])
        check(.album, true, [3, 2, 1, 4, 0])
        check(.album, false, [4, 2, 1, 3, 0])
        // Unknown lengths and dates stay last.
        check(.duration, true, [4, 1, 3, 2, 0])
        check(.duration, false, [2, 3, 1, 4, 0])
        check(.added, false, [1, 2, 3, 4, 0])
        check(.added, true, [4, 3, 2, 1, 0])
        // The script runs this with Chinese as the second language.
        let names = ["周杰伦", "朴树", "Xavier", "陈奕迅", "阿杜"].map { track($0, "", $0) }
        precondition(TrackOrder(key: .artist).sorted(names) { _ in .now }.map(\.artist) == ["阿杜", "陈奕迅", "朴树", "周杰伦", "Xavier"])

        let many = (0..<5000).map { track("Songs/\($0).mp3", "Song \($0 * 7919 % 5000)", "歌手 \($0 % 50)", "Album \($0 % 300)") }
        let time = ContinuousClock().measure { _ = TrackOrder(key: .artist).sorted(many) { _ in .now } }
        print("Sort checks passed, 5000 songs in \(time)")
    }
}
