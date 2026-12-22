// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SQLite3
import XCTest
@testable import DeepCutKit

/// What an earlier design of sync left in a library file is dropped or renamed when it opens,
/// and the library goes on working.
final class SyncSchemaTests: XCTestCase {
    private let feedURL = "https://example.com/alpha.rss"

    private func feed() -> ParsedFeed {
        ParsedFeed(
            title: "Alpha Show", author: nil, summary: nil, artworkURL: nil,
            episodes: (0 ..< 2).map { index in
                ParsedEpisode(
                    guid: "alpha-\(index)", title: "Alpha \(index)", description: "",
                    audioURL: "https://example.com/alpha-\(index).mp3",
                    publishedAt: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + index * 86_400)),
                    duration: 1800, artworkURL: nil
                )
            }
        )
    }

    private func count(_ db: PodcastDatabase, _ sql: String) async throws -> Int64 {
        try await db.syncRows(sql) { sqlite3_column_int64($0, 0) }.first ?? -1
    }

    /// A library with the earlier tables, the saved mark-time column and triggers that write
    /// those tables (on episodes, so they fire on every saved mark): opened, they are gone, what
    /// sync keeps (the device id, the cursor) is untouched, a saved mark is written, and a round
    /// through a folder carries it to another library.
    func testALibraryWithTheEarlierSyncTablesOpensDropsThemAndWorks() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "schema-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "library.sqlite")
        let feed = feed()
        let first = PodcastRepository(database: try PodcastDatabase(at: url), feedLoader: { _, _ in feed })
        _ = try await first.importShow(from: feedURL)
        let device = try await first.database.syncDeviceID()
        try await first.database.saveSyncCursor(Data("mark".utf8))

        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        let old = [
            "CREATE TABLE sync_outbox (id INTEGER PRIMARY KEY, record_type TEXT, k1 TEXT, changed_at REAL);",
            "CREATE TABLE sync_records (record_name TEXT PRIMARY KEY, pending INTEGER);",
            "CREATE TABLE sync_deferred (record_name TEXT PRIMARY KEY);",
            "CREATE TABLE episode_list_kept (list_id INTEGER, feed_key TEXT, episode_guid TEXT);",
            "CREATE TABLE audition_bookmarks (episode_id INTEGER PRIMARY KEY);",
            "ALTER TABLE episodes ADD COLUMN favorited_at REAL NOT NULL DEFAULT 0;",
            """
            CREATE TRIGGER sync_episodes_favorite AFTER UPDATE OF is_saved ON episodes
            BEGIN INSERT INTO sync_outbox (record_type, k1, changed_at) VALUES ('Episode', NEW.guid, 0); END;
            """,
            """
            CREATE TRIGGER episodes_favorited_stamp AFTER UPDATE OF is_saved ON episodes
            BEGIN UPDATE episodes SET favorited_at = 1 WHERE id = NEW.id; END;
            """,
            """
            CREATE TRIGGER audition_bookmarks_unset AFTER UPDATE OF is_saved ON episodes
            WHEN NEW.is_saved = 0 BEGIN DELETE FROM audition_bookmarks WHERE episode_id = NEW.id; END;
            """,
            // A trigger by a name the drop doesn't know, naming the column: left, it would
            // make the column's drop fail.
            """
            CREATE TRIGGER episodes_bookmark_time AFTER UPDATE OF is_saved ON episodes
            BEGIN UPDATE episodes SET favorited_at = 2 WHERE id = NEW.id; END;
            """,
            """
            CREATE TRIGGER lists_kept_gone AFTER DELETE ON episode_lists
            BEGIN DELETE FROM episode_list_kept WHERE list_id = OLD.id; END;
            """
        ]
        for sql in old {
            XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK, sql)
        }
        sqlite3_close(handle)

        let db = try PodcastDatabase(at: url)
        let repository = PodcastRepository(database: db, feedLoader: { _, _ in feed })
        for table in PodcastDatabase.retiredSyncTables {
            let left = try await count(db, "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = '\(table)';")
            XCTAssertEqual(left, 0, table)
        }
        let column = try await count(db, "SELECT COUNT(*) FROM pragma_table_info('episodes') WHERE name = 'favorited_at';")
        XCTAssertEqual(column, 0)
        let oldTriggers = try await count(db, """
            SELECT COUNT(*) FROM sqlite_master WHERE type = 'trigger' AND name IN
            ('sync_episodes_favorite', 'episodes_favorited_stamp', 'audition_bookmarks_unset', 'lists_kept_gone',
             'episodes_bookmark_time');
            """)
        XCTAssertEqual(oldTriggers, 0)
        let deviceAfter = try await db.syncDeviceID()
        XCTAssertEqual(deviceAfter, device, "the device id kept")
        let cursor = try await db.syncCursor()
        XCTAssertEqual(cursor, Data("mark".utf8), "the cursor kept")

        // A saved mark goes through every trigger on episodes.
        let id = try await db.syncRows("SELECT id FROM episodes WHERE guid = 'alpha-1';") { sqlite3_column_int64($0, 0) }.first
        try await repository.setEpisodeSaved(episodeID: try XCTUnwrap(id), isSaved: true)
        let mark = try await db.syncField(.episode(feedKey: FeedIdentity.key(for: feedURL), guid: "alpha-1"), "saved")
        XCTAssertEqual(mark?.value, .bool(true))

        // And a round through a folder carries it.
        let folder = directory.appending(path: "copy")
        try await db.saveSyncCursor(nil)
        await StoreSyncTransport(repository: repository, store: FolderSyncStore(folder: folder), pollEvery: nil).syncOnce()
        let other = PodcastRepository(database: try PodcastDatabase(preview: ()), feedLoader: { _, _ in feed })
        await StoreSyncTransport(repository: other, store: FolderSyncStore(folder: folder), pollEvery: nil).syncOnce()
        let saved = try await other.database.syncRows("SELECT guid FROM episodes WHERE is_saved = 1;") {
            String(cString: sqlite3_column_text($0, 0))
        }
        XCTAssertEqual(saved, ["alpha-1"])
    }
}
