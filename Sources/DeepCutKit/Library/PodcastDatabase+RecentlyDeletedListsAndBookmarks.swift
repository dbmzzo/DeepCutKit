// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// A list deleted on this device, kept for a while so it can be put back whole. Deleting a
/// list writes its `live` field off and nothing else, so every other field (its settings, its
/// members and their order, its group and place) stays in the sync store; restoring writes
/// `live` on again and the list is drawn from them as it was, here and on every device.
/// Device-only, as ``RecentlyDeletedShow`` is.
public struct RecentlyDeletedList: Identifiable, Hashable, Sendable {
    public let id: Int64
    public let title: String
    /// Its episodes added by hand when it was deleted.
    public let handAdded: Int
    public let deletedAt: Date

    public init(id: Int64, title: String, handAdded: Int, deletedAt: Date) {
        self.id = id
        self.title = title
        self.handAdded = handAdded
        self.deletedAt = deletedAt
    }

    public var expiresAt: Date { deletedAt.addingTimeInterval(PodcastDatabase.recentlyDeletedKeptFor) }

    public func daysLeft(now: Date = Date()) -> Int {
        max(0, Int((expiresAt.timeIntervalSince(now) / 86_400).rounded(.up)))
    }
}

/// A bookmark deleted on this device, kept for a while so it can be put back with its id, time and
/// note. Device-only, as ``RecentlyDeletedShow`` is.
public struct RecentlyDeletedBookmark: Identifiable, Hashable, Sendable {
    public let id: Int64
    public let time: Double
    public let note: String
    public let showTitle: String
    public let episodeTitle: String
    public let deletedAt: Date

    public init(id: Int64, time: Double, note: String, showTitle: String, episodeTitle: String, deletedAt: Date) {
        self.id = id
        self.time = time
        self.note = note
        self.showTitle = showTitle
        self.episodeTitle = episodeTitle
        self.deletedAt = deletedAt
    }

    public var expiresAt: Date { deletedAt.addingTimeInterval(PodcastDatabase.recentlyDeletedKeptFor) }

    public func daysLeft(now: Date = Date()) -> Int {
        max(0, Int((expiresAt.timeIntervalSince(now) / 86_400).rounded(.up)))
    }
}

extension PodcastDatabase {
    static let recentlyDeletedListsAndBookmarksSchema = [
        // A list deleted here, by its sync id, which its fields are kept under.
        """
        CREATE TABLE IF NOT EXISTS recently_deleted_lists (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            sync_id TEXT NOT NULL,
            title TEXT NOT NULL,
            hand_added INTEGER NOT NULL,
            deleted_at REAL NOT NULL
        );
        """,
        // A bookmark deleted here: the bookmark itself, its episode by feed and GUID, and the episode's
        // `snap` for drawing its row again where it has gone.
        """
        CREATE TABLE IF NOT EXISTS recently_deleted_bookmarks (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            bookmark_id TEXT NOT NULL,
            time_seconds REAL NOT NULL,
            note TEXT NOT NULL,
            end_seconds REAL,
            feed_key TEXT NOT NULL,
            guid TEXT NOT NULL,
            snap TEXT,
            show_title TEXT NOT NULL,
            episode_title TEXT NOT NULL,
            deleted_at REAL NOT NULL
        );
        """,
    ]

    // MARK: Lists

    /// Keeps an entry for the list about to be deleted. A list deleted again has one entry,
    /// the latest.
    func keepRecentlyDeletedList(id: Int64, now: Date = Date()) throws {
        guard let list = try syncRows("SELECT sync_id, title FROM episode_lists WHERE id = ? AND sync_id IS NOT NULL;",
                                      [.int(id)], row: { (string(from: $0, column: 0), string(from: $0, column: 1)) }).first
        else { return }
        let handAdded = try syncRows(
            "SELECT COUNT(*) FROM episode_list_members WHERE list_id = ? AND disposition != 'excluded';", [.int(id)]
        ) { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
        try syncRun("DELETE FROM recently_deleted_lists WHERE sync_id = ?;", [.text(list.0)])
        try syncRun("INSERT INTO recently_deleted_lists (sync_id, title, hand_added, deleted_at) VALUES (?, ?, ?, ?);",
                    [.text(list.0), .text(list.1), .int(Int64(handAdded)), .double(now.timeIntervalSince1970)])
    }

    /// Every list entry, the latest first. One whose list came back another way (an edit
    /// elsewhere, a backup) is let go; one past its 30 days isn't offered.
    public func recentlyDeletedLists(now: Date = Date()) throws -> [RecentlyDeletedList] {
        for (entry, syncID) in try syncRows("SELECT id, sync_id FROM recently_deleted_lists;", row: {
            (sqlite3_column_int64($0, 0), string(from: $0, column: 1))
        }) where try syncListIsLive(syncID) {
            try syncRun("DELETE FROM recently_deleted_lists WHERE id = ?;", [.int(entry)])
        }
        return try syncRows("""
        SELECT id, title, hand_added, deleted_at FROM recently_deleted_lists WHERE deleted_at >= ?
        ORDER BY deleted_at DESC, id DESC;
        """, [.double(now.timeIntervalSince1970 - Self.recentlyDeletedKeptFor)]) {
            RecentlyDeletedList(id: sqlite3_column_int64($0, 0), title: string(from: $0, column: 1),
                                handAdded: Int(sqlite3_column_int64($0, 2)),
                                deletedAt: Date(timeIntervalSince1970: sqlite3_column_double($0, 3)))
        }
    }

    /// Puts the list back as it was and lets the entry go: its `live` field on again, stamped
    /// past the deletion, and the list drawn from its fields, under the row id it had where
    /// that is free. One brought back meanwhile (an edit elsewhere revives a list) is left as
    /// it is. A group removed while it was gone is let go of, and a place another list or a
    /// group has taken since is given up for the end of the root. Returns the list's row id.
    @discardableResult
    public func restoreRecentlyDeletedList(id: Int64) throws -> Int64? {
        guard let syncID = try syncRows("SELECT sync_id FROM recently_deleted_lists WHERE id = ?;", [.int(id)],
                                        row: { string(from: $0, column: 0) }).first
        else { return nil }
        return try inTransaction {
            var restored = false
            if try !syncListIsLive(syncID) {
                _ = try writeSyncFields([(SyncFieldRef(.list(syncID: syncID), SyncListField.live), .value(.bool(true)))])
                try projectSyncLists(nil)
                restored = true
            }
            try syncRun("DELETE FROM recently_deleted_lists WHERE id = ?;", [.int(id)])
            let rowID = try syncRows("SELECT id FROM episode_lists WHERE sync_id = ? LIMIT 1;", [.text(syncID)]) {
                sqlite3_column_int64($0, 0)
            }.first
            if restored, let rowID { try settleRestoredListPlace(rowID) }
            return rowID
        }
    }

    /// A restored list's group and place, as the root reads them now: a group removed while
    /// it was gone is written as none, and a place held by another list or a group moves to
    /// after every name. Through the list's own write, so they travel.
    private func settleRestoredListPlace(_ rowID: Int64) throws {
        guard let row = try syncRows("SELECT COALESCE(list_group, ''), display_order FROM episode_lists WHERE id = ?;",
                                     [.int(rowID)], row: { (string(from: $0, column: 0), Int(sqlite3_column_int64($0, 1))) }).first
        else { return }
        let groups = try listGroups()
        let deadGroup = !row.0.isEmpty && !groups.contains { $0.id == row.0 }
        let taken = try !syncRows("SELECT 1 FROM episode_lists WHERE display_order = ? AND id != ? LIMIT 1;",
                                  [.int(Int64(row.1)), .int(rowID)], row: { _ in true }).isEmpty
            || groups.contains { $0.order == row.1 }
        guard deadGroup || taken else { return }
        let last = max(try syncRows("SELECT COALESCE(MAX(display_order), 0) FROM episode_lists WHERE id != ?;",
                                    [.int(rowID)], row: { Int(sqlite3_column_int64($0, 0)) }).first ?? 0,
                       groups.map(\.order).max() ?? 0)
        try withSyncListWrites(lists: [rowID]) {
            try syncRun("UPDATE episode_lists SET list_group = ?, display_order = ? WHERE id = ?;",
                        [.text(deadGroup ? "" : row.0), .int(Int64(taken ? last + 1 : row.1)), .int(rowID)])
        }
    }

    /// A list entry's title; nil where there is no such entry.
    func recentlyDeletedListTitle(_ id: Int64) throws -> String? {
        try syncRows("SELECT title FROM recently_deleted_lists WHERE id = ?;", [.int(id)]) { string(from: $0, column: 0) }.first
    }

    public func deleteRecentlyDeletedList(id: Int64) throws {
        try syncRun("DELETE FROM recently_deleted_lists WHERE id = ?;", [.int(id)])
    }

    // MARK: Bookmarks

    /// Keeps an entry for the bookmark about to be removed, the latest for that bookmark; its
    /// id, for the removal's stamp (`markRecentlyDeletedBookmarkThrough`).
    @discardableResult
    func keepRecentlyDeletedBookmark(_ bookmark: EpisodeBookmark, now: Date = Date()) throws -> Int64? {
        guard let key = try syncEpisodeKey(episodeID: bookmark.episodeID),
              let titles = try syncRows("SELECT e.title, s.title FROM episodes e JOIN shows s ON s.id = e.show_id WHERE e.id = ?;",
                                        [.int(bookmark.episodeID)], row: { (string(from: $0, column: 0), string(from: $0, column: 1)) }).first
        else { return nil }
        let snap = try librarySyncSnapshot(element: Self.syncListElement(feedKey: key.feedKey, guid: key.guid))?.canonical
        try syncRun("DELETE FROM recently_deleted_bookmarks WHERE bookmark_id = ?;", [.text(bookmark.id)])
        let binds: [SyncBind] = [.text(bookmark.id), .double(bookmark.time), .text(bookmark.note), .double(bookmark.end),
                                 .text(key.feedKey), .text(key.guid), .text(snap), .text(titles.1), .text(titles.0),
                                 .double(now.timeIntervalSince1970)]
        try syncRun("""
        INSERT INTO recently_deleted_bookmarks (bookmark_id, time_seconds, note, end_seconds, feed_key, guid, snap, show_title, episode_title, deleted_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """, binds)
        return sqlite3_last_insert_rowid(db)
    }

    /// The removal's stamp on its entry: a field stamped past it was written since.
    func markRecentlyDeletedBookmarkThrough(_ id: Int64, stamp: SyncStamp) throws {
        try syncRun("UPDATE recently_deleted_bookmarks SET through_hlc = ?, through_device = ? WHERE id = ?;",
                    [.int(stamp.hlc), .int(stamp.device), .int(id)])
    }

    /// Every bookmark entry, the latest first. One whose bookmark came back another way (an
    /// edit elsewhere, an import) is let go; one past its 30 days isn't offered.
    public func recentlyDeletedBookmarks(now: Date = Date()) throws -> [RecentlyDeletedBookmark] {
        for entry in try syncRows("SELECT id, bookmark_id, feed_key, guid FROM recently_deleted_bookmarks;", row: {
            (id: sqlite3_column_int64($0, 0), bookmark: string(from: $0, column: 1),
             feedKey: string(from: $0, column: 2), guid: string(from: $0, column: 3))
        }) where try syncEpisodeBookmarks(feedKey: entry.feedKey, guid: entry.guid).contains(where: { $0.id == entry.bookmark }) {
            try syncRun("DELETE FROM recently_deleted_bookmarks WHERE id = ?;", [.int(entry.id)])
        }
        return try syncRows("""
        SELECT id, time_seconds, note, show_title, episode_title, deleted_at FROM recently_deleted_bookmarks
        WHERE deleted_at >= ? ORDER BY deleted_at DESC, id DESC;
        """, [.double(now.timeIntervalSince1970 - Self.recentlyDeletedKeptFor)]) {
            RecentlyDeletedBookmark(id: sqlite3_column_int64($0, 0), time: sqlite3_column_double($0, 1),
                               note: string(from: $0, column: 2), showTitle: string(from: $0, column: 3),
                               episodeTitle: string(from: $0, column: 4),
                               deletedAt: Date(timeIntervalSince1970: sqlite3_column_double($0, 5)))
        }
    }

    /// Puts the bookmark back, with its id, and lets the entry go: only where nothing has
    /// written it since it was deleted (an edit elsewhere brought it back with a later note,
    /// which stands). Its episode's row is drawn again from its snapshot where it was let go.
    /// Returns the episode's row id; nil where it can't be drawn.
    @discardableResult
    public func restoreRecentlyDeletedBookmark(id: Int64) throws -> Int64? {
        guard let entry = try syncRows("""
        SELECT bookmark_id, time_seconds, note, end_seconds, feed_key, guid, snap, through_hlc, COALESCE(through_device, 0)
        FROM recently_deleted_bookmarks WHERE id = ?;
        """, [.int(id)], row: { statement in
            (bookmark: string(from: statement, column: 0), time: sqlite3_column_double(statement, 1),
             note: string(from: statement, column: 2),
             end: sqlite3_column_type(statement, 3) == SQLITE_NULL ? nil : sqlite3_column_double(statement, 3),
             feedKey: string(from: statement, column: 4), guid: string(from: statement, column: 5),
             snap: optionalString(from: statement, column: 6),
             through: sqlite3_column_type(statement, 7) == SQLITE_NULL
                ? nil : SyncStamp(hlc: sqlite3_column_int64(statement, 7), device: sqlite3_column_int64(statement, 8)))
        }).first else { return nil }
        return try inTransaction {
            let element = Self.syncListElement(feedKey: entry.feedKey, guid: entry.guid)
            if try syncLibraryEpisodeID(element: element) == nil, let snap = entry.snap, let value = try? SyncValue.parse(snap) {
                let ref = SyncFieldRef(.episode(feedKey: entry.feedKey, guid: entry.guid), SyncListField.snapshot)
                if try syncField(ref.record, ref.field) == nil { _ = try writeSyncFields([(ref, .value(value))]) }
            }
            guard let episodeID = try episodeRowID(element: element, makingFromSnapshot: true) else { return nil }
            let record = SyncRecordKey.episode(feedKey: entry.feedKey, guid: entry.guid)
            let live = try syncEpisodeBookmarks(feedKey: entry.feedKey, guid: entry.guid).contains { $0.id == entry.bookmark }
            // An entry from before its stamp was kept goes by what reads: a bookmark there is left.
            if try !syncFieldWrittenSince(record, SyncBookmarkField.prefix + entry.bookmark, through: entry.through),
               entry.through != nil || !live {
                try restoreEpisodeBookmark(EpisodeBookmark(id: entry.bookmark, episodeID: episodeID, time: entry.time, note: entry.note, end: entry.end))
            }
            try syncRun("DELETE FROM recently_deleted_bookmarks WHERE id = ?;", [.int(id)])
            return episodeID
        }
    }

    public func deleteRecentlyDeletedBookmark(id: Int64) throws {
        try syncRun("DELETE FROM recently_deleted_bookmarks WHERE id = ?;", [.int(id)])
    }

    /// A bookmark put back by its own Undo is no longer deleted.
    func forgetRecentlyDeletedBookmark(bookmarkID: String) throws {
        try syncRun("DELETE FROM recently_deleted_bookmarks WHERE bookmark_id = ?;", [.text(bookmarkID)])
    }
}

extension PodcastRepository {
    public func recentlyDeletedLists() async throws -> [RecentlyDeletedList] {
        try await database.recentlyDeletedLists()
    }

    public func recentlyDeletedBookmarks() async throws -> [RecentlyDeletedBookmark] {
        try await database.recentlyDeletedBookmarks()
    }

    @discardableResult
    public func restoreRecentlyDeletedList(id: Int64) async throws -> Int64? {
        let title = try await database.recentlyDeletedListTitle(id)
        let listID = try await database.restoreRecentlyDeletedList(id: id)
        if let title { await logActivity(.restored(.list), subject: title) }
        NotificationCenter.default.announce(EpisodeLibraryDidChange())
        if let listID { NotificationCenter.default.announce(EpisodeListDidChange(listID: listID)) }
        return listID
    }

    @discardableResult
    public func restoreRecentlyDeletedBookmark(id: Int64) async throws -> Int64? {
        let episodeID = try await database.restoreRecentlyDeletedBookmark(id: id)
        if let episodeID { await logActivity(.restored(.bookmark), episodeID: episodeID) }
        if let episodeID { NotificationCenter.default.announce(EpisodeBookmarksDidChange(episodeID: episodeID)) }
        return episodeID
    }

    public func deleteRecentlyDeletedList(id: Int64) async throws {
        try await database.deleteRecentlyDeletedList(id: id)
    }

    public func deleteRecentlyDeletedBookmark(id: Int64) async throws {
        try await database.deleteRecentlyDeletedBookmark(id: id)
    }
}
