import Foundation

@main struct RadioChecks {
    static func main() async throws {
        // 1. TrackMatcher normalization & variant filtering
        precondition(TrackMatcher.normalizeTitle("Yellow (Remastered 2011)") == "yellow")
        precondition(TrackMatcher.normalizeTitle("Yellow - 2011 Remaster") == "yellow")
        precondition(TrackMatcher.normalizeTitle("Fix You (feat. Someone)") == "fix you")
        precondition(TrackMatcher.dedupeKey(title: "晴天 (Remastered)", artist: "周杰伦") == TrackMatcher.dedupeKey(title: "晴天", artist: "周杰伦"))

        let yellow = TrackCandidate(title: "Yellow", artist: "Coldplay", duration: 266)
        let dirtyMatches = [
            ResolverMatch(externalID: "live", title: "Yellow (Live at Glastonbury)", artist: "Coldplay", duration: 270),
            ResolverMatch(externalID: "karaoke", title: "Yellow (Karaoke Version)", artist: "Coldplay", duration: 266),
            ResolverMatch(externalID: "cover", title: "Yellow (Acoustic Cover)", artist: "Someone Else", duration: 266),
            ResolverMatch(externalID: "long", title: "Yellow", artist: "Coldplay", duration: 420),
            ResolverMatch(externalID: "clean", title: "Yellow (Remastered)", artist: "Coldplay", duration: 268),
        ]
        let picked = TrackMatcher.bestMatch(for: yellow, in: dirtyMatches)
        precondition(picked?.externalID == "clean", "Expected clean version, got \(String(describing: picked?.externalID))")

        // Preview clips (30s) must not be rejected for duration mismatch against a 266s full track.
        let previewMatch = ResolverMatch(
            externalID: "preview",
            title: "Yellow",
            artist: "Coldplay",
            duration: 30,
            isPreview: true
        )
        precondition(TrackMatcher.bestMatch(for: yellow, in: [previewMatch])?.externalID == "preview")

        // When the target itself asks for a Live version, Live must NOT be penalized.
        let liveTarget = TrackCandidate(title: "Hotel California (Live)", artist: "Eagles", duration: 432)
        let liveResult = ResolverMatch(externalID: "live-ok", title: "Hotel California (Live on MTV)", artist: "Eagles", duration: 430)
        precondition(TrackMatcher.bestMatch(for: liveTarget, in: [liveResult])?.externalID == "live-ok")

        // Chinese variant filtering & wrong-artist rejection
        let qingtian = TrackCandidate(title: "晴天", artist: "周杰伦", duration: 269)
        let zhMatches = [
            ResolverMatch(externalID: "banzou", title: "晴天 (伴奏)", artist: "周杰伦", duration: 269),
            ResolverMatch(externalID: "wrong-artist", title: "晴天", artist: "无关歌手", duration: 269),
            ResolverMatch(externalID: "ok", title: "晴天", artist: "周杰伦", duration: 270),
        ]
        precondition(TrackMatcher.bestMatch(for: qingtian, in: zhMatches)?.externalID == "ok")

        // Traditional <-> Simplified Chinese + cross-script artist alias ("Ara Kimbo" vs "胡德夫")
        precondition(TrackMatcher.normalizeTitle("最最遙遠的路") == TrackMatcher.normalizeTitle("最最遥远的路"))
        let kimbo = TrackCandidate(title: "最最遥远的路", artist: "Ara Kimbo", duration: 251)
        let kimboMatch = ResolverMatch(externalID: "yt-kimbo", title: "最最遙遠的路", artist: "胡德夫", duration: 251)
        precondition(TrackMatcher.bestMatch(for: kimbo, in: [kimboMatch])?.externalID == "yt-kimbo")
        print("TrackMatcher checks passed")

        // 2. LocalLibraryResolver priority & audiobook exclusion
        let localTracks = [
            Track(path: "/music/Coldplay - Clocks.flac", title: "Clocks (2011 Remaster)", artist: "Coldplay", album: "A Rush of Blood", duration: 307, chapters: []),
            Track(path: "/books/Clocks.m4b", title: "Clocks", artist: "Coldplay", album: "Book", duration: 307, chapters: [Chapter(id: 0, title: "Ch 1", start: 0, end: 307)]),
            Track(path: "/music/JayChou - QiLiXiang.flac", title: "七里香", artist: "周杰伦", album: "七里香", duration: 299, chapters: []),
        ]
        let localResolver = LocalLibraryResolver(tracks: localTracks)
        let localHit = localResolver.match(TrackCandidate(title: "Clocks", artist: "Coldplay", duration: 308))
        precondition(localHit?.path == "/music/Coldplay - Clocks.flac", "Expected local FLAC match")
        let zhHit = localResolver.match(TrackCandidate(title: "七里香", artist: "周杰伦", duration: 299))
        precondition(zhHit?.path == "/music/JayChou - QiLiXiang.flac")
        let miss = localResolver.match(TrackCandidate(title: "Clocks", artist: "Different Artist", duration: 307))
        precondition(miss == nil, "Different artist must not match local track")
        print("LocalLibraryResolver checks passed")

        // 3. Optional live multi-seed GraphRadioRecommender check
        if CommandLine.arguments.contains("--live") {
            let recommender = GraphRadioRecommender()
            let enSeeds = [
                Track(path: "remote://seed/1", title: "Yellow", artist: "Coldplay", album: "Parachutes", duration: 266, chapters: []),
                Track(path: "remote://seed/2", title: "Creep", artist: "Radiohead", album: "Pablo Honey", duration: 238, chapters: []),
            ]
            let batch1 = try await recommender.recommend(seeds: enSeeds, excludingKeys: [], count: 10)
            precondition(!batch1.candidates.isEmpty, "Expected EN radio candidates")
            precondition(!batch1.profile.summary.isEmpty, "Expected non-empty seed profile summary")
            let seedKeys = Set(enSeeds.map(TrackMatcher.dedupeKey))
            for c in batch1.candidates {
                precondition(!seedKeys.contains(TrackMatcher.dedupeKey(c)), "Seed should be excluded: \(c.title)")
            }
            let distinctArtists = Set(batch1.candidates.map { TrackMatcher.normalizeArtist($0.artist) })
            precondition(distinctArtists.count >= 3, "Expected artist diversity, got \(distinctArtists)")

            // Refill must exclude previous batch
            let excluded = seedKeys.union(batch1.candidates.map(TrackMatcher.dedupeKey))
            let batch2 = try await recommender.recommend(seeds: enSeeds, excludingKeys: excluded, count: 6)
            for c in batch2.candidates {
                precondition(!excluded.contains(TrackMatcher.dedupeKey(c)), "Refill repeated track: \(c.title)")
            }
            print("Live EN multi-seed radio passed: [\(batch1.profile.summary)] -> \(batch1.candidates.count) + \(batch2.candidates.count) tracks across \(distinctArtists.count) artists")

            // Chinese multi-seed check
            let zhSeeds = [
                Track(path: "remote://seed/3", title: "晴天", artist: "周杰伦", album: "叶惠美", duration: 269, chapters: []),
                Track(path: "remote://seed/4", title: "爱很简单", artist: "陶喆", album: "David Tao", duration: 270, chapters: []),
            ]
            let zhBatch = try await recommender.recommend(seeds: zhSeeds, excludingKeys: [], count: 8)
            precondition(zhBatch.candidates.count >= 4, "Expected ZH radio candidates")
            print("Live ZH multi-seed radio passed: [\(zhBatch.profile.summary)] -> \(zhBatch.candidates.prefix(4).map { "\($0.title) - \($0.artist)" }.joined(separator: ", "))")
        }
    }
}
