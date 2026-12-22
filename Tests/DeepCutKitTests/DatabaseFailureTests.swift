// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// A statement that fails partway (SQLite's progress handler, `failNextStatementForTesting`)
/// must reach the caller as an error: a short list, or a count of 0, taken for the whole
/// library is acted on (backups, sync's before and after) as if it were.
final class DatabaseFailureTests: XCTestCase {
    private func library() async throws -> PodcastDatabase {
        let database = try PodcastDatabase(preview: ())
        let episodes = (0 ..< 30).map { index in
            ParsedEpisode(
                guid: "e-\(index)", title: "Episode \(index)", description: "d", audioURL: "https://example.com/e-\(index).mp3",
                publishedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index) * 3_600), duration: 60, artworkURL: nil
            )
        }
        _ = try await database.upsertFeed(
            feedURL: "https://example.com/show.rss",
            feed: ParsedFeed(title: "Show", author: nil, summary: nil, artworkURL: nil, episodes: episodes)
        )
        for index in 0 ..< 5 {
            _ = try await database.saveEpisodeList(
                title: "List \(index)", showID: nil, selectedShowIDs: [], sort: .newestFirst, filter: .all,
                downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil
            )
        }
        return database
    }

    /// Fails the first statement of `read` at several depths, then lets the same read run
    /// whole. At every depth the read either throws or answers as the whole one does; at
    /// depth 0 it must throw.
    private func assertFailureIsNeverAShortAnswer<T: Equatable>(
        _ database: PodcastDatabase, _ what: String, file: StaticString = #filePath, line: UInt = #line,
        read: () async throws -> T
    ) async throws {
        let whole = try await read()
        var threw = 0
        for depth in [0, 2, 10, 40, 150, 600] {
            await database.failNextStatementForTesting(afterOps: depth)
            do {
                let answer = try await read()
                XCTAssertEqual(answer, whole, "\(what) failed after \(depth) steps and answered short", file: file, line: line)
            } catch {
                threw += 1
            }
            await database.clearInjectedFailureForTesting()
        }
        XCTAssertGreaterThan(threw, 0, "\(what): no injected failure reached the caller", file: file, line: line)
        let after = try await read()
        XCTAssertEqual(after, whole, "\(what) after the failures", file: file, line: line)
    }

    func testAFailedEpisodeReadThrowsInsteadOfAnsweringShort() async throws {
        let database = try await library()
        try await assertFailureIsNeverAShortAnswer(database, "loadEpisodes") {
            try await database.loadEpisodes(EpisodeQuerySpec()).map(\.id)
        }
    }

    func testAFailedCountThrowsInsteadOfAnsweringZero() async throws {
        let database = try await library()
        try await assertFailureIsNeverAShortAnswer(database, "countEpisodes") {
            try await database.countEpisodes(EpisodeQuerySpec())
        }
    }

    func testAFailedListReadThrowsInsteadOfAnsweringShort() async throws {
        let database = try await library()
        try await assertFailureIsNeverAShortAnswer(database, "loadEpisodeLists") {
            try await database.loadEpisodeLists().map(\.id)
        }
    }

    func testAFailedShowReadThrowsInsteadOfAnsweringShort() async throws {
        let database = try await library()
        try await assertFailureIsNeverAShortAnswer(database, "followedFeedURLs") {
            try await database.followedFeedURLs()
        }
    }

    func testAFailedSingleRowReadThrowsInsteadOfAnsweringZero() async throws {
        let database = try await library()
        try await assertFailureIsNeverAShortAnswer(database, "latestEpisodeRowID") {
            try await database.latestEpisodeRowID()
        }
    }

    func testAFailedSearchCountThrowsInsteadOfAnsweringZero() async throws {
        let database = try await library()
        let showID = try await database.loadShows().first?.id ?? 0
        try await assertFailureIsNeverAShortAnswer(database, "searchEpisodeCount") {
            try await database.searchEpisodeCount(text: "Episode", showID: showID)
        }
    }

    /// A held episode that can't be written back fails the import, which rolls back, rather
    /// than reporting success on a list short of its members.
    func testABackupImportFailsWhenAHeldMemberCannotBeWritten() async throws {
        let source = try PodcastDatabase(preview: ())
        let sourceRepository = PodcastRepository(database: source)
        let listID = try await sourceRepository.saveEpisodeList(
            title: "Kept", showID: nil, selectedShowIDs: [], sort: .newestFirst, filter: .all,
            downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil
        )
        let held = EphemeralPreviewEpisode.make(
            feedURL: "https://example.com/elsewhere.rss", guid: "held-1", title: "Held", showTitle: "Elsewhere",
            episodeDescription: "", audioURL: "https://example.com/held-1.mp3", publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
            duration: 60, episodeArtworkURL: nil, showArtworkURL: nil, resumePosition: 0
        )
        _ = try await sourceRepository.addHeldEpisode(held, toListID: listID, shown: false)
        let backup = try await sourceRepository.exportLibraryListsJSON()

        let target = try PodcastDatabase(preview: ())
        try await target.execute("""
            CREATE TRIGGER refuse_held BEFORE INSERT ON episodes WHEN NEW.guid = 'held-1'
            BEGIN SELECT RAISE(ABORT, 'refused'); END;
            """)
        let targetRepository = PodcastRepository(database: target)
        do {
            _ = try await targetRepository.importLibraryLists(fromJSONData: backup)
            XCTFail("the import reported success without the held member")
        } catch {}
        let lists = try await targetRepository.loadEpisodeLists()
        XCTAssertFalse(lists.contains { $0.title == "Kept" }, "the failed import rolled back")
    }

    func testAFailedWriteThrowsAndChangesNothing() async throws {
        let database = try await library()
        let all = try await database.loadEpisodes(EpisodeQuerySpec())
        let episode = try XCTUnwrap(all.first)
        let repository = PodcastRepository(database: database)
        await database.failNextStatementForTesting(afterOps: 0)
        do {
            try await repository.setPlayed(episodeID: episode.id, isPlayed: true)
            XCTFail("the write went through")
        } catch {}
        await database.clearInjectedFailureForTesting()
        let again = try await database.loadEpisodes(EpisodeQuerySpec())
        let reread = try XCTUnwrap(again.first { $0.id == episode.id })
        XCTAssertFalse(reread.state.isPlayed)
    }

    /// An enclosure, artwork or chapters link that isn't http(s) is dropped, so a hostile feed
    /// can't have the device read its own files as audio.
    func testAFileEnclosureIsNotKept() throws {
        let xml = """
        <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd" xmlns:podcast="https://podcastindex.org/namespace/1.0">
        <channel><title>Show</title>
          <itunes:image href="file:///Users/someone/secret.png"/>
          <item><title>One</title><guid>one</guid>
            <enclosure url="file:///Users/someone/Library/Application%20Support/deepcut/deepcut.sqlite" type="audio/mpeg"/>
            <itunes:image href="file:///etc/hosts"/>
            <podcast:chapters url="file:///etc/hosts" type="application/json"/>
          </item>
          <item><title>Two</title><guid>two</guid>
            <enclosure url="https://example.com/two.mp3" type="audio/mpeg"/>
            <itunes:image href="file:///etc/hosts"/>
            <podcast:chapters url="file:///etc/hosts" type="application/json"/>
          </item>
        </channel></rss>
        """
        let feed = try RSSFeedParser.parse(data: Data(xml.utf8), sourceURL: URL(string: "https://example.com/feed.xml")!)
        XCTAssertNil(feed.artworkURL)
        // An episode whose only audio is a file has no audio, and is not an episode.
        XCTAssertEqual(feed.episodes.map(\.guid), ["two"])
        let two = try XCTUnwrap(feed.episodes.first)
        XCTAssertEqual(two.audioURL, "https://example.com/two.mp3")
        XCTAssertNil(two.artworkURL)
        XCTAssertNil(two.chaptersURL)
    }
}
