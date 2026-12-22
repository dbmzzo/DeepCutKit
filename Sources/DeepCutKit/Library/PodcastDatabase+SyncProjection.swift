// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// What a change to an episode's facts asks for, as the app writes it: each field set is
/// written by its own sync operation (only where it differs from what the fields read), so
/// one reader action may be several of the model's operations, each under its own stamp.
struct SyncEpisodeChange: Sendable, Hashable {
    var played: Bool?
    var position: Double?
    /// The total the episode reads (every device's count summed): this device's own count is
    /// set to whatever makes it so, never below 0.
    var playCount: Int64?
    var save: Bool?
    var hidden: Bool?
    /// One more play on this device's own count, at `position` (or 0): the model's `play`.
    /// It is heard now too.
    var recordsPlay: Bool
    /// When the episode was last heard: now (the player's saves, with the place), a given
    /// time (an Undo, a backup), or cleared (Clear Progress).
    var lastPlayed: LastPlayed?

    enum LastPlayed: Sendable, Hashable {
        case now
        case at(Date)
        case cleared
    }

    init(played: Bool? = nil, position: Double? = nil, playCount: Int64? = nil,
                save: Bool? = nil, hidden: Bool? = nil, recordsPlay: Bool = false,
                lastPlayed: LastPlayed? = nil) {
        self.played = played
        self.position = position
        self.playCount = playCount
        self.save = save
        self.hidden = hidden
        self.recordsPlay = recordsPlay
        self.lastPlayed = lastPlayed
    }
}

/// Sync (`Docs/SyncModel.md`): the episode facts live. `sync_fields`
/// is where they are kept; the library's own tables are their projections, written only by
/// `projectSyncRecords`, so every query the app has reads what it read before.
///
/// | Field | Projected into |
/// |---|---|
/// | `played`, `pos`, the summed `pc.*` | `listen_states.is_played`, `position_seconds`, `play_count` |
/// | `saved` | `episodes.is_saved` |
/// | `hidden` | a `hidden_episodes` row |
/// | `bookmark.<id>` | an `episode_bookmarks` row |
///
/// `played`, `pos` and `hidden` are read under the show's cut; `saved`, the bookmarks and `lp`
/// (when it was last heard: `last_played_at`) outlive a follow, as play counts do. One
/// row whether or not the show is followed; an episode with something kept and no row here
/// (its show not here) gets one from its record's `snap`. What is the device's own and not
/// synced stays written where it was: `hidden_at`.
///
/// The write guard: in debug and test builds a trigger on each projected column aborts a
/// write made outside a projection (`sync_v4_control.projecting`), so a write site that
/// doesn't go through an operation fails loudly. Deleting a row is not guarded: an episode's
/// rows go with it by cascade, and a row gone reads as nothing set.
extension PodcastDatabase {
    // MARK: Schema

    /// The feed keys, the stage's one-time seeding and the guard. After `installSyncFieldSchema`.
    nonisolated static func installSyncProjection(on db: OpaquePointer) throws {
        try addColumnIfMissing(table: "shows", column: "feed_key",
                               alterSQL: "ALTER TABLE shows ADD COLUMN feed_key TEXT;", on: db)
        // The retired audition table, in a library not yet carried over (`migrateKeptEpisodesToRows`).
        if try staticTableExists("preview_progress", on: db) {
            try addColumnIfMissing(table: "preview_progress", column: "feed_key",
                                   alterSQL: "ALTER TABLE preview_progress ADD COLUMN feed_key TEXT;", on: db)
        }
        try execute(sql: "CREATE INDEX IF NOT EXISTS idx_shows_feed_key ON shows(feed_key);", on: db)
        try fillMissingFeedKeys(on: db)
        try installBookmarksSchema(on: db)
        try seedSyncFieldsFromLibrary(on: db)
        for name in guardTriggerNames {
            try execute(sql: "DROP TRIGGER IF EXISTS \(name);", on: db)
        }
        #if DEBUG
        for sql in guardTriggers { try execute(sql: sql, on: db) }
        #endif
    }

    private nonisolated static let projectingSQL =
        "COALESCE((SELECT value FROM \(PodcastDatabase.syncStateTable) WHERE key = 'projecting'), 0) = 1"

    private nonisolated static let guardTriggerNames = [
        "\(PodcastDatabase.syncGuardPrefix)states_insert", "\(PodcastDatabase.syncGuardPrefix)states_update",
        "\(PodcastDatabase.syncGuardPrefix)saved_insert", "\(PodcastDatabase.syncGuardPrefix)saved_update",
        "\(PodcastDatabase.syncGuardPrefix)hidden_insert",
        "\(PodcastDatabase.syncGuardPrefix)preview_insert", "\(PodcastDatabase.syncGuardPrefix)preview_update",
        "\(PodcastDatabase.syncGuardPrefix)bookmarks_insert", "\(PodcastDatabase.syncGuardPrefix)bookmarks_update"
    ]

    private nonisolated static var guardTriggers: [String] {
        func abort(_ what: String) -> String {
            "BEGIN SELECT RAISE(ABORT, 'sync: \(what) written outside a projection'); END;"
        }
        return [
            """
            CREATE TRIGGER \(PodcastDatabase.syncGuardPrefix)states_insert BEFORE INSERT ON listen_states
            WHEN NOT \(projectingSQL) AND (NEW.is_played != 0 OR NEW.position_seconds != 0 OR NEW.play_count != 0
                OR NEW.last_played_at IS NOT NULL)
            \(abort("listen_states"))
            """,
            """
            CREATE TRIGGER \(PodcastDatabase.syncGuardPrefix)states_update BEFORE UPDATE OF is_played, position_seconds, play_count, last_played_at ON listen_states
            WHEN NOT \(projectingSQL) AND (NEW.is_played IS NOT OLD.is_played
                OR NEW.position_seconds IS NOT OLD.position_seconds OR NEW.play_count IS NOT OLD.play_count
                OR NEW.last_played_at IS NOT OLD.last_played_at)
            \(abort("listen_states"))
            """,
            """
            CREATE TRIGGER \(PodcastDatabase.syncGuardPrefix)saved_insert BEFORE INSERT ON episodes
            WHEN NOT \(projectingSQL) AND COALESCE(NEW.is_saved, 0) != 0
            \(abort("episodes.is_saved"))
            """,
            """
            CREATE TRIGGER \(PodcastDatabase.syncGuardPrefix)saved_update BEFORE UPDATE OF is_saved ON episodes
            WHEN NOT \(projectingSQL) AND NEW.is_saved IS NOT OLD.is_saved
            \(abort("episodes.is_saved"))
            """,
            """
            CREATE TRIGGER \(PodcastDatabase.syncGuardPrefix)hidden_insert BEFORE INSERT ON hidden_episodes
            WHEN NOT \(projectingSQL)
            \(abort("hidden_episodes"))
            """,
            """
            CREATE TRIGGER \(PodcastDatabase.syncGuardPrefix)bookmarks_insert BEFORE INSERT ON episode_bookmarks
            WHEN NOT \(projectingSQL)
            \(abort("episode_bookmarks"))
            """,
            """
            CREATE TRIGGER \(PodcastDatabase.syncGuardPrefix)bookmarks_update BEFORE UPDATE ON episode_bookmarks
            WHEN NOT \(projectingSQL)
            \(abort("episode_bookmarks"))
            """
        ]
    }

    private nonisolated static func staticRows<Row>(_ sql: String, on db: OpaquePointer,
                                                     _ row: (OpaquePointer?) -> Row) throws -> [Row] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw PodcastDatabaseError.sqlite(message: String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        var rows: [Row] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: rows.append(row(statement))
            case SQLITE_DONE: return rows
            default: throw PodcastDatabaseError.sqlite(message: String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    private nonisolated static func staticText(_ statement: OpaquePointer?, _ column: Int32) -> String {
        sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
    }

    private nonisolated static func staticRun(_ sql: String, on db: OpaquePointer, _ texts: [String?], ints: [Int64] = []) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw PodcastDatabaseError.sqlite(message: String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        var index: Int32 = 1
        for text in texts {
            if let text { sqlite3_bind_text(statement, index, text, -1, SQLITE_TRANSIENT) } else { sqlite3_bind_null(statement, index) }
            index += 1
        }
        for value in ints {
            sqlite3_bind_int64(statement, index, value)
            index += 1
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw PodcastDatabaseError.sqlite(message: String(cString: sqlite3_errmsg(db)))
        }
    }

    nonisolated static func staticTableExists(_ name: String, on db: OpaquePointer) throws -> Bool {
        // Only ever one of this file's own names.
        try !staticRows("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = '\(name)';", on: db) { _ in true }.isEmpty
    }

    /// Fills `feed_key` (`FeedIdentity.key`) on the shows and audition rows that lack it: a row
    /// written by any of their insert sites, which don't know the column, gets it at the next
    /// projection (or launch).
    nonisolated static func fillMissingFeedKeys(on db: OpaquePointer) throws {
        for table in ["shows", "preview_progress"] where try staticTableExists(table, on: db) {
            let rows = try staticRows("SELECT rowid, feed_url FROM \(table) WHERE feed_key IS NULL;", on: db) {
                (sqlite3_column_int64($0, 0), staticText($0, 1))
            }
            for (rowid, url) in rows {
                try staticRun("UPDATE \(table) SET feed_key = ? WHERE rowid = ?;", on: db,
                              [FeedIdentity.key(for: url)], ints: [rowid])
            }
        }
    }

    /// A library whose episode facts aren't fields yet (a new one, or one older than its sync)
    /// keeps what it had: once, each fact its tables hold that no field does is written as a
    /// field at stamp (1, 0), which any real write beats (and a cut of 0 doesn't hide), and
    /// sent with the rest. Its shows are followed. A count goes to `pc.legacy`, under device
    /// 0, which every device seeds at the same stamp; where they differ, the greater canonical text
    /// wins, so "9" beats "10" (a stored field name).
    nonisolated static func seedSyncFieldsFromLibrary(on db: OpaquePointer) throws {
        let seeded = try staticRows("SELECT value FROM \(PodcastDatabase.syncStateTable) WHERE key = 'seeded';", on: db) {
            sqlite3_column_int64($0, 0)
        }
        guard seeded.isEmpty else { return }
        func put(_ record: SyncRecordKey, _ field: String, _ value: SyncValue) throws {
            try staticRun("INSERT OR IGNORE INTO sync_fields (record, field, value, hlc, device, sent) VALUES (?, ?, ?, 1, 0, 0);",
                          on: db, [record.storageKey, field, value.canonical])
        }
        for key in try staticRows("SELECT DISTINCT feed_key FROM shows WHERE feed_key IS NOT NULL AND is_subscribed = 1;", on: db, { staticText($0, 0) }) {
            try put(.show(feedKey: key), PodcastDatabase.SyncShowField.followed, .bool(true))
        }
        let states = try staticRows("""
        SELECT s.feed_key, e.guid, ls.is_played, ls.position_seconds, ls.play_count
        FROM listen_states ls JOIN episodes e ON e.id = ls.episode_id JOIN shows s ON s.id = e.show_id
        WHERE s.feed_key IS NOT NULL;
        """, on: db) {
            (staticText($0, 0), staticText($0, 1), sqlite3_column_int($0, 2) != 0,
             sqlite3_column_double($0, 3), sqlite3_column_int64($0, 4))
        }
        for (feed, guid, played, position, count) in states {
            let record = SyncRecordKey.episode(feedKey: feed, guid: guid)
            if played { try put(record, PodcastDatabase.SyncEpisodeField.played, .bool(true)) }
            if position != 0 { try put(record, PodcastDatabase.SyncEpisodeField.position, .number(position)) }
            if count != 0 { try put(record, PodcastDatabase.SyncEpisodeField.playCountPrefix + "legacy", .int(count)) }
        }
        let marks: [(String, String)] = [
            ("SELECT s.feed_key, e.guid FROM episodes e JOIN shows s ON s.id = e.show_id WHERE e.is_saved = 1 AND s.feed_key IS NOT NULL;",
             PodcastDatabase.SyncEpisodeField.saved),
            ("SELECT s.feed_key, e.guid FROM hidden_episodes h JOIN episodes e ON e.id = h.episode_id JOIN shows s ON s.id = e.show_id WHERE s.feed_key IS NOT NULL;",
             PodcastDatabase.SyncEpisodeField.hidden)
        ]
        for (sql, field) in marks {
            for (feed, guid) in try staticRows(sql, on: db, { (staticText($0, 0), staticText($0, 1)) }) {
                try put(.episode(feedKey: feed, guid: guid), field, .bool(true))
            }
        }
        let previews = try !staticTableExists("preview_progress", on: db) ? [] : staticRows("""
        SELECT feed_key, episode_guid, is_played, position_seconds, COALESCE(is_bookmarked, 0)
        FROM preview_progress WHERE feed_key IS NOT NULL;
        """, on: db) {
            (staticText($0, 0), staticText($0, 1), sqlite3_column_int($0, 2) != 0,
             sqlite3_column_double($0, 3), sqlite3_column_int($0, 4) != 0)
        }
        for (feed, guid, played, position, saved) in previews {
            let record = SyncRecordKey.episode(feedKey: feed, guid: guid)
            if played { try put(record, PodcastDatabase.SyncEpisodeField.played, .bool(true)) }
            if position != 0 { try put(record, PodcastDatabase.SyncEpisodeField.position, .number(position)) }
            if saved { try put(record, PodcastDatabase.SyncEpisodeField.saved, .bool(true)) }
        }
        try execute(sql: "INSERT OR REPLACE INTO \(PodcastDatabase.syncStateTable) (key, value) VALUES ('seeded', 1);", on: db)
    }

    // MARK: Projecting

    /// Runs `body` with the guard's flag set (nested calls keep it set until the outermost
    /// ends), in one transaction.
    func withSyncProjecting<T>(_ body: () throws -> T) throws -> T {
        try inTransaction {
            if syncProjectionDepth == 0 {
                try syncRun("INSERT INTO \(PodcastDatabase.syncStateTable) (key, value) VALUES ('projecting', 1) ON CONFLICT(key) DO UPDATE SET value = 1;")
            }
            syncProjectionDepth += 1
            defer { syncProjectionDepth -= 1 }
            let result = try body()
            if syncProjectionDepth == 1 {
                try syncRun("UPDATE \(PodcastDatabase.syncStateTable) SET value = 0 WHERE key = 'projecting';")
            }
            return result
        }
    }

    /// Writes what the fields of `records` read into the library's tables: an episode's record
    /// into its library row (if its show is here) and its audition row (if it has one); a
    /// show's into every episode of the feed this device has anything of.
    func projectSyncRecords(_ records: [SyncRecordKey]) throws {
        try PodcastDatabase.fillMissingFeedKeys(on: db)
        try withSyncProjecting {
            var episodes = Set<SyncRecordKey>()
            var upNext = false
            for record in records {
                switch record.kind {
                case "ep": if record.parts.count == 2 { episodes.insert(record) }
                case "show":
                    guard let feedKey = record.parts.first else { continue }
                    episodes.formUnion(try episodeRecordsOfFeed(feedKey))
                    // Its rows come or go: an entry is drawn from the library or its snapshot.
                    upNext = true
                case "upnext": upNext = true
                case "prefs": try projectSyncPrefs()
                default: break
                }
            }
            for record in episodes.sorted() {
                try projectEpisode(feedKey: record.parts[0], guid: record.parts[1])
                // Up Next hides a finished episode: its mark changing changes what Up Next shows.
                if !upNext, try syncUpNextNames(feedKey: record.parts[0], guid: record.parts[1]) { upNext = true }
            }
            if upNext {
                if syncBatchDepth > 0 { syncUpNextOwed = true } else { try projectSyncUpNext() }
            }
        }
    }

    /// The version of the episodes' read rules the library's tables were last projected
    /// under. Raised when a read rule changes what fields already held read as (an unfollow
    /// hides a place and finish rather than clearing them), so every episode is projected
    /// again once, at the next launch, rather than as each is next written.
    nonisolated static let syncEpisodeReadRules: Int64 = 1

    /// Projects every episode again where the library was last projected under older read
    /// rules. At launch.
    public func projectEpisodesUnderCurrentReadRules() throws {
        let done = try syncRows("SELECT value FROM \(Self.syncStateTable) WHERE key = 'episodeReadRules';") {
            sqlite3_column_int64($0, 0)
        }.first ?? 0
        guard done < Self.syncEpisodeReadRules else { return }
        try PodcastDatabase.fillMissingFeedKeys(on: db)
        let feeds = try syncRows("SELECT DISTINCT feed_key FROM shows WHERE feed_key IS NOT NULL ORDER BY feed_key;") {
            string(from: $0, column: 0)
        }
        try inTransaction {
            try projectSyncRecords(feeds.map { .show(feedKey: $0) })
            try syncRun("INSERT OR REPLACE INTO \(Self.syncStateTable) (key, value) VALUES ('episodeReadRules', ?);",
                        [.int(Self.syncEpisodeReadRules)])
        }
    }

    /// Many episode writes as one (Mark All, an Undo of it): each episode is projected as it
    /// is written, and Up Next once at the end, where any of them changed what it shows. Mark
    /// All on 4,000 episodes Up Next held re-read Up Next 8,000 times (80 s in a test).
    func withSyncEpisodeBatch<T>(_ body: () throws -> T) throws -> T {
        try withSyncProjecting {
            syncBatchDepth += 1
            let result: T
            do {
                defer { syncBatchDepth -= 1 }
                result = try body()
            }
            if syncBatchDepth == 0, syncUpNextOwed {
                syncUpNextOwed = false
                try projectSyncUpNext()
            }
            return result
        }
    }

    /// Every episode of a feed with a field or a row here.
    private func episodeRecordsOfFeed(_ feedKey: String) throws -> Set<SyncRecordKey> {
        let range = SyncRecordKey.episodeRange(feedKey: feedKey)
        var guids = Set(try syncRows("SELECT DISTINCT record FROM sync_fields WHERE record >= ? AND record < ?;",
                                     [.text(range.from), .text(range.to)]) {
            SyncRecordKey(storageKey: string(from: $0, column: 0))?.parts.last ?? ""
        })
        guids.formUnion(try syncRows("""
        SELECT e.guid FROM episodes e JOIN shows s ON s.id = e.show_id WHERE s.feed_key = ?;
        """, [.text(feedKey)]) { string(from: $0, column: 0) })
        return Set(guids.map { SyncRecordKey.episode(feedKey: feedKey, guid: $0) })
    }

    private func projectEpisode(feedKey: String, guid: String) throws {
        let facts = try syncEpisodeFacts(feedKey: feedKey, guid: guid)
        let position = facts.position ?? 0
        var ids = try syncRows("""
        SELECT e.id FROM episodes e JOIN shows s ON s.id = e.show_id WHERE s.feed_key = ? AND e.guid = ?;
        """, [.text(feedKey), .text(guid)]) { sqlite3_column_int64($0, 0) }
        // Something kept of an episode with no row here (its show isn't here): the row is made
        // from the episode's `snap`. A saved mark or a bookmark is kept for good; a place or a
        // finish for as long as an episode only started is (`startedEpisodeKeptFor`).
        if ids.isEmpty {
            let record = SyncRecordKey.episode(feedKey: feedKey, guid: guid)
            let stamped = max(try syncField(record, SyncEpisodeField.position)?.stamp.hlc ?? 0,
                              try syncField(record, SyncEpisodeField.played)?.stamp.hlc ?? 0)
            let heard = facts.lastPlayed ?? Double(stamped) / 1_000_000
            // Heard lately, whether or not a place is left of it: the same episodes a device
            // that has the row keeps it for (`pruneUnfollowedEpisodes`), so they agree.
            let started = (facts.lastPlayed != nil || position > 0 || facts.isPlayed)
                && heard > Date().timeIntervalSince1970 - Self.startedEpisodeKeptFor
            let marked = try facts.isSaved || !syncEpisodeBookmarks(feedKey: feedKey, guid: guid).isEmpty
            if marked || started,
               let id = try episodeRowID(element: Self.syncListElement(feedKey: feedKey, guid: guid),
                                         makingFromSnapshot: true, projectingFacts: false) {
                ids = [id]
            }
        }
        try writeEpisodeProjection(feedKey: feedKey, guid: guid, ids: ids, facts: facts)
    }

    /// Writes what an episode's fields read into its rows: where it stands, its saved mark, its
    /// hidden mark and its bookmarks. Also for a row just made from a snapshot, which a list or
    /// Up Next may make before anything projects the episode itself.
    func writeEpisodeProjection(feedKey: String, guid: String, ids: [Int64], facts given: SyncEpisodeFacts? = nil) throws {
        let facts = try given ?? syncEpisodeFacts(feedKey: feedKey, guid: guid)
        let position = facts.position ?? 0
        let count = Int64(Int32(clamping: max(facts.playCount, 0)))
        for id in ids {
            try syncRun("""
            UPDATE listen_states SET is_played = ?, position_seconds = ?, play_count = ?, last_played_at = ? WHERE episode_id = ?;
            """, [.int(facts.isPlayed ? 1 : 0), .double(position), .int(count), .double(facts.lastPlayed), .int(id)])
            if sqlite3_changes(db) == 0, facts.isPlayed || position != 0 || count != 0 || facts.lastPlayed != nil {
                try syncRun("INSERT INTO listen_states (episode_id, position_seconds, is_played, play_count, last_played_at) VALUES (?, ?, ?, ?, ?);",
                            [.int(id), .double(position), .int(facts.isPlayed ? 1 : 0), .int(count), .double(facts.lastPlayed)])
            }
            let save: Int64 = facts.isSaved ? 1 : 0
            try syncRun("UPDATE episodes SET is_saved = ? WHERE id = ? AND is_saved IS NOT ?;",
                        [.int(save), .int(id), .int(save)])
            if facts.isHidden {
                try syncRun("INSERT OR IGNORE INTO hidden_episodes (episode_id, hidden_at) VALUES (?, ?);",
                            [.int(id), .double(Date().timeIntervalSince1970)])
            } else {
                try syncRun("DELETE FROM hidden_episodes WHERE episode_id = ?;", [.int(id)])
            }
        }
        try projectEpisodeBookmarks(feedKey: feedKey, guid: guid, episodeIDs: ids)
    }

    // MARK: Writing an episode's facts

    /// The app's change to one episode's facts, as the model's operations (each skipped where
    /// the fields already read so), without projecting.
    func changeSyncEpisode(feedKey: String, guid: String, _ change: SyncEpisodeChange) throws {
        try inTransaction {
            var positionDone = false
            if change.recordsPlay {
                try syncRecordPlay(feedKey: feedKey, guid: guid, position: max(0, change.position ?? 0))
                positionDone = true
            }
            if let played = change.played {
                try syncMarkPlayed(feedKey: feedKey, guid: guid, played)
            }
            switch change.lastPlayed {
            case .now?:
                // Heard now, with the place in the same write (a play already wrote both).
                if !positionDone {
                    try syncHeard(feedKey: feedKey, guid: guid, position: change.position)
                    positionDone = true
                }
            case .at(let date)?:
                try syncSetLastPlayed(feedKey: feedKey, guid: guid, date.timeIntervalSince1970)
            case .cleared?:
                try syncSetLastPlayed(feedKey: feedKey, guid: guid, nil)
            case nil:
                break
            }
            if !positionDone, let position = change.position {
                let current = try syncEpisodeFacts(feedKey: feedKey, guid: guid).position ?? 0
                if current != position { try syncSetPosition(feedKey: feedKey, guid: guid, position) }
            }
            if let save = change.save {
                try syncSetSaved(feedKey: feedKey, guid: guid, save)
            }
            if let hidden = change.hidden {
                try syncSetHidden(feedKey: feedKey, guid: guid, hidden)
            }
            if let total = change.playCount {
                try syncSetPlayCountTotal(feedKey: feedKey, guid: guid, total)
            }
        }
    }

    /// The episode reads `total` plays: this device's own count is set so the sum is that,
    /// never below 0 (an Undo, Clear Progress, a backup's count).
    @discardableResult
    func syncSetPlayCountTotal(feedKey: String, guid: String, _ total: Int64) throws -> SyncStamp? {
        let record = SyncRecordKey.episode(feedKey: feedKey, guid: guid)
        let own = SyncEpisodeField.playCountPrefix + String(try syncDeviceID())
        let counts = try syncFields(of: record).filter { $0.key.hasPrefix(SyncEpisodeField.playCountPrefix) }
        let mine = counts[own]?.value.intValue ?? 0
        let others = counts.filter { $0.key != own }.values.reduce(Int64(0)) { $0 + ($1.value.intValue ?? 0) }
        let wanted = max(0, total - others)
        guard wanted != mine else { return nil }
        return try writeSyncFields([(SyncFieldRef(record, own), .value(.int(wanted)))],
                                   past: [SyncFieldRef(.show(feedKey: feedKey), SyncShowField.cut)])
    }

    /// The change, then its projection.
    func changeSyncEpisodeAndProject(feedKey: String, guid: String, _ change: SyncEpisodeChange) throws {
        try inTransaction {
            try changeSyncEpisode(feedKey: feedKey, guid: guid, change)
            try projectSyncRecords([.episode(feedKey: feedKey, guid: guid)])
        }
    }

    /// A library episode's record: its show's feed key and its GUID.
    func syncEpisodeKey(episodeID: Int64) throws -> (feedKey: String, guid: String)? {
        func read() throws -> (feedKey: String, guid: String)? {
            try syncRows("""
            SELECT s.feed_key, e.guid FROM episodes e JOIN shows s ON s.id = e.show_id
            WHERE e.id = ? AND s.feed_key IS NOT NULL;
            """, [.int(episodeID)]) { (string(from: $0, column: 0), string(from: $0, column: 1)) }.first
        }
        if let key = try read() { return key }
        try PodcastDatabase.fillMissingFeedKeys(on: db)
        return try read()
    }

    /// An episode's change, by its row, and projection; nothing for an episode that isn't here.
    func changeEpisodeFacts(episodeID: Int64, _ change: SyncEpisodeChange) throws {
        guard let key = try syncEpisodeKey(episodeID: episodeID) else { return }
        try inTransaction {
            try writeKeptSnapshotIfNeeded(feedKey: key.feedKey, guid: key.guid, marking: change.save == true)
            try changeSyncEpisodeAndProject(feedKey: key.feedKey, guid: key.guid, change)
        }
    }

    /// An episode's `snap` (what it is drawn and played from), written once, before a fact that
    /// has to be drawable where its show isn't: a mark that outlives a follow (a
    /// save, a bookmark: `marking`), and any fact of an episode whose show isn't followed.
    /// Without it a device that has no row of the episode would hold the fact and show nothing.
    func writeKeptSnapshotIfNeeded(feedKey: String, guid: String, marking: Bool) throws {
        let ref = SyncFieldRef(.episode(feedKey: feedKey, guid: guid), SyncListField.snapshot)
        guard try syncField(ref.record, ref.field) == nil else { return }
        if !marking {
            let followed = try !syncRows("SELECT 1 FROM shows WHERE feed_key = ? AND is_subscribed = 1 LIMIT 1;",
                                           [.text(feedKey)]) { _ in true }.isEmpty
            if followed { return }
        }
        guard let snap = try librarySyncSnapshot(element: Self.syncListElement(feedKey: feedKey, guid: guid)) else { return }
        _ = try writeSyncFields([(ref, .value(snap))])
    }

    /// An episode's GUID changed under it (a feed's legacy or alternate GUID adopted): its
    /// fields are carried onto the new GUID's record, so the row keeps what it showed. Before
    /// the row's GUID changes. Each field keeps its own stamp (`copySyncFields`): every
    /// device's play count stays that device's, when it was last heard and a bookmark's end go
    /// with it, and two devices that both see the change write the same fields, so nothing is
    /// summed twice. A field the new record already holds is joined as any merge joins it,
    /// the greater stamp standing: a device that heard of another's carry before its own
    /// still carries what it did under the old GUID since. Its `snap` isn't copied: it names
    /// the old GUID.
    func carrySyncEpisodeFacts(feedKey: String, from oldGUID: String, to newGUID: String) throws {
        let target = SyncRecordKey.episode(feedKey: feedKey, guid: newGUID)
        guard oldGUID != newGUID else { return }
        try copySyncFields(of: .episode(feedKey: feedKey, guid: oldGUID), to: target,
                           excluding: [SyncListField.snapshot], keepingLater: true)
    }

    /// The every-launch listen-state repairs, as operations: a place left at an episode's end
    /// without its finish (an older build's save), and one left within 5% of the end (a quit
    /// before the hand-off) are finished, the second counted as a play. They were SQL run as
    /// the library opened; a projected column can't be written so now.
    public func repairListenStatesAtLaunch() throws {
        try inTransaction {
            let stuck = try syncRows("""
            SELECT ls.episode_id, ls.play_count FROM listen_states ls JOIN episodes e ON e.id = ls.episode_id
            WHERE ls.is_played = 0 AND e.duration IS NOT NULL AND e.duration > 2
              AND ls.position_seconds >= e.duration - 2;
            """) { (sqlite3_column_int64($0, 0), sqlite3_column_int64($0, 1)) }
            for (id, count) in stuck {
                try changeEpisodeFacts(episodeID: id, SyncEpisodeChange(played: true, position: 0, playCount: max(count, 1)))
            }
            let nearEnd = try syncRows("""
            SELECT ls.episode_id FROM listen_states ls JOIN episodes e ON e.id = ls.episode_id
            WHERE COALESCE(ls.is_played, 0) = 0 AND ls.position_seconds > 0
              AND e.duration IS NOT NULL AND e.duration > 0
              AND (e.duration - ls.position_seconds) <= 0.05 * e.duration;
            """) { sqlite3_column_int64($0, 0) }
            for id in nearEnd {
                try changeEpisodeFacts(episodeID: id, SyncEpisodeChange(played: true, position: 0, recordsPlay: true))
            }
        }
    }

    // MARK: The projection check

    /// Where the library's tables differ from what the fields read: every episode's row
    /// (a missing `listen_states` row reads as nothing set). Empty when
    /// the projections are exactly the fields. For tests, after any step.
    func syncProjectionMismatches() throws -> [String] {
        try PodcastDatabase.fillMissingFeedKeys(on: db)
        var out: [String] = []
        let library = try syncRows("""
        SELECT e.id, s.feed_key, e.guid, COALESCE(ls.is_played, 0), COALESCE(ls.position_seconds, 0),
               COALESCE(ls.play_count, 0), COALESCE(e.is_saved, 0),
               EXISTS (SELECT 1 FROM hidden_episodes h WHERE h.episode_id = e.id), ls.last_played_at
        FROM episodes e JOIN shows s ON s.id = e.show_id LEFT JOIN listen_states ls ON ls.episode_id = e.id;
        """) { statement in
            (sqlite3_column_int64(statement, 0), string(from: statement, column: 1), string(from: statement, column: 2),
             SyncEpisodeFacts(isPlayed: sqlite3_column_int(statement, 3) != 0,
                              position: sqlite3_column_double(statement, 4),
                              isSaved: sqlite3_column_int(statement, 6) != 0,
                              isHidden: sqlite3_column_int(statement, 7) != 0,
                              playCount: sqlite3_column_int64(statement, 5),
                              lastPlayed: sqlite3_column_type(statement, 8) == SQLITE_NULL ? nil : sqlite3_column_double(statement, 8)))
        }
        for (id, feed, guid, table) in library {
            var read = try syncEpisodeFacts(feedKey: feed, guid: guid)
            read.position = read.position ?? 0
            read.playCount = Int64(Int32(clamping: max(read.playCount, 0)))
            if read != table { out.append("episode \(id) (\(feed) \(guid)): tables \(table), fields \(read)") }
        }
        return out + (try syncBookmarkMismatches())
    }
}
