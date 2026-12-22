// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// Reads for the Listening screen: sessions across the whole library rather than one episode's.
/// Sessions kept from unfollowed shows (`listen_sessions_kept`) count too. They have no
/// episode or show row, so each gets a negative id of its own, the same in every query here:
/// the lowest kept row of its episode, or of its feed. A show that isn't followed but has
/// a row (for the episodes kept of it) is named by a negative id too (`unfollowedShowID`):
/// to the Listening screen a negative show id is a show with no page of the library's.
extension PodcastDatabase {
    private static let keptEpisodeID = """
    -(SELECT MIN(k2.id) FROM listen_sessions_kept k2 WHERE k2.feed_url = k.feed_url AND k2.episode_guid = k.episode_guid)
    """
    private static let keptShowID = "-(SELECT MIN(k2.id) FROM listen_sessions_kept k2 WHERE k2.feed_url = k.feed_url)"
    /// A show row that isn't followed, as the samples name it: far below any kept id.
    private static let unfollowedShowID = "-(1000000000 + sh.id)"

    /// The names of unfollowed shows that still have listening, by the id the samples use.
    public func loadKeptShowTitles() throws -> [Int64: String] {
        var statement: OpaquePointer?
        try prepare(sql: """
        SELECT -MIN(id), show_title FROM listen_sessions_kept GROUP BY feed_url
        UNION ALL SELECT \(Self.unfollowedShowID), sh.title FROM shows sh WHERE sh.is_subscribed = 0;
        """, into: &statement)
        defer { sqlite3_finalize(statement) }
        var titles: [Int64: String] = [:]
        while try nextRow(statement) {
            titles[sqlite3_column_int64(statement, 0)] = string(from: statement, column: 1)
        }
        return titles
    }

    /// Every session since `start` (all of them when nil), as the few numbers totals need.
    public func loadListeningSamples(since start: Date?) throws -> [ListeningSample] {
        let sql = """
        SELECT s.episode_id, CASE WHEN sh.is_subscribed = 0 THEN \(Self.unfollowedShowID) ELSE e.show_id END,
               s.started_at, s.listened_seconds, s.was_completion, s.heard_ranges
        FROM listen_sessions s
        JOIN episodes e ON e.id = s.episode_id
        JOIN shows sh ON sh.id = e.show_id
        WHERE s.started_at >= ?1
        UNION ALL
        SELECT \(Self.keptEpisodeID), \(Self.keptShowID), k.started_at, k.listened_seconds, k.was_completion, k.heard_ranges
        FROM listen_sessions_kept k
        WHERE k.started_at >= ?1
        ORDER BY 3 DESC;
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_double(statement, 1, start?.timeIntervalSince1970 ?? -Double.greatestFiniteMagnitude)

        var samples: [ListeningSample] = []
        while try nextRow(statement) {
            samples.append(
                ListeningSample(
                    episodeID: sqlite3_column_int64(statement, 0),
                    showID: sqlite3_column_int64(statement, 1),
                    startedAt: date(from: statement, column: 2),
                    listenedSeconds: sqlite3_column_double(statement, 3),
                    wasCompletion: sqlite3_column_int(statement, 4) == 1,
                    heardRanges: HeardRange.decode(optionalString(from: statement, column: 5))
                )
            )
        }
        return samples
    }

    /// Sessions that started in `start..<end`, newest first, with their episode and show names.
    public func loadListeningJournal(from start: Date, to end: Date) throws -> [ListeningJournalRow] {
        let sql = """
        SELECT s.episode_id, e.title, sh.title, s.started_at, s.listened_seconds, s.was_completion
        FROM listen_sessions s
        JOIN episodes e ON e.id = s.episode_id
        JOIN shows sh ON sh.id = e.show_id
        WHERE s.started_at >= ?1 AND s.started_at < ?2
        UNION ALL
        SELECT \(Self.keptEpisodeID), k.episode_title, k.show_title, k.started_at, k.listened_seconds, k.was_completion
        FROM listen_sessions_kept k
        WHERE k.started_at >= ?1 AND k.started_at < ?2
        ORDER BY 4 DESC;
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_double(statement, 1, start.timeIntervalSince1970)
        sqlite3_bind_double(statement, 2, end.timeIntervalSince1970)

        var rows: [ListeningJournalRow] = []
        while try nextRow(statement) {
            rows.append(
                ListeningJournalRow(
                    episodeID: sqlite3_column_int64(statement, 0),
                    episodeTitle: string(from: statement, column: 1),
                    showTitle: string(from: statement, column: 2),
                    startedAt: date(from: statement, column: 3),
                    listenedSeconds: sqlite3_column_double(statement, 4),
                    wasCompletion: sqlite3_column_int(statement, 5) == 1
                )
            )
        }
        return rows
    }

    /// Each show's listening: time spent, the last listen, and how many of its latest
    /// `recentCount` episodes are played or were started.
    public func loadShowListening(recentCount: Int = 20) throws -> [ShowListening] {
        try PodcastDatabase.fillMissingFeedKeys(on: db)
        let sql = """
        WITH recent AS (
            SELECT e.id, e.show_id,
                   ROW_NUMBER() OVER (PARTITION BY e.show_id ORDER BY e.published_at DESC, e.id DESC) AS n
            FROM episodes e
            WHERE e.removed_from_feed_at IS NULL
        ),
        recent_counts AS (
            SELECT r.show_id,
                   COUNT(*) AS total,
                   SUM(CASE
                       WHEN COALESCE(ls.is_played, 0) = 1
                            OR EXISTS (SELECT 1 FROM listen_sessions s WHERE s.episode_id = r.id)
                       THEN 1 ELSE 0 END) AS played
            FROM recent r
            LEFT JOIN listen_states ls ON ls.episode_id = r.id
            WHERE r.n <= ?
            GROUP BY r.show_id
        ),
        listened AS (
            SELECT e.show_id, SUM(s.listened_seconds) AS seconds, MAX(s.started_at) AS last_at
            FROM listen_sessions s
            JOIN episodes e ON e.id = s.episode_id
            GROUP BY e.show_id
        )
        SELECT sh.id, sh.title, sh.added_at,
               sh.feed_key, l.last_at,
               COALESCE(rc.total, 0), COALESCE(rc.played, 0),
               (SELECT MAX(published_at) FROM episodes WHERE show_id = sh.id)
        FROM shows sh
        LEFT JOIN listened l ON l.show_id = sh.id
        LEFT JOIN recent_counts rc ON rc.show_id = sh.id
        WHERE sh.is_subscribed = 1
        ORDER BY sh.title COLLATE NOCASE;
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int(statement, 1, Int32(clamping: max(recentCount, 1)))

        // A show's time is every device's (sync's show totals); its last listen and how much
        // of it was heard are this device's sessions.
        let totals = try syncShowListening()
        var shows: [ShowListening] = []
        while try nextRow(statement) {
            shows.append(
                ShowListening(
                    showID: sqlite3_column_int64(statement, 0),
                    title: string(from: statement, column: 1),
                    addedAt: date(from: statement, column: 2),
                    totalSeconds: TimeInterval(optionalString(from: statement, column: 3).flatMap { totals[$0] } ?? 0),
                    lastListenedAt: optionalDate(from: statement, column: 4),
                    recentPlayedCount: Int(sqlite3_column_int(statement, 6)),
                    recentCount: Int(sqlite3_column_int(statement, 5)),
                    latestPublishedAt: optionalDate(from: statement, column: 7)
                )
            )
        }
        return shows
    }
}
