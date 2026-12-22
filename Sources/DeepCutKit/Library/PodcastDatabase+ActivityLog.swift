// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// The activity log (Settings → Activity): what the app did, kept on this device only. Not
/// synced and not in backups; `event_log` has no trigger and no foreign keys, so an entry
/// outlives the show or episode it was about.
extension PodcastDatabase {
    /// The log keeps this many entries, and none older than `activityLogMaxAge`.
    public static let activityLogLimit = 2_000
    static let activityLogMaxAge: TimeInterval = 30 * 86_400
    /// The same thing happening again within this long moves its entry to now rather than
    /// adding another: a feed that fails every refresh is one line, not one per refresh. A
    /// different event about the same thing logged since breaks it, so a follow after an
    /// unfollow is a line of its own, after the unfollow. The same thing is the same name where
    /// there is one (an unfollow is logged by name alone, its show's row being gone), else the
    /// same show and episode.
    static let activityRepeatWindow: TimeInterval = 60 * 60

    /// Notes an event. `subject` is the name to show with it; left nil, it's the episode's
    /// title, else the show's.
    func recordActivity(
        _ event: ActivityEvent,
        showID: Int64? = nil,
        episodeID: Int64? = nil,
        subject: String? = nil,
        at date: Date = Date()
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let payload = String(decoding: try encoder.encode(event), as: UTF8.self)
        let subject = try subject ?? activitySubject(showID: showID, episodeID: episodeID)

        try inTransaction {
            var repeated: OpaquePointer?
            try prepare(sql: """
            UPDATE event_log SET occurred_at = ?1
            WHERE id = (
                SELECT c.id FROM event_log c
                WHERE c.payload = ?2 AND c.subject IS ?3 AND c.show_id IS ?4 AND c.episode_id IS ?5
                  AND c.occurred_at > ?6 AND c.occurred_at <= ?1
                  AND NOT EXISTS (
                      SELECT 1 FROM event_log o
                      WHERE o.payload <> ?2
                        AND ((?3 IS NOT NULL AND o.subject = ?3)
                             OR (?3 IS NULL AND (?4 IS NOT NULL OR ?5 IS NOT NULL)
                                 AND o.show_id IS ?4 AND o.episode_id IS ?5))
                        AND (o.occurred_at > c.occurred_at OR (o.occurred_at = c.occurred_at AND o.id > c.id))
                  )
                ORDER BY c.occurred_at DESC, c.id DESC LIMIT 1
            );
            """, into: &repeated)
            defer { sqlite3_finalize(repeated) }
            sqlite3_bind_double(repeated, 1, date.timeIntervalSince1970)
            bind(text: payload, to: repeated, at: 2)
            bind(text: subject, to: repeated, at: 3)
            bind(id: showID, to: repeated, at: 4)
            bind(id: episodeID, to: repeated, at: 5)
            sqlite3_bind_double(repeated, 6, date.timeIntervalSince1970 - Self.activityRepeatWindow)
            try stepDone(repeated)
            guard sqlite3_changes(db) == 0 else { return }

            var insert: OpaquePointer?
            try prepare(sql: """
            INSERT INTO event_log (occurred_at, is_problem, payload, subject, show_id, episode_id)
            VALUES (?, ?, ?, ?, ?, ?);
            """, into: &insert)
            defer { sqlite3_finalize(insert) }
            sqlite3_bind_double(insert, 1, date.timeIntervalSince1970)
            sqlite3_bind_int(insert, 2, event.isProblem ? 1 : 0)
            bind(text: payload, to: insert, at: 3)
            bind(text: subject, to: insert, at: 4)
            bind(id: showID, to: insert, at: 5)
            bind(id: episodeID, to: insert, at: 6)
            try stepDone(insert)
        }
    }

    /// The log, newest first. An entry written by a newer build, of a kind this one doesn't
    /// know, is left out.
    public func loadActivity(limit: Int = PodcastDatabase.activityLogLimit) throws -> [ActivityEntry] {
        var statement: OpaquePointer?
        try prepare(sql: """
        SELECT l.id, l.occurred_at, l.payload, l.subject, s.id, e.id
        FROM event_log l
        LEFT JOIN shows s ON s.id = l.show_id
        LEFT JOIN episodes e ON e.id = l.episode_id
        ORDER BY l.occurred_at DESC, l.id DESC
        LIMIT ?;
        """, into: &statement)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(limit))

        let decoder = JSONDecoder()
        var entries: [ActivityEntry] = []
        while try nextRow(statement) {
            let payload = Data(string(from: statement, column: 2).utf8)
            guard let event = try? decoder.decode(ActivityEvent.self, from: payload) else { continue }
            entries.append(
                ActivityEntry(
                    id: sqlite3_column_int64(statement, 0),
                    date: date(from: statement, column: 1),
                    event: event,
                    subject: optionalString(from: statement, column: 3),
                    showID: optionalID(from: statement, column: 4),
                    episodeID: optionalID(from: statement, column: 5)
                )
            )
        }
        return entries
    }

    /// The followed shows' feeds known to be failing before a refresh: by the library's mark
    /// (a failure of the feed's own), or by a failure Activity logged since the feed last
    /// answered, which is how a host that can't be found is remembered past a launch. Read
    /// before the refresh: a failure logged again within the hour moves its entry to now.
    public func feedsKnownToBeFailing() throws -> Set<String> {
        var statement: OpaquePointer?
        try prepare(sql: """
        SELECT s.feed_url FROM shows s
        WHERE s.is_subscribed = 1 AND (
            s.feed_failed_since IS NOT NULL
            OR EXISTS (
                SELECT 1 FROM event_log l
                WHERE l.show_id = s.id AND l.payload LIKE '{"feedFailed":%'
                  AND (s.last_refreshed_at IS NULL OR l.occurred_at > s.last_refreshed_at)
            )
        );
        """, into: &statement)
        defer { sqlite3_finalize(statement) }
        var feeds: Set<String> = []
        while try nextRow(statement) {
            feeds.insert(string(from: statement, column: 0))
        }
        return feeds
    }

    public func clearActivity() throws {
        try execute("DELETE FROM event_log;")
    }

    /// Drops what's past the age and the count the log keeps. Run at launch, not per write.
    public func pruneActivity(now: Date = Date()) throws {
        try inTransaction {
            var byAge: OpaquePointer?
            try prepare(sql: "DELETE FROM event_log WHERE occurred_at < ?;", into: &byAge)
            defer { sqlite3_finalize(byAge) }
            sqlite3_bind_double(byAge, 1, now.timeIntervalSince1970 - Self.activityLogMaxAge)
            try stepDone(byAge)

            var byCount: OpaquePointer?
            try prepare(sql: """
            DELETE FROM event_log WHERE id NOT IN (
                SELECT id FROM event_log ORDER BY occurred_at DESC, id DESC LIMIT ?
            );
            """, into: &byCount)
            defer { sqlite3_finalize(byCount) }
            sqlite3_bind_int64(byCount, 1, Int64(Self.activityLogLimit))
            try stepDone(byCount)
        }
    }

    /// The newest episode row's id: episodes added after it are what a refresh brought.
    func latestEpisodeRowID() throws -> Int64 {
        var statement: OpaquePointer?
        try prepare(sql: "SELECT COALESCE(MAX(id), 0) FROM episodes;", into: &statement)
        defer { sqlite3_finalize(statement) }
        return try nextRow(statement) ? sqlite3_column_int64(statement, 0) : 0
    }

    public func episodeCount(afterRowID rowID: Int64) throws -> Int {
        var statement: OpaquePointer?
        try prepare(sql: "SELECT COUNT(*) FROM episodes WHERE id > ?;", into: &statement)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, rowID)
        return try nextRow(statement) ? Int(sqlite3_column_int64(statement, 0)) : 0
    }

    private func activitySubject(showID: Int64?, episodeID: Int64?) throws -> String? {
        let sql: String
        let id: Int64
        if let episodeID {
            sql = "SELECT title FROM episodes WHERE id = ?;"
            id = episodeID
        } else if let showID {
            sql = "SELECT title FROM shows WHERE id = ?;"
            id = showID
        } else {
            return nil
        }
        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, id)
        return try nextRow(statement) ? optionalString(from: statement, column: 0) : nil
    }

    private func bind(id: Int64?, to statement: OpaquePointer?, at index: Int32) {
        if let id {
            sqlite3_bind_int64(statement, index, id)
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    private func optionalID(from statement: OpaquePointer?, column: Int32) -> Int64? {
        sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, column)
    }
}
