// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SQLite3
import XCTest
@testable import DeepCutKit

/// A library made while an episode's saved mark was called a bookmark (and stored as a
/// favourite) is carried over to the names this build reads as it opens.
final class SavedRenameTests: XCTestCase {
    private let feedURL = "https://example.com/saved.rss"
    private var feedKey: String { FeedIdentity.key(for: feedURL) }

    private func feed() -> ParsedFeed {
        ParsedFeed(title: "Show", author: nil, summary: nil, artworkURL: nil, episodes: ["a", "b"].map {
            ParsedEpisode(guid: $0, title: $0, description: "", audioURL: "https://example.com/\($0).mp3",
                          publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 3_600, artworkURL: nil)
        })
    }

    private func count(_ db: PodcastDatabase, _ sql: String) async throws -> Int64 {
        try await db.syncRows(sql) { sqlite3_column_int64($0, 0) }.first ?? -1
    }

    func testALibraryUnderTheOldNamesIsCarriedOver() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "saved-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "library.sqlite")
        let first = try PodcastDatabase(at: url)
        _ = try await first.upsertFeed(feedURL: feedURL, feed: feed())
        let found = try await first.episodeID(feedURL: feedURL, episodeGUID: "a")
        let a = try XCTUnwrap(found)
        try await first.setEpisodeSaved(episodeID: a, isSaved: true)
        let listID = try await first.saveEpisodeList(
            title: "Keepers", showID: nil, sort: .newestFirst, filter: .all,
            downloadedOnly: false, savedOnly: true, showHidden: false, searchText: "", randomSeed: nil
        )
        let starting = try await count(first, "SELECT COUNT(*) FROM episode_lists WHERE sync_id = 'system:saved';")
        XCTAssertEqual(starting, 1, "a new library has the Saved starting list")

        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        // The write guards stand in the way of setting the old shape by hand; opening puts them back.
        try PodcastDatabase.dropSyncListGuard(on: try XCTUnwrap(handle))
        let old = [
            "DROP TRIGGER IF EXISTS sync_v4_guard_saved_insert;",
            "DROP TRIGGER IF EXISTS sync_v4_guard_saved_update;",
            "ALTER TABLE episodes RENAME COLUMN is_saved TO is_favorite;",
            "ALTER TABLE episode_lists RENAME COLUMN saved_only TO bookmarked_only;",
            "UPDATE episode_lists SET sync_id = 'system:bookmarked', title = 'Bookmarked' WHERE sync_id = 'system:saved';",
            "UPDATE sync_fields SET record = replace(record, 'system:saved', 'system:bookmarked'), sent = 1 WHERE record LIKE 'list%system:saved';",
            "UPDATE sync_fields SET value = '\"Bookmarked\"' WHERE record LIKE 'list%system:bookmarked' AND field = 'title';",
            "UPDATE sync_fields SET field = 'bm', sent = 1 WHERE field = 'saved';",
            "UPDATE sync_fields SET field = 'bookmarked_only', sent = 1 WHERE field = 'saved_only';",
        ]
        for sql in old {
            XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK, sql)
        }
        sqlite3_close(handle)

        let db = try PodcastDatabase(at: url)
        let episode = try await db.loadEpisode(episodeID: a)
        XCTAssertEqual(episode?.isSaved, true)
        let field = try await db.syncField(.episode(feedKey: feedKey, guid: "a"), "saved")
        XCTAssertEqual(field?.value, .bool(true))
        let oldFields = try await count(db, "SELECT COUNT(*) FROM sync_fields WHERE field IN ('bm', 'bookmarked_only') OR record LIKE '%system:bookmarked';")
        XCTAssertEqual(oldFields, 0)
        let renamedFields = try await count(db, "SELECT COUNT(*) FROM sync_fields WHERE field IN ('saved', 'saved_only');")
        let unsent = try await count(db, "SELECT COUNT(*) FROM sync_fields WHERE sent = 0 AND field IN ('saved', 'saved_only');")
        XCTAssertGreaterThanOrEqual(renamedFields, 3)
        XCTAssertEqual(unsent, renamedFields, "sent again under the new names")
        let lists = try await db.loadEpisodeLists()
        XCTAssertEqual(lists.first { $0.id == listID }?.savedOnly, true)
        let renamed = try await db.syncRows("SELECT title, saved_only FROM episode_lists WHERE sync_id = 'system:saved';") {
            "\(String(cString: sqlite3_column_text($0, 0))) \(sqlite3_column_int64($0, 1))"
        }
        XCTAssertEqual(renamed, ["Saved 1"])
        let restored = try await db.restoreDefaultEpisodeLists()
        XCTAssertEqual(restored, 0, "the starting list isn't made again")
        let mismatches = try await db.syncProjectionMismatches()
        XCTAssertEqual(mismatches, [])
    }
}
