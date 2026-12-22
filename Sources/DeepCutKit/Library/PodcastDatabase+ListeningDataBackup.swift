// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

extension PodcastDatabase {
    func loadListeningDataEpisodeStatesForExport() throws -> [ListeningDataBackup.EpisodeStateRow] {
        let sql = """
        SELECT s.feed_url, e.guid, ls.position_seconds, ls.is_played, ls.play_count, ls.last_played_at
        FROM listen_states ls
        JOIN episodes e ON e.id = ls.episode_id
        JOIN shows s ON s.id = e.show_id
        ORDER BY s.feed_url COLLATE NOCASE ASC, e.guid COLLATE NOCASE ASC;
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        var rows: [ListeningDataBackup.EpisodeStateRow] = []
        while try nextRow(statement) {
            let feedURL = string(from: statement, column: 0)
            let guid = string(from: statement, column: 1)
            let position = sqlite3_column_double(statement, 2)
            let isPlayed = sqlite3_column_int(statement, 3) == 1
            let playCount = Int(sqlite3_column_int(statement, 4))
            let lastPlayed = optionalDate(from: statement, column: 5)

            rows.append(
                ListeningDataBackup.EpisodeStateRow(
                    feedURL: feedURL,
                    episodeGUID: guid,
                    positionSeconds: position,
                    isPlayed: isPlayed,
                    playCount: playCount,
                    lastPlayedAt: lastPlayed
                )
            )
        }

        return rows
    }

    func loadListeningDataSessionsForExport() throws -> [ListeningDataBackup.SessionRow] {
        let sql = """
        SELECT s.feed_url, e.guid, lst.started_at, lst.ended_at, lst.listened_seconds, lst.was_completion,
               COALESCE(lst.forward_skip_count, 0),
               COALESCE(lst.backward_skip_count, 0),
               lst.heard_ranges
        FROM listen_sessions lst
        JOIN episodes e ON e.id = lst.episode_id
        JOIN shows s ON s.id = e.show_id
        ORDER BY lst.started_at ASC, lst.id ASC;
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        var rows: [ListeningDataBackup.SessionRow] = []
        while try nextRow(statement) {
            rows.append(
                ListeningDataBackup.SessionRow(
                    feedURL: string(from: statement, column: 0),
                    episodeGUID: string(from: statement, column: 1),
                    startedAt: date(from: statement, column: 2),
                    endedAt: date(from: statement, column: 3),
                    listenedSeconds: sqlite3_column_double(statement, 4),
                    wasCompletion: sqlite3_column_int(statement, 5) == 1,
                    forwardSkipCount: Int(sqlite3_column_int(statement, 6)),
                    backwardSkipCount: Int(sqlite3_column_int(statement, 7)),
                    heardRanges: optionalString(from: statement, column: 8).map(HeardRange.decode)
                )
            )
        }

        return rows
    }

    /// Saved episodes, for the backup.
    func loadSavedEpisodeRefsForExport() throws -> [ListeningDataBackup.EpisodeRef] {
        try loadEpisodeRefs(sql: """
        SELECT s.feed_url, e.guid
        FROM episodes e
        JOIN shows s ON s.id = e.show_id
        WHERE e.is_saved = 1
        ORDER BY s.feed_url COLLATE NOCASE ASC, e.guid COLLATE NOCASE ASC;
        """)
    }

    /// Hidden episodes, for the backup.
    func loadHiddenEpisodeRefsForExport() throws -> [ListeningDataBackup.EpisodeRef] {
        try loadEpisodeRefs(sql: """
        SELECT s.feed_url, e.guid
        FROM hidden_episodes he
        JOIN episodes e ON e.id = he.episode_id
        JOIN shows s ON s.id = e.show_id
        ORDER BY s.feed_url COLLATE NOCASE ASC, e.guid COLLATE NOCASE ASC;
        """)
    }

    private func loadEpisodeRefs(sql: String) throws -> [ListeningDataBackup.EpisodeRef] {
        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        var refs: [ListeningDataBackup.EpisodeRef] = []
        while try nextRow(statement) {
            refs.append(
                ListeningDataBackup.EpisodeRef(
                    feedURL: string(from: statement, column: 0),
                    episodeGUID: string(from: statement, column: 1)
                )
            )
        }
        return refs
    }

    /// The episode's length, for judging an imported position; nil when it isn't known.
    public func episodeDuration(episodeID: Int64) throws -> Double? {
        let sql = "SELECT duration FROM episodes WHERE id = ? LIMIT 1;"
        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int64(statement, 1, episodeID)
        guard try nextRow(statement), sqlite3_column_type(statement, 0) != SQLITE_NULL else {
            return nil
        }
        let duration = sqlite3_column_double(statement, 0)
        return duration.isFinite && duration > 0 ? duration : nil
    }

    public func episodeID(feedURL: String, episodeGUID: String) throws -> Int64? {
        // The show is found under any spelling of its feed URL, followed or not.
        guard let showID = try existingShowID(forFeedURL: feedURL) else { return nil }
        let sql = "SELECT id FROM episodes WHERE show_id = ? AND guid = ? LIMIT 1;"

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int64(statement, 1, showID)
        bind(text: episodeGUID, to: statement, at: 2)

        guard try nextRow(statement) else {
            return nil
        }

        return sqlite3_column_int64(statement, 0)
    }

    /// An episode a backup names by feed and GUID, as this library has it.
    struct BackupEpisodeMatch: Equatable, Sendable {
        let id: Int64
        /// Its length, when known; nil for none or nonsense, as `episodeDuration(episodeID:)`.
        let duration: Double?
    }

    /// A backup's feed and GUID pairs, found all at once: the shows read once and each pair one
    /// step of a single prepared statement, where `episodeID(feedURL:episodeGUID:)` and
    /// `episodeDuration(episodeID:)` prepared three statements a pair and, for a feed under
    /// another spelling, compared every show's address again. Pairs not in the library are
    /// absent. Feeds are matched as `showID(feedURL:)` matches them: as written, then by
    /// `FeedIdentity`, the first show of a key winning as the first row of the scan did.
    func backupEpisodeMatches(
        for pairs: some Sequence<(feedURL: String, guid: String)>
    ) throws -> [String: [String: BackupEpisodeMatch]] {
        var showsByURL: [String: Int64] = [:]
        var showsByKey: [String: Int64] = [:]
        var shows: OpaquePointer?
        try prepare(sql: "SELECT id, feed_url FROM shows ORDER BY rowid;", into: &shows)
        while try nextRow(shows) {
            let id = sqlite3_column_int64(shows, 0)
            let url = string(from: shows, column: 1)
            if showsByURL[url] == nil { showsByURL[url] = id }
            let key = FeedIdentity.key(for: url)
            if showsByKey[key] == nil { showsByKey[key] = id }
        }
        sqlite3_finalize(shows)

        var episode: OpaquePointer?
        try prepare(sql: "SELECT id, duration FROM episodes WHERE show_id = ? AND guid = ? LIMIT 1;", into: &episode)
        defer { sqlite3_finalize(episode) }

        var showOfFeed: [String: Int64?] = [:]
        var matches: [String: [String: BackupEpisodeMatch]] = [:]
        for pair in pairs where matches[pair.feedURL]?[pair.guid] == nil {
            let showID: Int64?
            if let known = showOfFeed[pair.feedURL] {
                showID = known
            } else {
                showID = showsByURL[pair.feedURL] ?? showsByKey[FeedIdentity.key(for: pair.feedURL)]
                showOfFeed[pair.feedURL] = showID
            }
            guard let showID else { continue }

            sqlite3_reset(episode)
            sqlite3_bind_int64(episode, 1, showID)
            bind(text: pair.guid, to: episode, at: 2)
            guard try nextRow(episode) else { continue }
            var duration: Double?
            if sqlite3_column_type(episode, 1) != SQLITE_NULL {
                let value = sqlite3_column_double(episode, 1)
                duration = value.isFinite && value > 0 ? value : nil
            }
            matches[pair.feedURL, default: [:]][pair.guid] = BackupEpisodeMatch(
                id: sqlite3_column_int64(episode, 0),
                duration: duration
            )
        }
        return matches
    }

    /// Within a second: a backup writes times in whole seconds and the database keeps fractions,
    /// so an exact match missed every session and re-importing a backup doubled them.
    func listeningSessionExists(
        episodeID: Int64,
        startedAt: Date,
        endedAt: Date,
        listenedSeconds: TimeInterval,
        wasCompletion: Bool
    ) throws -> Bool {
        let sql = """
        SELECT 1
        FROM listen_sessions
        WHERE episode_id = ?
          AND ABS(started_at - ?) < 1
          AND ABS(ended_at - ?) < 1
          AND ABS(listened_seconds - ?) < 0.001
          AND was_completion = ?
        LIMIT 1;
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int64(statement, 1, episodeID)
        sqlite3_bind_double(statement, 2, startedAt.timeIntervalSince1970)
        sqlite3_bind_double(statement, 3, endedAt.timeIntervalSince1970)
        sqlite3_bind_double(statement, 4, listenedSeconds)
        sqlite3_bind_int(statement, 5, wasCompletion ? 1 : 0)

        return try nextRow(statement)
    }
}
