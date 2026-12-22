// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SQLite3
import XCTest
@testable import DeepCutKit

/// A show that isn't followed can have a row (`shows.is_subscribed` 0), with rows for the
/// episodes kept of it. Nothing that means "the library" holds them: only a list that holds
/// one by hand, a query that names the show or the episode, and Search.
final class UnfollowedShowRowTests: XCTestCase {
    private func feed(_ name: String, episodes: Int) -> ParsedFeed {
        ParsedFeed(title: name, author: nil, summary: nil, artworkURL: nil, episodes: (0 ..< episodes).map { index in
            ParsedEpisode(
                guid: "\(name)-\(index)", title: "\(name) Episode \(index)", description: "<p>Words about pelicans.</p>",
                audioURL: "https://example.com/\(name)-\(index).mp3",
                publishedAt: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + index * 86_400)),
                duration: 1800, artworkURL: nil
            )
        })
    }

    /// Two shows of three episodes; the second marked not followed. Its show id.
    private func library() async throws -> (PodcastDatabase, kept: Int64) {
        let db = try PodcastDatabase(preview: ())
        _ = try await db.upsertFeed(feedURL: "https://example.com/in.rss", feed: feed("In", episodes: 3))
        let kept = try await db.upsertFeed(feedURL: "https://example.com/out.rss", feed: feed("Out", episodes: 3))
        try await db.syncRun("UPDATE shows SET is_subscribed = 0 WHERE id = ?;", [.int(kept)])
        try await db.indexAllEpisodesForSearch()
        return (db, kept)
    }

    func testTheLibraryHoldsOnlyFollowedShows() async throws {
        let (db, kept) = try await library()
        let shows = try await db.loadShows()
        XCTAssertEqual(shows.map(\.title), ["In"])
        let picker = try await db.loadShowsForSelector()
        XCTAssertEqual(picker.map(\.title), ["In"])
        let feeds = try await db.followedFeedURLs()
        XCTAssertEqual(feeds, ["https://example.com/in.rss"])
        let statuses = try await db.showFeedStatuses()
        XCTAssertNil(statuses[kept], "a show that isn't followed isn't refreshed")
        let recent = try await db.loadRecentEpisodes(limit: 20)
        XCTAssertTrue(recent.allSatisfy { $0.showID != kept })
    }

    func testAWholeLibraryListLeavesItsEpisodesOutButOneItHoldsByHand() async throws {
        let (db, kept) = try await library()
        var spec = EpisodeQuerySpec()
        spec.settings.sort = .oldestFirst
        let all = try await db.loadEpisodes(spec)
        XCTAssertEqual(all.map(\.guid), ["In-0", "In-1", "In-2"])
        let count = try await db.countEpisodes(spec)
        XCTAssertEqual(count, 3)
        spec.findText = "pelicans"
        let found = try await db.loadEpisodes(spec)
        XCTAssertEqual(found.count, 3, "a find in the whole library is the library's")

        // Asked for by its show, the rows are there: the show's own page.
        let page = try await db.loadEpisodes(EpisodeQuerySpec(scope: .init(showIDs: [kept])))
        XCTAssertEqual(page.count, 3)

        // A whole-library list that holds one by hand has that one.
        let held = try XCTUnwrap(page.first { $0.guid == "Out-1" })
        var holding = EpisodeQuerySpec(scope: .init(members: .init(included: [held.id])))
        holding.settings.sort = .oldestFirst
        let rows = try await db.loadEpisodes(holding)
        XCTAssertEqual(rows.map(\.guid), ["In-0", "In-1", "Out-1", "In-2"])
        let holdingCount = try await db.countEpisodes(holding)
        XCTAssertEqual(holdingCount, 4)
    }

    func testSyncTakesItForNotFollowed() async throws {
        let (db, _) = try await library()
        let changes = try await db.syncFollowChanges()
        XCTAssertEqual(changes.unfollow, [], "a row that isn't followed is nothing to unfollow")
    }
}
