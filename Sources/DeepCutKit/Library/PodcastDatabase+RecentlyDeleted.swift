// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// What an unfollow removed of what the reader marked in a show, kept for a while so it can
/// be put back: one entry an unfollow.
///
/// An unfollow removes the show's hand-added list entries, saved, bookmarks and this device's
/// downloads (``UnfollowRemoval``), as ordinary writes that travel to every device. The entry
/// is this device's alone: not synced, not in backups. Restoring writes ordinary changes
/// again (a saved mark, a bookmark, a list member), so what comes back comes back everywhere,
/// and only where nothing has written the same thing since the unfollow. Place and finish are
/// never written by a restore: following again brings them back. A download comes back as an
/// episode to download again; its file is not kept. The show's own settings on this device,
/// its new-episode notices and its automatic-download rule, are kept with the entry and come
/// back with it.
public struct RecentlyDeletedShow: Identifiable, Hashable, Sendable {
    public let id: Int64
    public let showTitle: String
    public let feedURL: String
    public let artworkURL: String?
    public let deletedAt: Date
    /// Episodes of the show that lists held by hand, each once.
    public let listEpisodes: Int
    public let saved: Int
    public let bookmarks: Int
    public let downloads: Int

    public init(id: Int64, showTitle: String, feedURL: String, artworkURL: String?, deletedAt: Date,
                listEpisodes: Int, saved: Int, bookmarks: Int, downloads: Int) {
        self.id = id
        self.showTitle = showTitle
        self.feedURL = feedURL
        self.artworkURL = artworkURL
        self.deletedAt = deletedAt
        self.listEpisodes = listEpisodes
        self.saved = saved
        self.bookmarks = bookmarks
        self.downloads = downloads
    }

    /// When it goes for good.
    public var expiresAt: Date { deletedAt.addingTimeInterval(PodcastDatabase.recentlyDeletedKeptFor) }

    /// Whole days left, at least 0.
    public func daysLeft(now: Date = Date()) -> Int {
        max(0, Int((expiresAt.timeIntervalSince(now) / 86_400).rounded(.up)))
    }
}

/// What restoring put back.
public struct RecentlyDeletedRestore: Equatable, Sendable {
    /// The episodes whose downloads were removed, to be downloaded again by the host.
    public var episodesToDownload: [Int64]
    /// Lists that got episodes back.
    public var listIDs: [Int64]
    /// Episodes that got bookmarks back.
    public var bookmarkedEpisodeIDs: [Int64]
    /// Of the episodes in the entry, those that couldn't be drawn again (no row, no snapshot).
    public var missing: Int

    public init(episodesToDownload: [Int64] = [], listIDs: [Int64] = [], bookmarkedEpisodeIDs: [Int64] = [], missing: Int = 0) {
        self.episodesToDownload = episodesToDownload
        self.listIDs = listIDs
        self.bookmarkedEpisodeIDs = bookmarkedEpisodeIDs
        self.missing = missing
    }
}

/// One episode of an entry, as it stood just before the unfollow.
struct RecentlyDeletedEpisode: Codable, Equatable {
    struct Bookmark: Codable, Equatable {
        var id: String
        var time: Double
        var note: String
        var end: Double?
    }

    struct Membership: Codable, Equatable {
        /// The list's sync id, which outlives its row id.
        var list: String
        var shown: Bool
        /// Where it stood among the list's members added by hand, so the episodes put back
        /// keep the reader's order among themselves. nil in an entry made before it was kept.
        var position: Int?
    }

    var guid: String
    /// The episode's `snap`, canonical JSON: what its row is drawn again from.
    var snap: String?
    var saved: Bool
    var bookmarks: [Bookmark]
    var lists: [Membership]
    var downloaded: Bool

    var isEmpty: Bool { !saved && bookmarks.isEmpty && lists.isEmpty && !downloaded }
}

extension PodcastDatabase {
    /// How long an entry is kept.
    public static let recentlyDeletedKeptFor: TimeInterval = 30 * 86_400

    static let recentlyDeletedSchema = [
        // One row an unfollow that removed something. Device-only: not synced, not in
        // backups. `episodes` is JSON, `[RecentlyDeletedEpisode]`.
        """
        CREATE TABLE IF NOT EXISTS recently_deleted (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            feed_url TEXT NOT NULL,
            show_title TEXT NOT NULL,
            artwork_url TEXT,
            deleted_at REAL NOT NULL,
            episodes TEXT NOT NULL
        );
        """,
        // A restored show's settings on this device, waiting for it to be followed here, by
        // its feed key: whether its new episodes are announced, and its automatic-download
        // rule's amount (nil: none). Taken as the show is next followed. Device-only.
        """
        CREATE TABLE IF NOT EXISTS show_settings_on_follow (
            feed_key TEXT PRIMARY KEY,
            notifies INTEGER NOT NULL,
            auto_download INTEGER
        );
        """,
    ]

    /// Columns added to the entries after they were made: the last stamp once the delete had
    /// written (`through_hlc`, `through_device`; nil in an entry made before it was kept), and a
    /// show's settings on this device as they stood (`notifies`, `auto_download`).
    static let recentlyDeletedColumns: [(table: String, column: String, alterSQL: String)] = [
        ("recently_deleted", "through_hlc", "ALTER TABLE recently_deleted ADD COLUMN through_hlc INTEGER;"),
        ("recently_deleted", "through_device", "ALTER TABLE recently_deleted ADD COLUMN through_device INTEGER;"),
        ("recently_deleted_bookmarks", "through_device", "ALTER TABLE recently_deleted_bookmarks ADD COLUMN through_device INTEGER;"),
        ("recently_deleted", "notifies", "ALTER TABLE recently_deleted ADD COLUMN notifies INTEGER NOT NULL DEFAULT 0;"),
        ("recently_deleted", "auto_download", "ALTER TABLE recently_deleted ADD COLUMN auto_download INTEGER;"),
        ("recently_deleted_bookmarks", "through_hlc", "ALTER TABLE recently_deleted_bookmarks ADD COLUMN through_hlc INTEGER;"),
    ]

    // MARK: Filling it

    /// What `removing` is about to take of the show, read before the unfollow writes: each
    /// episode it touches, with what of it goes.
    func recentlyDeletedEpisodes(showID: Int64, removing: UnfollowRemoval) throws -> [RecentlyDeletedEpisode] {
        guard !removing.isEmpty else { return [] }
        let handDownload = """
        EXISTS (SELECT 1 FROM episode_downloads d WHERE d.episode_id = e.id
                AND NOT EXISTS (SELECT 1 FROM auto_download_marks am WHERE am.episode_id = e.id AND am.skipped = 0))
        """
        let rows = try syncRows("""
        SELECT e.id, e.guid, sh.feed_key, COALESCE(e.is_saved, 0), \(handDownload)
        FROM episodes e JOIN shows sh ON sh.id = e.show_id
        WHERE e.show_id = ?
        ORDER BY e.published_at DESC, e.id;
        """, [.int(showID)]) { statement in
            (id: sqlite3_column_int64(statement, 0), guid: string(from: statement, column: 1),
             feedKey: optionalString(from: statement, column: 2) ?? "",
             saved: sqlite3_column_int(statement, 3) != 0, downloaded: sqlite3_column_int(statement, 4) != 0)
        }
        var found: [RecentlyDeletedEpisode] = []
        for row in rows {
            let bookmarks = removing.contains(.bookmarks) ? try syncRows(
                "SELECT bookmark_id, time_seconds, note, end_seconds FROM episode_bookmarks WHERE episode_id = ? ORDER BY time_seconds, bookmark_id;",
                [.int(row.id)]
            ) { statement in
                RecentlyDeletedEpisode.Bookmark(
                    id: string(from: statement, column: 0), time: sqlite3_column_double(statement, 1),
                    note: string(from: statement, column: 2),
                    end: sqlite3_column_type(statement, 3) == SQLITE_NULL ? nil : sqlite3_column_double(statement, 3)
                )
            } : []
            let lists = removing.contains(.listEpisodes) ? try syncRows("""
            SELECT l.sync_id, m.disposition, m.position FROM episode_list_members m JOIN episode_lists l ON l.id = m.list_id
            WHERE m.episode_id = ? AND m.disposition != 'excluded' AND l.sync_id IS NOT NULL
            ORDER BY m.list_id;
            """, [.int(row.id)]) { statement in
                RecentlyDeletedEpisode.Membership(list: string(from: statement, column: 0),
                                                  shown: string(from: statement, column: 1) == "shown",
                                                  position: Int(sqlite3_column_int64(statement, 2)))
            } : []
            var episode = RecentlyDeletedEpisode(
                guid: row.guid, snap: nil,
                saved: removing.contains(.saved) && row.saved,
                bookmarks: bookmarks, lists: lists,
                downloaded: removing.contains(.downloads) && row.downloaded
            )
            guard !episode.isEmpty else { continue }
            episode.snap = try librarySyncSnapshot(element: Self.syncListElement(feedKey: row.feedKey, guid: row.guid))?.canonical
            found.append(episode)
        }
        return found
    }

    /// Keeps an entry for the show, with the show's settings on this device as they stand:
    /// always with `keepingEmpty`, else only if anything was removed. An earlier entry for the
    /// same show that held nothing goes, as this one stands for it. Before the unfollow
    /// writes; its id, for `markRecentlyDeletedThrough`.
    @discardableResult
    func keepRecentlyDeleted(showID: Int64, episodes: [RecentlyDeletedEpisode], keepingEmpty: Bool = false,
                             now: Date = Date()) throws -> Int64? {
        guard !episodes.isEmpty || keepingEmpty,
              let show = try syncRows("SELECT feed_url, title, artwork_url FROM shows WHERE id = ?;", [.int(showID)], row: { statement in
                  (string(from: statement, column: 0), string(from: statement, column: 1), optionalString(from: statement, column: 2))
              }).first
        else { return nil }
        let json = String(decoding: try JSONEncoder().encode(episodes), as: UTF8.self)
        try forgetEmptyRecentlyDeleted(feedKey: FeedIdentity.key(for: show.0))
        let rule = try syncRows("SELECT amount FROM auto_download_rules WHERE show_id = ?;", [.int(showID)]) {
            sqlite3_column_int64($0, 0)
        }.first
        try syncRun("""
        INSERT INTO recently_deleted (feed_url, show_title, artwork_url, deleted_at, episodes, notifies, auto_download)
        VALUES (?, ?, ?, ?, ?, ?, ?);
        """, [.text(show.0), .text(show.1), .text(show.2), .double(now.timeIntervalSince1970), .text(json),
              .int(try notifiesOfNewEpisodes(showID: showID) ? 1 : 0), .int(rule)])
        return sqlite3_last_insert_rowid(db)
    }

    /// Notes on the entry the last stamp once the unfollow has written (the clock's, under this
    /// device): a field whose stamp beats it was written since, and a restore leaves it.
    func markRecentlyDeletedThrough(_ id: Int64) throws {
        try syncRun("UPDATE recently_deleted SET through_hlc = ?, through_device = ? WHERE id = ?;",
                    [.int(try syncFieldClock().last), .int(try syncDeviceID()), .int(id)])
    }

    // MARK: Reading it

    /// Lets go of the entries for a show that held nothing: an unfollow with nothing marked,
    /// which a later unfollow, or following the show again, makes pointless.
    func forgetEmptyRecentlyDeleted(feedKey: String) throws {
        let empty = try syncRows("SELECT id, feed_url, episodes FROM recently_deleted;") { statement in
            (sqlite3_column_int64(statement, 0), string(from: statement, column: 1), string(from: statement, column: 2))
        }.filter { FeedIdentity.key(for: $0.1) == feedKey && Self.decodeRecentlyDeleted($0.2).isEmpty }
        for (id, _, _) in empty {
            try syncRun("DELETE FROM recently_deleted WHERE id = ?;", [.int(id)])
        }
    }

    /// Every entry, the latest first. One past its 30 days isn't offered, though the launch's
    /// purge hasn't let it go yet. An entry that held nothing, for a show followed again since,
    /// is let go: there is nothing in it to put back.
    public func recentlyDeletedShows(now: Date = Date()) throws -> [RecentlyDeletedShow] {
        for feedURL in try followedFeedURLs() {
            try forgetEmptyRecentlyDeleted(feedKey: FeedIdentity.key(for: feedURL))
        }
        return try syncRows("""
        SELECT id, feed_url, show_title, artwork_url, deleted_at, episodes FROM recently_deleted
        WHERE deleted_at >= ? ORDER BY deleted_at DESC, id DESC;
        """, [.double(now.timeIntervalSince1970 - Self.recentlyDeletedKeptFor)]) { statement in
            let episodes = Self.decodeRecentlyDeleted(string(from: statement, column: 5))
            return RecentlyDeletedShow(
                id: sqlite3_column_int64(statement, 0), showTitle: string(from: statement, column: 2),
                feedURL: string(from: statement, column: 1), artworkURL: optionalString(from: statement, column: 3),
                deletedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 4)),
                listEpisodes: episodes.filter { !$0.lists.isEmpty }.count,
                saved: episodes.filter(\.saved).count,
                bookmarks: episodes.reduce(0) { $0 + $1.bookmarks.count },
                downloads: episodes.filter(\.downloaded).count
            )
        }
    }

    struct RecentlyDeletedEntry {
        var feedURL: String
        var episodes: [RecentlyDeletedEpisode]
        /// The last stamp once the unfollow had written; nil in an entry made before.
        var through: SyncStamp?
        var notifies: Bool
        var autoDownload: Int?
    }

    func recentlyDeletedEntry(_ id: Int64) throws -> RecentlyDeletedEntry? {
        try syncRows("""
        SELECT feed_url, episodes, through_hlc, COALESCE(through_device, 0), notifies, auto_download FROM recently_deleted WHERE id = ?;
        """, [.int(id)]) { statement in
            RecentlyDeletedEntry(
                feedURL: string(from: statement, column: 0),
                episodes: Self.decodeRecentlyDeleted(string(from: statement, column: 1)),
                through: sqlite3_column_type(statement, 2) == SQLITE_NULL
                    ? nil : SyncStamp(hlc: sqlite3_column_int64(statement, 2), device: sqlite3_column_int64(statement, 3)),
                notifies: sqlite3_column_int(statement, 4) != 0,
                autoDownload: sqlite3_column_type(statement, 5) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(statement, 5))
            )
        }.first
    }

    /// The show's title in an entry; nil where there is no such entry.
    func recentlyDeletedShowTitle(_ id: Int64) throws -> String? {
        try syncRows("SELECT show_title FROM recently_deleted WHERE id = ?;", [.int(id)]) { string(from: $0, column: 0) }.first
    }

    nonisolated static func decodeRecentlyDeleted(_ json: String) -> [RecentlyDeletedEpisode] {
        (try? JSONDecoder().decode([RecentlyDeletedEpisode].self, from: Data(json.utf8))) ?? []
    }

    /// Whether `record`'s `field` was written after `through` (an entry's last stamp): its
    /// stamp beats it, as a merge would judge, so something written since the delete, which a
    /// restore leaves. Never, for an entry with no stamp.
    func syncFieldWrittenSince(_ record: SyncRecordKey, _ field: String, through: SyncStamp?) throws -> Bool {
        guard let through, let held = try syncField(record, field) else { return false }
        return held.stamp > through
    }

    // MARK: Emptying it

    /// Lets an entry go for good. Nothing else changes: what it held is already removed.
    public func deleteRecentlyDeleted(id: Int64) throws {
        try syncRun("DELETE FROM recently_deleted WHERE id = ?;", [.int(id)])
    }

    public func deleteAllRecentlyDeleted() throws {
        try syncRun("DELETE FROM recently_deleted;")
        try syncRun("DELETE FROM recently_deleted_lists;")
        try syncRun("DELETE FROM recently_deleted_bookmarks;")
    }

    /// Lets go of entries older than `recentlyDeletedKeptFor`. At launch.
    func purgeRecentlyDeleted(now: Date = Date()) throws {
        let cutoff = SyncBind.double(now.timeIntervalSince1970 - Self.recentlyDeletedKeptFor)
        try syncRun("DELETE FROM recently_deleted WHERE deleted_at < ?;", [cutoff])
        try syncRun("DELETE FROM recently_deleted_lists WHERE deleted_at < ?;", [cutoff])
        try syncRun("DELETE FROM recently_deleted_bookmarks WHERE deleted_at < ?;", [cutoff])
    }

    // MARK: Putting it back

    /// Puts back what the entry holds and lets the entry go. Each episode's row is made again
    /// from its snapshot where it was let go; its saved mark, bookmarks and hand-added list
    /// entries are written again, but only where nothing has written them since the unfollow
    /// (a bookmark edited elsewhere keeps its later note; a save taken off since stays off). A
    /// list deleted since is passed over, and a list's entries go in at its end, in the order
    /// the reader had them. Place and finish are never written: following again brings them
    /// back. Downloads are handed back to be downloaded again, and the show's notices and
    /// automatic-download rule come back on this device, at once where it is followed and
    /// otherwise when it next is.
    @discardableResult
    public func restoreRecentlyDeleted(id: Int64) throws -> RecentlyDeletedRestore {
        guard let entry = try recentlyDeletedEntry(id) else { return RecentlyDeletedRestore() }
        let feedKey = FeedIdentity.key(for: entry.feedURL)
        return try inTransaction {
            var restore = RecentlyDeletedRestore()
            var lists: [Int64: [(episodeID: Int64, position: Int?, shown: Bool)]] = [:]
            var saved: [Int64] = []
            for episode in entry.episodes {
                let record = SyncRecordKey.episode(feedKey: feedKey, guid: episode.guid)
                let element = Self.syncListElement(feedKey: feedKey, guid: episode.guid)
                if try syncLibraryEpisodeID(element: element) == nil, let snap = episode.snap,
                   let value = try? SyncValue.parse(snap) {
                    let ref = SyncFieldRef(record, SyncListField.snapshot)
                    if try syncField(ref.record, ref.field) == nil { _ = try writeSyncFields([(ref, .value(value))]) }
                }
                guard let episodeID = try episodeRowID(element: element, makingFromSnapshot: true) else {
                    restore.missing += 1
                    continue
                }
                if episode.saved, try !syncFieldWrittenSince(record, SyncEpisodeField.saved, through: entry.through) {
                    saved.append(episodeID)
                }
                let live = Set(try syncEpisodeBookmarks(feedKey: feedKey, guid: episode.guid).map(\.id))
                var putBack = false
                for bookmark in episode.bookmarks {
                    // An entry from before its clock was kept goes by what reads: a bookmark there is left.
                    guard try !syncFieldWrittenSince(record, SyncBookmarkField.prefix + bookmark.id, through: entry.through),
                          entry.through != nil || !live.contains(bookmark.id) else { continue }
                    try restoreEpisodeBookmark(EpisodeBookmark(id: bookmark.id, episodeID: episodeID, time: bookmark.time,
                                                               note: bookmark.note, end: bookmark.end))
                    putBack = true
                }
                if putBack { restore.bookmarkedEpisodeIDs.append(episodeID) }
                for membership in episode.lists {
                    guard try !syncFieldWrittenSince(.list(syncID: membership.list), SyncListField.member + element, through: entry.through),
                          let listID = try syncRows("SELECT id FROM episode_lists WHERE sync_id = ? LIMIT 1;",
                                                    [.text(membership.list)], row: { sqlite3_column_int64($0, 0) }).first
                    else { continue }
                    lists[listID, default: []].append((episodeID, membership.position, membership.shown))
                }
                if episode.downloaded { restore.episodesToDownload.append(episodeID) }
            }
            for episodeID in saved { try setEpisodeSaved(episodeID: episodeID, isSaved: true) }
            for (listID, members) in lists.sorted(by: { $0.key < $1.key }) {
                // In the reader's order; an entry from before positions were kept, as it stands.
                let ordered = members.enumerated().sorted {
                    ($0.element.position ?? Int.max, $0.offset) < ($1.element.position ?? Int.max, $1.offset)
                }.map(\.element)
                try addEpisodesToList(listID: listID, episodeIDs: ordered.map(\.episodeID),
                                      showingAnyway: Set(ordered.filter(\.shown).map(\.episodeID)))
                restore.listIDs.append(listID)
            }
            try restoreShowSettings(feedKey: feedKey, notifies: entry.notifies, autoDownload: entry.autoDownload)
            // A row drawn again that nothing holds yet (one to download again, or one whose only
            // list was deleted since) is made now, so the launch's prune passes over it for a
            // day: long enough for its download to start and hold it.
            try deleteRecentlyDeleted(id: id)
            return restore
        }
    }

    /// A restored show's notices and automatic-download rule: set now where the show is
    /// followed here, and otherwise kept until it is (`takeShowSettingsOnFollow`). Neither on,
    /// nothing changes.
    private func restoreShowSettings(feedKey: String, notifies: Bool, autoDownload: Int?) throws {
        guard notifies || (autoDownload ?? 0) > 0 else { return }
        try PodcastDatabase.fillMissingFeedKeys(on: db)
        if let showID = try syncRows("SELECT id FROM shows WHERE feed_key = ? AND is_subscribed = 1 LIMIT 1;",
                                     [.text(feedKey)], row: { sqlite3_column_int64($0, 0) }).first {
            try applyShowSettings(showID: showID, notifies: notifies, autoDownload: autoDownload)
        } else {
            try syncRun("INSERT OR REPLACE INTO show_settings_on_follow (feed_key, notifies, auto_download) VALUES (?, ?, ?);",
                        [.text(feedKey), .int(notifies ? 1 : 0), .int(autoDownload.map(Int64.init))])
        }
    }

    private func applyShowSettings(showID: Int64, notifies: Bool, autoDownload: Int?) throws {
        if notifies { try setNotifiesOfNewEpisodes(true, showID: showID) }
        if let autoDownload, autoDownload > 0 { try setAutoDownloadAmount(autoDownload, for: .show(showID)) }
    }

    /// The settings a restore left waiting for the show, set as it is followed here.
    func takeShowSettingsOnFollow(showID: Int64) throws {
        guard let feedKey = try syncRows("SELECT feed_url FROM shows WHERE id = ?;", [.int(showID)],
                                         row: { FeedIdentity.key(for: string(from: $0, column: 0)) }).first,
              let waiting = try syncRows("SELECT notifies, auto_download FROM show_settings_on_follow WHERE feed_key = ?;",
                                         [.text(feedKey)], row: { statement in
                                             (notifies: sqlite3_column_int(statement, 0) != 0,
                                              amount: sqlite3_column_type(statement, 1) == SQLITE_NULL
                                                  ? nil : Int(sqlite3_column_int64(statement, 1)))
                                         }).first
        else { return }
        try applyShowSettings(showID: showID, notifies: waiting.notifies, autoDownload: waiting.amount)
        try syncRun("DELETE FROM show_settings_on_follow WHERE feed_key = ?;", [.text(feedKey)])
    }
}
