// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// A transcript made on the device for an episode the publisher gave none: how its phrases
/// become lines, and that it is kept, read, listed and taken away as a publisher's is.
final class GeneratedTranscriptTests: SyncTestHarness {
    private let feedURL = "https://example.com/generated.rss"

    /// A show of two episodes: the first names a publisher's transcript, the second none.
    private func library() async throws -> PodcastDatabase {
        let db = try PodcastDatabase(preview: ())
        let episodes = (0 ..< 2).map { index in
            ParsedEpisode(
                guid: "g-\(index)", title: "Episode \(index)", description: "",
                audioURL: "https://example.com/g-\(index).mp3",
                publishedAt: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + index * 86_400)),
                duration: 1800, artworkURL: nil,
                transcript: index == 0 ? ParsedTranscriptLink(url: "https://example.com/g-0.vtt", type: "text/vtt") : nil
            )
        }
        _ = try await db.upsertFeed(
            feedURL: feedURL,
            feed: ParsedFeed(title: "Generated", author: nil, summary: nil, artworkURL: nil, episodes: episodes)
        )
        return db
    }

    private func episodeID(_ db: PodcastDatabase, _ guid: String) async throws -> Int64 {
        var spec = EpisodeQuerySpec()
        spec.settings.sort = .oldestFirst
        let rows = try await db.loadEpisodes(spec)
        return try XCTUnwrap(rows.first { $0.guid == guid }).id
    }

    private let made = EpisodeTranscript(
        cues: [
            TranscriptCue(id: 0, start: 0, end: 4, text: "Welcome back to the show."),
            TranscriptCue(id: 1, start: 4, end: 9, text: "Today we are talking about transcripts."),
        ],
        isTimed: true
    )

    func testPhrasesBecomeNumberedTimedLinesInOrder() {
        let cues = TranscriptGeneration.cues(from: [
            .init(text: "  Second line. ", start: 5, end: 9),
            .init(text: "   ", start: 3, end: 4),
            .init(text: "First line.", start: 0, end: 5),
        ])
        XCTAssertEqual(cues.map(\.text), ["First line.", "Second line."])
        XCTAssertEqual(cues.map(\.id), [0, 1])
        XCTAssertEqual(cues.map(\.start), [0, 5])
        XCTAssertEqual(cues.last?.end, 9)
    }

    func testLinesAreHeldToTheSameBoundsAsAPublishersFile() {
        let many = (0 ..< TranscriptLoading.maximumCues + 10).map {
            TranscriptGeneration.Phrase(text: "line", start: TimeInterval($0), end: TimeInterval($0) + 1)
        }
        XCTAssertEqual(TranscriptGeneration.cues(from: many).count, TranscriptLoading.maximumCues)
        let long = TranscriptGeneration.Phrase(text: String(repeating: "a", count: TranscriptLoading.maximumCueLength + 5), start: 0, end: 1)
        XCTAssertEqual(TranscriptGeneration.cues(from: [long]).first?.text.count, TranscriptLoading.maximumCueLength)
    }

    func testTheMarkerSaysWhereATranscriptCameFrom() {
        let marker = TranscriptGeneration.sourceMarker(for: Locale(identifier: "en_US"))
        XCTAssertTrue(TranscriptGeneration.isGenerated(sourceURL: marker))
        XCTAssertFalse(TranscriptGeneration.isGenerated(sourceURL: "https://example.com/g-0.vtt"))
    }

    /// Made for an episode with none, it counts on the row and is read back, but not in Has
    /// Transcript's list, which counts only what the feed names (the same on every device);
    /// taken away, it is none again.
    func testAMadeTranscriptCountsAsOneUntilItIsTakenAway() async throws {
        let db = try await library()
        let id = try await episodeID(db, "g-1")
        var spec = EpisodeQuerySpec()
        spec.settings.sort = .oldestFirst
        spec.settings.transcriptOnly = true
        var listed = try await db.loadEpisodes(spec)
        XCTAssertEqual(listed.map(\.guid), ["g-0"])
        var hasGenerated = try await db.hasGeneratedTranscript(forEpisodeID: id)
        XCTAssertFalse(hasGenerated)

        try await db.saveTranscript(made, forEpisodeID: id, sourceURL: TranscriptGeneration.sourceMarker(for: Locale(identifier: "en_US")))

        listed = try await db.loadEpisodes(spec)
        XCTAssertEqual(listed.map(\.guid), ["g-0"], "Has Transcript counts only a transcript the feed names")
        let count = try await db.countEpisodes(spec)
        XCTAssertEqual(count, 1)
        spec.settings.transcriptOnly = false
        let row = try await db.loadEpisodes(spec).first { $0.guid == "g-1" }
        XCTAssertEqual(row?.hasTranscript, true, "the row's mark counts a made one")
        spec.settings.transcriptOnly = true
        hasGenerated = try await db.hasGeneratedTranscript(forEpisodeID: id)
        XCTAssertTrue(hasGenerated)
        let read = try await db.storedGeneratedTranscript(forEpisodeID: id)
        XCTAssertEqual(read, made)

        try await db.deleteGeneratedTranscript(forEpisodeID: id)
        listed = try await db.loadEpisodes(spec)
        XCTAssertEqual(listed.map(\.guid), ["g-0"])
        let gone = try await db.storedGeneratedTranscript(forEpisodeID: id)
        XCTAssertNil(gone)
    }

    /// A publisher's kept transcript is not a made one: taking away what was made leaves it.
    func testTakingAwayAMadeTranscriptLeavesAPublishersAlone() async throws {
        let db = try await library()
        let id = try await episodeID(db, "g-0")
        try await db.saveTranscript(made, forEpisodeID: id, sourceURL: "https://example.com/g-0.vtt")
        try await db.deleteGeneratedTranscript(forEpisodeID: id)
        let kept = try await db.storedTranscript(forEpisodeID: id, sourceURL: "https://example.com/g-0.vtt")
        XCTAssertEqual(kept, made)
        let hasGenerated = try await db.hasGeneratedTranscript(forEpisodeID: id)
        XCTAssertFalse(hasGenerated)
    }

    func testTheRepositoryReadsAMadeTranscriptWhereTheFeedNamesNone() async throws {
        let a = try await device("a")
        _ = try await a.database.upsertFeed(
            feedURL: feedURL,
            feed: ParsedFeed(title: "Generated", author: nil, summary: nil, artworkURL: nil, episodes: [
                ParsedEpisode(
                    guid: "g-1", title: "Episode 1", description: "", audioURL: "https://example.com/g-1.mp3",
                    publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 1800, artworkURL: nil
                ),
            ])
        )
        let id = try await episodeID(a.database, "g-1")
        var has = await a.repository.hasTranscript(forEpisodeID: id)
        XCTAssertFalse(has)
        var read = try await a.repository.transcript(forEpisodeID: id)
        XCTAssertNil(read)

        try await a.database.saveTranscript(made, forEpisodeID: id, sourceURL: TranscriptGeneration.sourceMarker(for: Locale(identifier: "en_US")))
        has = await a.repository.hasTranscript(forEpisodeID: id)
        XCTAssertTrue(has)
        let generated = await a.repository.hasGeneratedTranscript(forEpisodeID: id)
        XCTAssertTrue(generated)
        read = try await a.repository.transcript(forEpisodeID: id)
        XCTAssertEqual(read, made)

        await a.repository.deleteGeneratedTranscript(forEpisodeID: id)
        has = await a.repository.hasTranscript(forEpisodeID: id)
        XCTAssertFalse(has)
    }

    /// The made transcript's words are in the search index, as a publisher's are.
    func testAMadeTranscriptsWordsAreFoundBySearch() async throws {
        let db = try await library()
        let id = try await episodeID(db, "g-1")
        try await db.saveTranscript(made, forEpisodeID: id, sourceURL: TranscriptGeneration.sourceMarker(for: Locale(identifier: "en_US")))
        var spec = EpisodeQuerySpec()
        spec.settings.searchText = "talking about transcripts"
        let found = try await db.loadEpisodes(spec)
        XCTAssertEqual(found.map(\.id), [id])
    }

    /// What automatic transcripts make: downloaded episodes with no transcript at all, not
    /// finished, newest first.
    func testAutomaticTranscriptsWantDownloadedEpisodesWithNone() async throws {
        let db = try await library()
        let withPublishers = try await episodeID(db, "g-0")
        let without = try await episodeID(db, "g-1")
        var awaiting = try await db.episodesAwaitingGeneratedTranscript(limit: 10)
        XCTAssertEqual(awaiting, [], "nothing is downloaded")

        for id in [withPublishers, without] {
            try await db.saveEpisodeDownload(
                episodeID: id, originalAudioURL: "https://example.com/g-\(id == without ? 1 : 0).mp3",
                localFilename: "g-\(id).mp3", downloadedAt: Date(), byteCount: 1000
            )
        }
        awaiting = try await db.episodesAwaitingGeneratedTranscript(limit: 10)
        XCTAssertEqual(awaiting, [without], "the feed names one for the first")

        try await db.saveTranscript(made, forEpisodeID: without, sourceURL: TranscriptGeneration.sourceMarker(for: Locale(identifier: "en_US")))
        awaiting = try await db.episodesAwaitingGeneratedTranscript(limit: 10)
        XCTAssertEqual(awaiting, [], "one made is not made again")

        try await db.deleteGeneratedTranscript(forEpisodeID: without)
        try await db.setEpisodePlayed(episodeID: without, isPlayed: true)
        awaiting = try await db.episodesAwaitingGeneratedTranscript(limit: 10)
        XCTAssertEqual(awaiting, [], "a finished episode is passed over")
    }

    /// A show switched on by itself (Make Transcripts Automatically in its More menu) has its
    /// downloaded episodes made with the setting for every show off; another show's aren't.
    func testAShowSwitchedOnByItselfIsMadeWithTheSettingOff() async throws {
        let db = try await library()
        let id = try await episodeID(db, "g-1")
        try await db.saveEpisodeDownload(episodeID: id, originalAudioURL: "https://example.com/g-1.mp3",
                                         localFilename: "g-\(id).mp3", downloadedAt: Date(), byteCount: 1000)
        let loaded = try await db.loadEpisode(episodeID: id)
        let showID = try XCTUnwrap(loaded?.showID)

        var awaiting = try await db.episodesAwaitingGeneratedTranscript(limit: 10, everyShow: false)
        XCTAssertEqual(awaiting, [], "no show is switched on")
        var any = try await db.hasTranscriptShows()
        XCTAssertFalse(any)

        try await db.setMakesTranscripts(true, showID: showID)
        let makes = try await db.makesTranscripts(showID: showID)
        XCTAssertTrue(makes)
        any = try await db.hasTranscriptShows()
        XCTAssertTrue(any)
        awaiting = try await db.episodesAwaitingGeneratedTranscript(limit: 10, everyShow: false)
        XCTAssertEqual(awaiting, [id])

        try await db.setMakesTranscripts(false, showID: showID)
        awaiting = try await db.episodesAwaitingGeneratedTranscript(limit: 10, everyShow: false)
        XCTAssertEqual(awaiting, [])
        awaiting = try await db.episodesAwaitingGeneratedTranscript(limit: 10, everyShow: true)
        XCTAssertEqual(awaiting, [id], "the setting for every show still takes it")
    }

    /// The real thing, on a file the caller names: skipped unless
    /// `DEEPCUT_TRANSCRIBE_TEST_AUDIO` is set to an audio file, as the real-server tests are.
    func testTranscribingARealFile() async throws {
        guard let path = ProcessInfo.processInfo.environment["DEEPCUT_TRANSCRIBE_TEST_AUDIO"] else {
            throw XCTSkip("Set DEEPCUT_TRANSCRIBE_TEST_AUDIO to an audio file to run this.")
        }
        try XCTSkipUnless(TranscriptGeneration.isAvailable, "This device can't make transcripts.")
        let supported = await TranscriptGeneration.supportedLocale()
        let locale = try XCTUnwrap(supported)
        let began = Date()
        let transcript = try await TranscriptGeneration.generate(from: URL(fileURLWithPath: path), locale: locale)
        print("TRANSCRIBED \(transcript.cues.count) lines in \(Date().timeIntervalSince(began)) s")
        XCTAssertFalse(transcript.cues.isEmpty)
        XCTAssertTrue(transcript.isTimed)
    }
}

#if os(macOS)
/// A transcript is kept once fetched; Refresh fetches the publisher's file again, so a file
/// corrected at the same address replaces the kept copy, and a refresh that can't reach it
/// keeps what was there.
final class TranscriptRefreshTests: XCTestCase {
    func testRefreshFetchesThePublishersFileAgain() async throws {
        let words = ServedText("WEBVTT\n\n00:00:01.000 --> 00:00:04.000\nThe first words.\n")
        let server = try LocalHTTPServer { _, _, _, _ in
            guard let text = words.value else { return (503, [:], Data()) }
            return (200, ["Content-Type": "text/vtt"], Data(text.utf8))
        }
        let database = try PodcastDatabase(preview: ())
        let repository = PodcastRepository(database: database, feedLoader: { _, _ in
            ParsedFeed(title: "S", author: nil, summary: nil, artworkURL: nil, episodes: [])
        })
        var episode = ParsedEpisode(
            guid: "t-1", title: "Episode", description: "", audioURL: "https://example.com/t-1.mp3",
            publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 600, artworkURL: nil
        )
        episode.transcript = ParsedTranscriptLink(url: "\(server.address)/t-1.vtt", type: "text/vtt")
        _ = try await database.upsertFeed(
            feedURL: "https://example.com/t.rss",
            feed: ParsedFeed(title: "S", author: nil, summary: nil, artworkURL: nil, episodes: [episode])
        )
        let listed = try await database.loadEpisodes(EpisodeQuerySpec())
        let id = try XCTUnwrap(listed.first?.id)

        var read = try await repository.transcript(forEpisodeID: id)
        XCTAssertEqual(read?.cues.map(\.text), ["The first words."])

        words.value = "WEBVTT\n\n00:00:01.000 --> 00:00:04.000\nThe corrected words.\n"
        read = try await repository.transcript(forEpisodeID: id)
        XCTAssertEqual(read?.cues.map(\.text), ["The first words."], "kept, not fetched again")
        read = try await repository.transcript(forEpisodeID: id, refreshing: true)
        XCTAssertEqual(read?.cues.map(\.text), ["The corrected words."])
        read = try await repository.transcript(forEpisodeID: id)
        XCTAssertEqual(read?.cues.map(\.text), ["The corrected words."], "the refreshed copy is kept")

        words.value = nil
        do {
            _ = try await repository.transcript(forEpisodeID: id, refreshing: true)
            XCTFail("a refresh that can't reach the file says so")
        } catch {}
        read = try await repository.transcript(forEpisodeID: id)
        XCTAssertEqual(read?.cues.map(\.text), ["The corrected words."])
    }
}

private final class ServedText: @unchecked Sendable {
    private let lock = NSLock()
    private var text: String?
    init(_ text: String?) { self.text = text }
    var value: String? {
        get { lock.withLock { text } }
        set { lock.withLock { text = newValue } }
    }
}
#endif
