// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SQLite3
import XCTest
@testable import DeepCutKit

/// When an episode came into the library, which a refresh's new episodes are told by, and
/// when a show's feed last answered.
final class EpisodeArrivalTests: XCTestCase {
    private func feed(_ count: Int, title: String = "Show") -> ParsedFeed {
        ParsedFeed(
            title: title, author: nil, summary: nil, artworkURL: nil,
            episodes: (0 ..< count).map { index in
                ParsedEpisode(
                    guid: "e-\(index)", title: "Episode \(index)", description: "",
                    audioURL: "https://example.com/\(index).mp3",
                    publishedAt: Date(timeIntervalSince1970: TimeInterval(1_600_000_000 + index * 86_400)),
                    duration: 60, artworkURL: nil, linkURL: index == 0 ? "https://example.com/page-0" : nil
                )
            }
        )
    }

    func testAnEpisodeKeepsTheDateItWasFirstSeen() async throws {
        let database = try PodcastDatabase(preview: ())
        let before = Date().addingTimeInterval(-1)
        let showID = try await database.upsertFeed(feedURL: "https://example.com/feed.rss", feed: feed(2))
        let first = try await database.episodeIDs(addedSince: before)
        XCTAssertEqual(first.count, 2)
        let details = try await database.episodeRecordDetails(episodeIDs: first)
        let added = try XCTUnwrap(details[first[0]]?.addedAt)
        XCTAssertGreaterThanOrEqual(added, before)
        XCTAssertEqual(details.values.compactMap(\.pageURL).map(\.absoluteString), ["https://example.com/page-0"])

        // Read again with one more: only the new one is newer than the first read.
        let middle = Date().addingTimeInterval(0.01)
        try await Task.sleep(for: .milliseconds(20))
        _ = try await database.upsertFeed(feedURL: "https://example.com/feed.rss", feed: feed(3))
        let new = try await database.episodeIDs(addedSince: middle)
        XCTAssertEqual(new.count, 1)
        let again = try await database.episodeRecordDetails(episodeIDs: first)
        XCTAssertEqual(again[first[0]]?.addedAt, added)
        let elsewhere = try await database.episodeIDs(addedSince: before, showID: showID + 1)
        XCTAssertEqual(elsewhere, [])

        let statuses = try await database.showFeedStatuses()
        let status = try XCTUnwrap(statuses[showID])
        XCTAssertNotNil(status.lastRefreshed)
        XCTAssertNil(status.failingSince)
    }

    func testAnEpisodeIsFoundByItsExactTitle() async throws {
        let database = try PodcastDatabase(preview: ())
        _ = try await database.upsertFeed(feedURL: "https://example.com/feed.rss", feed: feed(12))
        let exact = try await database.episodeIDs(titled: "episode 1")
        XCTAssertEqual(exact.count, 1)
        let partial = try await database.episodeIDs(titled: "Episode")
        XCTAssertEqual(partial.count, 0)
    }

    /// A library from before the column has its episodes dated by their publishing, once.
    func testEpisodesAlreadyHereAreGivenTheirPublishDate() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "arrivals-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Library.sqlite")
        do {
            let database = try PodcastDatabase(at: file)
            _ = try await database.upsertFeed(feedURL: "https://example.com/feed.rss", feed: feed(2))
            await database.checkpoint()
        }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
        for sql in ["DROP INDEX idx_episodes_added;", "ALTER TABLE episodes DROP COLUMN added_at;"] {
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_close(db)

        let database = try PodcastDatabase(at: file)
        let ids = try await database.episodeIDs(addedSince: Date(timeIntervalSince1970: 0))
        let details = try await database.episodeRecordDetails(episodeIDs: ids)
        let dates = Set(details.values.compactMap(\.addedAt))
        XCTAssertEqual(dates, [Date(timeIntervalSince1970: 1_600_000_000), Date(timeIntervalSince1970: 1_600_086_400)])
    }
}
