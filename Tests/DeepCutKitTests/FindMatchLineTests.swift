// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// Where a find matched: a row found by its transcript quotes the line with its time, and a
/// find says how many of the episodes it read had a transcript to search.
final class FindMatchLineTests: XCTestCase {
    private let feedURL = "https://example.com/coast.rss"

    private func library() async throws -> (repository: PodcastRepository, database: PodcastDatabase, episodes: [PodcastEpisode]) {
        let database = try PodcastDatabase(preview: ())
        let feed = ParsedFeed(title: "Coast", author: nil, summary: nil, artworkURL: nil, episodes: (1...3).map { day in
            ParsedEpisode(guid: "e\(day)", title: "Episode \(day)", description: "Plain notes.",
                          audioURL: "https://example.com/e\(day).mp3",
                          publishedAt: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + day * 86_400)),
                          duration: 3_600, artworkURL: nil)
        })
        let showID = try await database.upsertFeed(feedURL: feedURL, feed: feed)
        let episodes = try await database.loadEpisodes(EpisodeQuerySpec(scope: .init(showIDs: [showID])))
        let repository = PodcastRepository(database: database, feedLoader: { _, _ in feed })
        return (repository, database, episodes)
    }

    func testAnEpisodeFoundByItsTranscriptQuotesTheLineWithItsTime() async throws {
        let (repository, database, episodes) = try await library()
        let episode = try XCTUnwrap(episodes.first)
        let transcript = EpisodeTranscript(cues: [
            TranscriptCue(id: 0, start: 5, text: "Welcome back to the show."),
            TranscriptCue(id: 1, start: 750, text: "We drove out to the lighthouse"),
            TranscriptCue(id: 2, start: 755, text: "at the end of the point.")
        ], isTimed: true)
        try await database.saveTranscript(transcript, forEpisodeID: episode.id, sourceURL: "https://example.com/t.vtt")

        let lines = try await repository.searchMatchLines(text: "lighthouse", for: [episode])
        XCTAssertEqual(lines.notes[episode.id]?.hasPrefix("12:30  "), true, "\(lines.notes)")
        XCTAssertTrue(lines.notes[episode.id]?.contains("lighthouse") == true)

        // A phrase across two lines is found, anchored in the first.
        let phrase = try await repository.searchMatchLines(text: "\"lighthouse at the end\"", for: [episode])
        XCTAssertEqual(phrase.notes[episode.id]?.hasPrefix("12:30  "), true, "\(phrase.notes)")

        // Untimed lines are quoted with no time.
        try await database.saveTranscript(EpisodeTranscript(cues: transcript.cues, isTimed: false),
                                          forEpisodeID: episode.id, sourceURL: "https://example.com/t.vtt")
        let untimed = try await repository.searchMatchLines(text: "lighthouse", for: [episode])
        XCTAssertEqual(untimed.notes[episode.id], "…drove out to the lighthouse at the end of the point.")
    }

    func testAFindCountsTheTranscriptsItSearched() async throws {
        let (repository, database, episodes) = try await library()
        let spec = EpisodeQuerySpec(scope: .init(showIDs: [episodes[0].showID]))
        var coverage = try await repository.transcriptCoverage(spec)
        XCTAssertEqual(coverage, TranscriptCoverage(searched: 0, of: 0), "no feed names a transcript")
        XCTAssertFalse(coverage.isPartial)

        try await database.saveTranscript(EpisodeTranscript(cues: [TranscriptCue(id: 0, start: 0, text: "Hello")], isTimed: true),
                                          forEpisodeID: episodes[1].id, sourceURL: "https://example.com/t.vtt")
        var finding = spec
        finding.findText = "nothing matches this"
        coverage = try await repository.transcriptCoverage(finding)
        XCTAssertEqual(coverage, TranscriptCoverage(searched: 1, of: 1), "counted over the page's episodes, not the find's")
        XCTAssertFalse(coverage.isPartial, "every transcript there is was searched")

        let library = try await repository.searchTranscriptCoverage()
        XCTAssertEqual(library, TranscriptCoverage(searched: 1, of: 1))
    }

    /// "1 of 226 transcripts searched": the "of" is the episodes that have a transcript to
    /// search, the feed's or one kept here, not every episode read.
    func testTheCountIsOfTranscriptsNotEpisodes() async throws {
        let database = try PodcastDatabase(preview: ())
        let feed = ParsedFeed(title: "Coast", author: nil, summary: nil, artworkURL: nil, episodes: (1...5).map { day in
            ParsedEpisode(guid: "e\(day)", title: "Episode \(day)", description: "Plain notes.",
                          audioURL: "https://example.com/e\(day).mp3",
                          publishedAt: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + day * 86_400)),
                          duration: 3_600, artworkURL: nil,
                          transcript: day <= 3 ? ParsedTranscriptLink(url: "https://example.com/e\(day).vtt") : nil)
        })
        let showID = try await database.upsertFeed(feedURL: feedURL, feed: feed)
        let episodes = try await database.loadEpisodes(EpisodeQuerySpec(scope: .init(showIDs: [showID])))
        let repository = PodcastRepository(database: database, feedLoader: { _, _ in feed })
        let withLink = try XCTUnwrap(episodes.first { $0.guid == "e1" })
        try await database.saveTranscript(EpisodeTranscript(cues: [TranscriptCue(id: 0, start: 0, text: "Hello")], isTimed: true),
                                          forEpisodeID: withLink.id, sourceURL: "https://example.com/e1.vtt")

        let spec = EpisodeQuerySpec(scope: .init(showIDs: [showID]))
        let page = try await repository.transcriptCoverage(spec)
        XCTAssertEqual(page, TranscriptCoverage(searched: 1, of: 3))
        let search = try await repository.searchTranscriptCoverage()
        XCTAssertEqual(search, TranscriptCoverage(searched: 1, of: 3))

        // One made here, with no link in the feed, has a transcript to search too.
        let made = try XCTUnwrap(episodes.first { $0.guid == "e5" })
        try await database.saveTranscript(EpisodeTranscript(cues: [TranscriptCue(id: 0, start: 0, text: "Hi")], isTimed: true),
                                          forEpisodeID: made.id, sourceURL: "generated:en_US")
        let afterMaking = try await repository.searchTranscriptCoverage()
        XCTAssertEqual(afterMaking, TranscriptCoverage(searched: 2, of: 4))
    }

    /// Notes whose markup the publisher escaped twice (`&lt;b&gt;` inside a link's text) read
    /// as text in the match line, not as "<b>Jukebox has l…".
    func testAMatchLineLeavesOutMarkupEscapedTwice() async throws {
        let database = try PodcastDatabase(preview: ())
        let notes = #"<p><a href="https://example.com/post">&lt;b&gt;And on 4 Oct:&lt;/b&gt; "cats make no honey from tea&hellip; &lt;b&gt;Jukebox has legitimised tea making.&lt;/b&gt;"</a></p>"#
        let feed = ParsedFeed(title: "Coast", author: nil, summary: nil, artworkURL: nil, episodes: [
            ParsedEpisode(guid: "e1", title: "Episode 1", description: notes,
                          audioURL: "https://example.com/e1.mp3",
                          publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 3_600, artworkURL: nil)
        ])
        let showID = try await database.upsertFeed(feedURL: feedURL, feed: feed)
        let episodes = try await database.loadEpisodes(EpisodeQuerySpec(scope: .init(showIDs: [showID])))
        let repository = PodcastRepository(database: database, feedLoader: { _, _ in feed })

        let lines = try await repository.searchMatchLines(text: "jukebox", for: episodes)
        let line = try XCTUnwrap(lines.notes[episodes[0].id])
        XCTAssertTrue(line.contains("Jukebox has legitimised"), line)
        XCTAssertFalse(line.contains("<"), line)
        XCTAssertFalse(line.contains(">"), line)
        XCTAssertTrue(line.contains("tea making.\""), "an inline tag leaves no gap: \(line)")

        // Text with an angle bracket that isn't a tag keeps it.
        XCTAssertEqual(EpisodeDescriptionFormatter.matchLineText("Ratings &lt;3 and a &gt; b"), "Ratings <3 and a > b")
    }
}
