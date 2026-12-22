// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

@testable import DeepCutKit
import SQLite3
import XCTest

/// The ids kept to be given back across an unfollow and a follow are found by a digest of their
/// key, so the table holds no feed's address, with any token in it.
final class RetiredRowIDTests: XCTestCase {
    private let feedURL = "https://private.example.com/feed.xml?token=SECRETTOKEN"

    private func feed(_ guids: [String]) -> ParsedFeed {
        ParsedFeed(title: "Private", author: nil, summary: nil, artworkURL: nil, episodes: guids.enumerated().map { index, guid in
            ParsedEpisode(guid: guid, title: "Episode \(guid)", description: "", audioURL: "https://private.example.com/\(guid).mp3",
                          publishedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index) * 86_400), duration: 600,
                          artworkURL: nil, linkURL: nil)
        })
    }

    private func keys(_ db: PodcastDatabase) async throws -> [String] {
        try await db.syncRows("SELECT kind || ' ' || key FROM retired_row_ids ORDER BY kind;") { String(cString: sqlite3_column_text($0, 0)) }
    }

    private func id(_ db: PodcastDatabase, _ sql: String) async throws -> Int64 {
        try await db.syncRows(sql) { sqlite3_column_int64($0, 0) }.first ?? -1
    }

    func testRetiredIDsKeepNoFeedsAddress() async throws {
        let db = try PodcastDatabase(preview: ())
        let showID = try await db.upsertFeed(feedURL: feedURL, feed: feed(["a"]))
        let episodeID = try await id(db, "SELECT id FROM episodes;")
        let listID = try await db.saveEpisodeList(
            title: "Gone", showID: nil, sort: .newestFirst, filter: .all,
            downloadedOnly: false, bookmarksOnly: false, showHidden: false, searchText: "", randomSeed: nil
        )
        try await db.deleteEpisodeList(id: listID)
        try await db.deleteShow(showID: showID)

        let stored = try await keys(db)
        XCTAssertEqual(stored.map { $0.split(separator: " ").first.map(String.init) }, ["episode", "list", "show"])
        for entry in stored {
            XCTAssertFalse(entry.contains("SECRETTOKEN"), entry)
            XCTAssertFalse(entry.contains("example.com"), entry)
            XCTAssertTrue(PodcastDatabase.isRetiredKeyDigest(String(entry.split(separator: " ")[1])), entry)
        }

        // Followed again, the show and its episode have their ids back.
        let again = try await db.upsertFeed(feedURL: feedURL, feed: feed(["a"]))
        XCTAssertEqual(again, showID)
        let episodeAgain = try await id(db, "SELECT id FROM episodes;")
        XCTAssertEqual(episodeAgain, episodeID)
    }

    func testAnOlderLibrarysPlainKeysAreDigestedOnOpen() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "retired-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "library.sqlite")
        let first = try PodcastDatabase(at: url)
        let showID = try await first.upsertFeed(feedURL: feedURL, feed: feed(["a"]))
        let episodeID = try await id(first, "SELECT id FROM episodes;")
        try await first.deleteShow(showID: showID)

        // As a library from before wrote them: the feed key and the show's id with the GUID.
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        let plain = """
        DELETE FROM retired_row_ids;
        INSERT INTO retired_row_ids (kind, key, id) VALUES ('show', '\(FeedIdentity.key(for: feedURL))', \(showID));
        INSERT INTO retired_row_ids (kind, key, id) VALUES ('episode', '\(showID)' || char(31) || 'a', \(episodeID));
        """
        XCTAssertEqual(sqlite3_exec(handle, plain, nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)

        let reopened = try PodcastDatabase(at: url)
        let stored = try await keys(reopened)
        XCTAssertEqual(stored.count, 2)
        for entry in stored {
            XCTAssertFalse(entry.contains("example.com"), entry)
            XCTAssertTrue(PodcastDatabase.isRetiredKeyDigest(String(entry.split(separator: " ")[1])), entry)
        }
        let again = try await reopened.upsertFeed(feedURL: feedURL, feed: feed(["a"]))
        XCTAssertEqual(again, showID)
        let episodeAgain = try await id(reopened, "SELECT id FROM episodes;")
        XCTAssertEqual(episodeAgain, episodeID)
    }
}
