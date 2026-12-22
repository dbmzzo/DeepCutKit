// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SQLite3
import XCTest
@testable import DeepCutKit

/// A library made while bookmarks were called pins is carried over to the names this build
/// reads as it opens, and Recently Deleted's kept episodes are read again under their new keys.
final class BookmarkRenameTests: XCTestCase {
    private let feedURL = "https://example.com/bookmarks.rss"
    private var feedKey: String { FeedIdentity.key(for: feedURL) }

    private func feed(_ guids: [String]) -> ParsedFeed {
        ParsedFeed(title: "Show", author: nil, summary: nil, artworkURL: nil, episodes: guids.map {
            ParsedEpisode(guid: $0, title: $0, description: "", audioURL: "https://example.com/\($0).mp3",
                          publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 3_600, artworkURL: nil)
        })
    }

    private func count(_ db: PodcastDatabase, _ sql: String) async throws -> Int64 {
        try await db.syncRows(sql) { sqlite3_column_int64($0, 0) }.first ?? -1
    }

    func testALibraryUnderTheOldNamesIsCarriedOver() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "bookmarks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "library.sqlite")
        let first = try PodcastDatabase(at: url)
        _ = try await first.upsertFeed(feedURL: feedURL, feed: feed(["a", "b"]))
        let found = try await first.episodeID(feedURL: feedURL, episodeGUID: "a")
        let a = try XCTUnwrap(found)
        let bookmark = try await first.addEpisodeBookmark(episodeID: a, at: 90, note: "kept note")
        let listID = try await first.saveEpisodeList(
            title: "Marked", showID: nil, sort: .oldestFirst, filter: .all,
            downloadedOnly: false, bookmarksOnly: true, showHidden: false, searchText: "", randomSeed: nil
        )
        let showID = try await count(first, "SELECT id FROM shows;")

        // A second show, unfollowed with a saved and bookmarked episode, for Recently Deleted.
        let goneURL = "https://example.com/gone.rss"
        _ = try await first.upsertFeed(feedURL: goneURL, feed: feed(["g"]))
        let goneFound = try await first.episodeID(feedURL: goneURL, episodeGUID: "g")
        let g = try XCTUnwrap(goneFound)
        try await first.setEpisodeSaved(episodeID: g, isSaved: true)
        _ = try await first.addEpisodeBookmark(episodeID: g, at: 30, note: "gone note")
        let goneShow = try await count(first, "SELECT show_id FROM episodes WHERE id = \(g);")
        try await first.deleteShow(showID: goneShow, removing: .everything)
        let before = try await first.recentlyDeletedShows()
        XCTAssertEqual(before.map(\.bookmarks), [1])

        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        try PodcastDatabase.dropSyncListGuard(on: try XCTUnwrap(handle))
        let old = [
            "DROP TRIGGER IF EXISTS sync_v4_guard_bookmarks_insert;",
            "DROP TRIGGER IF EXISTS sync_v4_guard_bookmarks_update;",
            "ALTER TABLE episode_bookmarks RENAME COLUMN bookmark_id TO pin_id;",
            "ALTER TABLE episode_bookmarks RENAME TO episode_pins;",
            "ALTER TABLE recently_deleted_bookmarks RENAME COLUMN bookmark_id TO pin_id;",
            "ALTER TABLE recently_deleted_bookmarks RENAME TO recently_deleted_pins;",
            "ALTER TABLE episode_lists RENAME COLUMN bookmarks_only TO pins_only;",
            "UPDATE sync_fields SET field = 'pin.' || substr(field, 10), sent = 1 WHERE field LIKE 'bookmark.%';",
            "UPDATE sync_fields SET field = 'pins_only', sent = 1 WHERE field = 'bookmarks_only';",
            "UPDATE recently_deleted SET episodes = replace(replace(episodes, '\"bookmarks\":', '\"pins\":'), '\"saved\":', '\"bookmarked\":');",
            "UPDATE episodes SET search_index_version = 7;",
            "DROP TABLE episode_search;",
            """
            CREATE VIRTUAL TABLE episode_search USING fts5(
                title, show_title, notes, transcript, pins, people,
                content = '', contentless_delete = 1, tokenize = 'unicode61 remove_diacritics 2', prefix = '2 3'
            );
            """,
        ]
        for sql in old {
            XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK, sql)
        }
        sqlite3_close(handle)

        let db = try PodcastDatabase(at: url)
        let carried = try await db.episodeBookmarks(episodeID: a)
        XCTAssertEqual(carried.map(\.id), [bookmark.id])
        XCTAssertEqual(carried.map(\.note), ["kept note"])
        let field = try await db.syncField(.episode(feedKey: feedKey, guid: "a"), "bookmark." + bookmark.id)
        XCTAssertNotNil(field)
        let oldFields = try await count(db, "SELECT COUNT(*) FROM sync_fields WHERE field LIKE 'pin.%' OR field = 'pins_only';")
        XCTAssertEqual(oldFields, 0)
        let unsent = try await count(db, "SELECT COUNT(*) FROM sync_fields WHERE sent = 0 AND (field LIKE 'bookmark.%' OR field = 'bookmarks_only');")
        let renamed = try await count(db, "SELECT COUNT(*) FROM sync_fields WHERE field LIKE 'bookmark.%' OR field = 'bookmarks_only';")
        XCTAssertGreaterThanOrEqual(renamed, 2)
        XCTAssertEqual(unsent, renamed, "sent again under the new names")
        let lists = try await db.loadEpisodeLists()
        XCTAssertEqual(lists.first { $0.id == listID }?.bookmarksOnly, true)
        try await db.indexAllEpisodesForSearch()
        let ids = try await db.searchEpisodeIDs(text: "kept note", showID: showID)
        XCTAssertEqual(ids, [a], "the index is made again and finds the note")
        let after = try await db.recentlyDeletedShows()
        XCTAssertEqual(after.map(\.bookmarks), [1], "Recently Deleted reads its kept episodes again")
        XCTAssertEqual(after.map(\.saved), [1])
        let mismatches = try await db.syncProjectionMismatches()
        XCTAssertEqual(mismatches, [])
    }
}
