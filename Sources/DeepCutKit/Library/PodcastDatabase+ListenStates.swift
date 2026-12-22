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
    func loadPlaybackMetadata(for episodeID: Int64, sessionLimit: Int) throws -> EpisodePlaybackMetadata {
        let summarySQL = """
        SELECT
            COALESCE((SELECT play_count FROM listen_states WHERE episode_id = ?), 0),
            COALESCE((SELECT COUNT(*) FROM listen_sessions WHERE episode_id = ?), 0),
            COALESCE((SELECT SUM(listened_seconds) FROM listen_sessions WHERE episode_id = ?), 0);
        """

        var summaryStatement: OpaquePointer?
        try prepare(sql: summarySQL, into: &summaryStatement)
        defer { sqlite3_finalize(summaryStatement) }

        sqlite3_bind_int64(summaryStatement, 1, episodeID)
        sqlite3_bind_int64(summaryStatement, 2, episodeID)
        sqlite3_bind_int64(summaryStatement, 3, episodeID)

        var completionCount = 0
        var totalSessionCount = 0
        var totalListenedSeconds: TimeInterval = 0

        if try nextRow(summaryStatement) {
            completionCount = Int(sqlite3_column_int(summaryStatement, 0))
            totalSessionCount = Int(sqlite3_column_int(summaryStatement, 1))
            totalListenedSeconds = sqlite3_column_double(summaryStatement, 2)
        }

        let sessions = try loadListeningSessions(for: episodeID, limit: sessionLimit)

        return EpisodePlaybackMetadata(
            completionCount: completionCount,
            totalSessionCount: totalSessionCount,
            totalListenedSeconds: totalListenedSeconds,
            sessions: sessions,
            heardRanges: HeardRange.union(try loadAllHeardRanges(for: episodeID))
        )
    }

    func recordListeningSession(
        episodeID: Int64,
        startedAt: Date,
        endedAt: Date,
        listenedSeconds: TimeInterval,
        wasCompletion: Bool,
        forwardSkipCount: Int = 0,
        backwardSkipCount: Int = 0,
        heardRanges: [HeardRange] = []
    ) throws {
        guard endedAt >= startedAt, listenedSeconds >= 1 else {
            return
        }
        try inTransaction {
            try insertListeningSession(episodeID: episodeID, startedAt: startedAt, endedAt: endedAt, listenedSeconds: listenedSeconds,
                                       wasCompletion: wasCompletion, forwardSkipCount: forwardSkipCount,
                                       backwardSkipCount: backwardSkipCount, heardRanges: heardRanges)
            // Sync: the session stays here; this device's totals for the day and
            // the show count it everywhere.
            try PodcastDatabase.fillMissingFeedKeys(on: db)
            if let feedKey = try syncRows("SELECT s.feed_key FROM episodes e JOIN shows s ON s.id = e.show_id WHERE e.id = ?;",
                                          [.int(episodeID)], row: { optionalString(from: $0, column: 0) }).first ?? nil {
                try syncRecordListening(feedKey: feedKey, seconds: listenedSeconds, day: Self.syncListeningDay(startedAt))
            }
        }
    }

    private func insertListeningSession(
        episodeID: Int64,
        startedAt: Date,
        endedAt: Date,
        listenedSeconds: TimeInterval,
        wasCompletion: Bool,
        forwardSkipCount: Int,
        backwardSkipCount: Int,
        heardRanges: [HeardRange]
    ) throws {

        let sql = """
        INSERT INTO listen_sessions (episode_id, started_at, ended_at, listened_seconds, was_completion, forward_skip_count, backward_skip_count, heard_ranges)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?);
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int64(statement, 1, episodeID)
        sqlite3_bind_double(statement, 2, startedAt.timeIntervalSince1970)
        sqlite3_bind_double(statement, 3, endedAt.timeIntervalSince1970)
        sqlite3_bind_double(statement, 4, listenedSeconds)
        sqlite3_bind_int(statement, 5, wasCompletion ? 1 : 0)
        // Clamped: an imported backup can carry any count, and `Int32(_:)` traps past its range.
        sqlite3_bind_int(statement, 6, Int32(clamping: max(forwardSkipCount, 0)))
        sqlite3_bind_int(statement, 7, Int32(clamping: max(backwardSkipCount, 0)))
        if let encoded = HeardRange.encode(heardRanges) {
            bind(text: encoded, to: statement, at: 8)
        } else {
            sqlite3_bind_null(statement, 8)
        }

        try stepDone(statement)
    }

    // Sync: every write of where an episode stands goes through its operations
    // (`changeEpisodeFacts`), which write the fields and project them into `listen_states`,
    // `is_saved` and `hidden_episodes`, and `last_played_at`, which syncs too.

    func updateEpisodeProgress(
        episodeID: Int64,
        positionSeconds: Double,
        duration: Double?
    ) throws {
        let existing = try listenState(forEpisodeID: episodeID) ?? EpisodeListenState.empty
        let normalized = max(positionSeconds, 0)
        if existing.isPlayed, normalized > 0 {
            if let duration, duration.isFinite, duration > 0 {
                try setEpisodeDurationFromPlaybackIfMissing(episodeID: episodeID, durationSeconds: duration)
            }
            return
        }
        let isTerminal = if let duration {
            duration > 0 && normalized >= max(0, duration - 2)
        } else {
            false
        }

        try inTransaction {
            if isTerminal {
                // Finished, but not counted: the end of playback counts the finish, seconds
                // later. Counted here too, scrubbing to the end made two plays of one.
                try changeEpisodeFacts(episodeID: episodeID, SyncEpisodeChange(played: true, position: 0, lastPlayed: .now))
            } else {
                try changeEpisodeFacts(episodeID: episodeID, SyncEpisodeChange(position: normalized, lastPlayed: .now))
            }
            if let duration, duration.isFinite, duration > 0 {
                try setEpisodeDurationFromPlaybackIfMissing(episodeID: episodeID, durationSeconds: duration)
            }
        }
    }

    /// Played to the end: finished, back at the start, and one more play on this device's count
    /// (the model's `play` at 0, then its mark).
    func markEpisodeCompleted(episodeID: Int64) throws {
        try inTransaction {
            // A play writes when it was last heard too.
            try changeEpisodeFacts(episodeID: episodeID, SyncEpisodeChange(played: true, position: 0, recordsPlay: true))
        }
    }

    /// Many at once, as one write: a list's Mark All as Played.
    func setEpisodesPlayed(_ episodeIDs: [Int64], isPlayed: Bool) throws {
        try withSyncEpisodeBatch {
            for episodeID in episodeIDs {
                try setEpisodePlayed(episodeID: episodeID, isPlayed: isPlayed)
            }
        }
    }

    /// Mark All as Finished, kept so its Undo can take back only what it wrote:
    /// `markEpisodesFinished`, then `undoFinishMarks`.
    func markEpisodesFinished(_ episodeIDs: [Int64]) throws -> FinishMarks {
        try withSyncEpisodeBatch {
            var marks = FinishMarks()
            for episodeID in episodeIDs {
                guard let key = try syncEpisodeKey(episodeID: episodeID) else { continue }
                let record = SyncRecordKey.episode(feedKey: key.feedKey, guid: key.guid)
                let facts = try syncEpisodeFacts(feedKey: key.feedKey, guid: key.guid)
                let positionBefore = try syncField(record, SyncEpisodeField.position)?.stamp
                marks.wasFinished[episodeID] = facts.isPlayed
                try setEpisodePlayed(episodeID: episodeID, isPlayed: true)
                if let field = try syncField(record, SyncEpisodeField.played) {
                    marks.stamps[episodeID] = field.stamp
                }
                // The place, where the mark moved it to the start.
                if let field = try syncField(record, SyncEpisodeField.position), field.stamp != positionBefore {
                    marks.positions[episodeID] = (facts.position ?? 0, field.stamp)
                }
            }
            return marks
        }
    }

    /// Mark All's Undo: each episode's finish, and the place the mark moved, put back as they
    /// were, each only where its field is still the one the mark wrote (its stamp). Nothing
    /// written since, here or on another device, is undone.
    func undoFinishMarks(_ marks: FinishMarks) throws {
        try withSyncEpisodeBatch {
            for episodeID in Set(marks.stamps.keys).union(marks.positions.keys) {
                guard let key = try syncEpisodeKey(episodeID: episodeID) else { continue }
                let record = SyncRecordKey.episode(feedKey: key.feedKey, guid: key.guid)
                var change = SyncEpisodeChange()
                if let stamp = marks.stamps[episodeID], try syncField(record, SyncEpisodeField.played)?.stamp == stamp {
                    change.played = marks.wasFinished[episodeID] ?? false
                }
                if let (seconds, stamp) = marks.positions[episodeID].map({ ($0.seconds, $0.stamp) }),
                   try syncField(record, SyncEpisodeField.position)?.stamp == stamp {
                    change.position = seconds
                }
                guard change.played != nil || change.position != nil else { continue }
                try changeEpisodeFacts(episodeID: episodeID, change)
            }
        }
    }

    /// States as they were, for an Undo.
    public func restoreListenStates(_ states: [Int64: EpisodeListenState]) throws {
        try withSyncEpisodeBatch {
            for (episodeID, state) in states {
                try saveListenState(state, forEpisodeID: episodeID)
            }
        }
    }

    /// A mark: finished goes back to the start; unmarking keeps the place. A mark isn't a
    /// listen, so the last-played time stays as it was (out of Recently Played if never heard).
    func setEpisodePlayed(episodeID: Int64, isPlayed: Bool) throws {
        try changeEpisodeFacts(episodeID: episodeID, SyncEpisodeChange(played: isPlayed, position: isPlayed ? 0 : nil))
    }

    /// Clear Progress: not finished, at the start, no plays, and no last-played time.
    func resetEpisodeState(episodeID: Int64) throws {
        try inTransaction {
            // The facts are the fields' (another device's plays are its own count, which this
            // device can't take below 0); when it was last heard is cleared everywhere, and the
            // row goes where nothing else is left.
            try changeEpisodeFacts(episodeID: episodeID, SyncEpisodeChange(played: false, position: 0, playCount: 0, lastPlayed: .cleared))
            try withSyncProjecting {
                try syncRun("""
                DELETE FROM listen_states WHERE episode_id = ? AND is_played = 0 AND position_seconds = 0 AND play_count = 0
                  AND last_played_at IS NULL;
                """, [.int(episodeID)])
            }
        }
    }

    func resetEpisodeCompletionCount(episodeID: Int64) throws {
        try changeEpisodeFacts(episodeID: episodeID, SyncEpisodeChange(playCount: 0))
    }

    public func setEpisodeHidden(episodeID: Int64, isHidden: Bool) throws {
        try changeEpisodeFacts(episodeID: episodeID, SyncEpisodeChange(hidden: isHidden))
    }

    public func setEpisodeSaved(episodeID: Int64, isSaved: Bool) throws {
        try changeEpisodeFacts(episodeID: episodeID, SyncEpisodeChange(save: isSaved))
    }

    func listenState(forEpisodeID episodeID: Int64) throws -> EpisodeListenState? {
        let sql = """
        SELECT position_seconds, is_played, play_count, last_played_at
        FROM listen_states
        WHERE episode_id = ?;
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int64(statement, 1, episodeID)

        guard try nextRow(statement) else {
            return nil
        }

        return EpisodeListenState(
            positionSeconds: sqlite3_column_double(statement, 0),
            isPlayed: sqlite3_column_int(statement, 1) == 1,
            playCount: Int(sqlite3_column_int(statement, 2)),
            lastPlayedAt: optionalDate(from: statement, column: 3)
        )
    }

    /// Sets where an episode stands to `state`: each fact that differs by its operation, and
    /// the last-played time as given.
    func saveListenState(_ state: EpisodeListenState, forEpisodeID episodeID: Int64) throws {
        try inTransaction {
            try changeEpisodeFacts(episodeID: episodeID, SyncEpisodeChange(
                played: state.isPlayed, position: max(0, state.positionSeconds), playCount: Int64(max(state.playCount, 0)),
                lastPlayed: state.lastPlayedAt.map { .at($0) } ?? .cleared))
        }
    }

    func loadListeningSessions(for episodeID: Int64, limit: Int) throws -> [EpisodeListeningSession] {
        let sql = """
        SELECT id, episode_id, started_at, ended_at, listened_seconds, was_completion,
               COALESCE(forward_skip_count, 0),
               COALESCE(backward_skip_count, 0),
               heard_ranges
        FROM listen_sessions
        WHERE episode_id = ?
        ORDER BY started_at DESC
        LIMIT ?;
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int64(statement, 1, episodeID)
        sqlite3_bind_int(statement, 2, Int32(max(limit, 1)))

        var sessions: [EpisodeListeningSession] = []
        while try nextRow(statement) {
            sessions.append(
                EpisodeListeningSession(
                    id: sqlite3_column_int64(statement, 0),
                    episodeID: sqlite3_column_int64(statement, 1),
                    startedAt: date(from: statement, column: 2),
                    endedAt: date(from: statement, column: 3),
                    listenedSeconds: sqlite3_column_double(statement, 4),
                    wasCompletion: sqlite3_column_int(statement, 5) == 1,
                    forwardSkipCount: Int(sqlite3_column_int(statement, 6)),
                    backwardSkipCount: Int(sqlite3_column_int(statement, 7)),
                    heardRanges: HeardRange.decode(optionalString(from: statement, column: 8))
                )
            )
        }

        return sessions
    }

    /// Every session's ranges for the episode, unmerged, so coverage counts sessions past the
    /// detail page's session limit too.
    func loadAllHeardRanges(for episodeID: Int64) throws -> [HeardRange] {
        let sql = """
        SELECT heard_ranges
        FROM listen_sessions
        WHERE episode_id = ? AND heard_ranges IS NOT NULL;
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int64(statement, 1, episodeID)

        var ranges: [HeardRange] = []
        while try nextRow(statement) {
            ranges += HeardRange.decode(optionalString(from: statement, column: 0))
        }
        return ranges
    }
}

/// What Mark All as Finished wrote, for its Undo: each episode's finish and place before,
/// and the stamps the mark gave them.
public struct FinishMarks: Sendable {
    var wasFinished: [Int64: Bool] = [:]
    var stamps: [Int64: SyncStamp] = [:]
    var positions: [Int64: (seconds: Double, stamp: SyncStamp)] = [:]

    public init() {}

    /// The episodes the mark changed.
    public var episodeIDs: Set<Int64> { Set(stamps.keys).union(positions.keys) }
}
