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
    /// The followed show with this feed, under any spelling of its URL: a backup or a list
    /// written when the show was `http://` still finds it once it's `https://`. Nil for a
    /// show that isn't followed, though it may have a row for what is kept of it
    /// (`existingShowID`).
    public func showID(feedURL: String) throws -> Int64? {
        guard let id = try existingShowID(forFeedURL: feedURL), try isFollowed(showID: id) else { return nil }
        return id
    }

    /// Feed URLs of every followed show. The directory search uses this to mark
    /// results that are already in the library, so a row can read "In Library"
    /// instead of offering a duplicate add.
    public func followedFeedURLs() throws -> Set<String> {
        let sql = "SELECT feed_url FROM shows WHERE is_subscribed = 1;"
        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        var feedURLs: Set<String> = []
        while try nextRow(statement) {
            feedURLs.insert(string(from: statement, column: 0))
        }
        return feedURLs
    }

    /// Lightweight variant for the per-list-view filter selector. The selector
    /// dropdown only renders artwork/title/author per row, so we skip the
    /// episodes+listen_states aggregation that loadShows() performs. On a
    /// large library that aggregation does a full episodes scan and was
    /// adding seconds of tail latency on every list entry.
    public func loadShowsForSelector() throws -> [PodcastShow] {
        let sql = """
        SELECT
            s.id,
            s.feed_url,
            s.title,
            s.author,
            s.summary,
            s.artwork_url,
            s.added_at,
            0 AS episode_count,
            0 AS unplayed_count,
            NULL AS last_updated,
            NULL AS last_listened,
            s.is_serial,
            EXISTS (SELECT 1 FROM episodes se WHERE se.show_id = s.id AND se.season IS NOT NULL)
        FROM shows s
        WHERE s.is_subscribed = 1
        ORDER BY s.title COLLATE NOCASE ASC;
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        var shows: [PodcastShow] = []
        while try nextRow(statement) {
            shows.append(decodeShow(from: statement))
        }
        return shows
    }

    public func loadShows() throws -> [PodcastShow] {
        // Single aggregated join instead of two correlated subqueries per show.
        // The derived table (ec) scans episodes + listen_states once and groups by show_id,
        // which is O(episodes) rather than O(shows * episodes).
        let sql = """
        SELECT
            s.id,
            s.feed_url,
            s.title,
            s.author,
            s.summary,
            s.artwork_url,
            s.added_at,
            COALESCE(ec.episode_count, 0) AS episode_count,
            COALESCE(ec.unplayed_count, 0) AS unplayed_count,
            ec.last_updated,
            ec.last_listened,
            s.is_serial,
            EXISTS (SELECT 1 FROM episodes se WHERE se.show_id = s.id AND se.season IS NOT NULL)
        FROM shows s
        LEFT JOIN (
            SELECT
                e.show_id,
                COUNT(*) AS episode_count,
                COUNT(CASE WHEN COALESCE(ls.is_played, 0) = 0 THEN 1 END) AS unplayed_count,
                MAX(e.published_at) AS last_updated,
                MAX(ls.last_played_at) AS last_listened
            FROM episodes e
            LEFT JOIN listen_states ls ON ls.episode_id = e.id
            GROUP BY e.show_id
        ) ec ON ec.show_id = s.id
        WHERE s.is_subscribed = 1
        ORDER BY s.title COLLATE NOCASE ASC;
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        var shows: [PodcastShow] = []
        while try nextRow(statement) {
            shows.append(decodeShow(from: statement))
        }

        return shows
    }

    /// Performs a passive WAL checkpoint, flushing committed WAL frames back to
    /// the main database file. Call this when the app moves to the background to
    /// prevent the WAL from growing unbounded (which slows subsequent opens and reads).
    public func checkpoint() {
        sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_PASSIVE, nil, nil)
    }

    public func loadShow(id: Int64) throws -> PodcastShow? {
        let sql = """
        SELECT
            s.id,
            s.feed_url,
            s.title,
            s.author,
            s.summary,
            s.artwork_url,
            s.added_at,
            (SELECT COUNT(*) FROM episodes e WHERE e.show_id = s.id) AS episode_count,
            (SELECT COUNT(*)
             FROM episodes e
             LEFT JOIN listen_states ls ON ls.episode_id = e.id
             WHERE e.show_id = s.id AND COALESCE(ls.is_played, 0) = 0) AS unplayed_count,
            (SELECT MAX(e.published_at) FROM episodes e WHERE e.show_id = s.id) AS last_updated,
            (SELECT MAX(ls.last_played_at)
             FROM episodes e
             LEFT JOIN listen_states ls ON ls.episode_id = e.id
             WHERE e.show_id = s.id) AS last_listened,
            s.is_serial,
            EXISTS (SELECT 1 FROM episodes se WHERE se.show_id = s.id AND se.season IS NOT NULL)
        FROM shows s
        WHERE s.id = ?;
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int64(statement, 1, id)

        guard try nextRow(statement) else {
            return nil
        }

        return decodeShow(from: statement)
    }

    func decodeShow(from statement: OpaquePointer?) -> PodcastShow {
        PodcastShow(
            id: sqlite3_column_int64(statement, 0),
            feedURL: string(from: statement, column: 1),
            title: string(from: statement, column: 2),
            author: optionalString(from: statement, column: 3),
            summary: optionalString(from: statement, column: 4),
            artworkURL: optionalString(from: statement, column: 5),
            addedAt: date(from: statement, column: 6),
            episodeCount: Int(sqlite3_column_int64(statement, 7)),
            unplayedCount: Int(sqlite3_column_int64(statement, 8)),
            lastUpdatedAt: optionalDate(from: statement, column: 9),
            lastListenedAt: optionalDate(from: statement, column: 10),
            isSerial: sqlite3_column_int(statement, 11) == 1,
            hasSeasons: sqlite3_column_int(statement, 12) == 1
        )
    }

    /// A refresh of the show's feed failed, for a reason of the feed's own: the start of the
    /// run of failures is kept, so its page can say since when.
    func noteFeedFailure(showID: Int64, at date: Date = Date()) throws {
        var statement: OpaquePointer?
        try prepare(sql: "UPDATE shows SET feed_failed_since = COALESCE(feed_failed_since, ?) WHERE id = ?;", into: &statement)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, date.timeIntervalSince1970)
        sqlite3_bind_int64(statement, 2, showID)
        try stepDone(statement)
    }

    func clearFeedFailure(showID: Int64) throws {
        var statement: OpaquePointer?
        try prepare(sql: "UPDATE shows SET feed_failed_since = NULL WHERE id = ? AND feed_failed_since IS NOT NULL;", into: &statement)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, showID)
        try stepDone(statement)
    }

    public func feedFailedSince(showID: Int64) throws -> Date? {
        var statement: OpaquePointer?
        try prepare(sql: "SELECT feed_failed_since FROM shows WHERE id = ?;", into: &statement)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, showID)
        guard try nextRow(statement), sqlite3_column_type(statement, 0) != SQLITE_NULL else { return nil }
        return Date(timeIntervalSince1970: sqlite3_column_double(statement, 0))
    }

    public func feedURL(forShowID showID: Int64) throws -> String? {
        let sql = "SELECT feed_url FROM shows WHERE id = ?;"

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int64(statement, 1, showID)

        guard try nextRow(statement) else {
            return nil
        }

        return string(from: statement, column: 0)
    }

    /// Writes a refreshed feed, but only while its show is still in the library: one unfollowed
    /// while its feed was downloading would otherwise come back, under a new id and with its
    /// history gone. Returns whether the feed was written.
    func refreshFeed(showID: Int64, feedURL: String, feed: ParsedFeed, freshness: FeedFreshness?) throws -> Bool {
        guard try existingShowID(forFeedURL: feedURL) == showID, try isFollowed(showID: showID) else {
            return false
        }
        _ = try upsertFeed(feedURL: feedURL, feed: feed, freshness: freshness, following: false)
        return true
    }

    /// Writes a fetched feed. `freshness`, when given, is saved in the same transaction, so a
    /// later refresh never skips a feed whose write didn't land. `following` is false for a
    /// refresh, which never turns a follow back on: another device's unfollow may be
    /// merged and not yet followed, and only an explicit follow may undo it.
    func upsertFeed(feedURL: String, feed: ParsedFeed, freshness: FeedFreshness? = nil, following: Bool = true) throws -> Int64 {
        // What the episodes already here were called and dated, to say afterwards which of
        // them the feed has changed. Nothing for a show that isn't here yet.
        let before = try existingShowID(forFeedURL: feedURL).map { try episodeTitlesAndDates(showID: $0) } ?? [:]
        let showID = try inTransaction {
            let showID = try upsertShow(feedURL: feedURL, feed: feed)
            // A show kept only for its episodes (not followed) is the same row, turned on.
            if following { try setFollowed(showID: showID, true) }
            if let freshness {
                try saveFeedFreshness(freshness, showID: showID)
            }
            // Rows named by their audio exist only where a GUID was once reused; most shows
            // have none, and skip the look for one per episode.
            let hasRowsNamedByAudio = try showHasGUIDsNamedByAudio(showID: showID)
            for episode in feed.episodes {
                if let legacyPrefix = episode.legacyGUIDPrefix {
                    try adoptLegacyGUID(showID: showID, prefix: legacyPrefix, guid: episode.guid)
                }
                if let alternate = episode.alternateGUID {
                    let isNamedByAudio = episode.guid.count > alternate.count
                    if isNamedByAudio || hasRowsNamedByAudio {
                        try adoptAlternateGUID(
                            showID: showID, from: alternate, to: episode.guid,
                            // A bare GUID's row may be the other episode that shares it.
                            audioURL: isNamedByAudio ? episode.audioURL : nil
                        )
                    }
                }
                try upsertEpisode(showID: showID, episode: episode)
            }
            try markEpisodesRemovedFromFeed(showID: showID, feed: feed)
            try noteFeedRefreshed(showID: showID)
            // a show here is followed. Newly so, what its episodes' fields hold (an
            // audition's place and save) is projected onto them; otherwise only new
            // episodes can have fields their rows don't show yet.
            try PodcastDatabase.fillMissingFeedKeys(on: db)
            let feedKey = FeedIdentity.key(for: feedURL)
            let hasFollowField = try syncField(.show(feedKey: feedKey), SyncShowField.followed) != nil
            if try !syncIsFollowed(feedKey: feedKey) {
                if following || !hasFollowField {
                    try syncFollow(feedKey: feedKey)
                    try projectSyncRecords([.show(feedKey: feedKey)])
                }
            } else {
                let fresh = feed.episodes.map(\.guid).filter { before[$0] == nil }
                if !fresh.isEmpty {
                    try projectSyncRecords(fresh.map { .episode(feedKey: feedKey, guid: $0) })
                }
            }
            return showID
        }
        logChangedEpisodes(in: feed, before: before, showID: showID)
        // New and changed episodes are searchable as soon as the refresh lands. Best-effort and
        // bounded: a show's whole back catalogue (a first launch, a new follow) is left
        // to the background pass, `PodcastRepository.buildSearchIndex`.
        _ = try? indexEpisodesForSearch(showID: showID)
        return showID
    }

    // MARK: - Feed freshness

    /// Bump when parsing a feed, or what writing one stores, changes in a way an unchanged feed
    /// should pick up. A refresh skips a feed the server says is unchanged, or whose bytes are,
    /// but only when it was last read at this version — so after a bump every show is read in
    /// full once, and a column added for it (say) is filled in without waiting for a new episode.
    nonisolated static let feedIngestVersion = 7

    /// The freshness of every show's feed that was last read at the current ingest version, or
    /// of the one show's.
    func feedFreshnessByShowID(showID: Int64? = nil) throws -> [Int64: FeedFreshness] {
        let sql = """
        SELECT id, feed_etag, feed_last_modified, feed_content_hash
        FROM shows
        WHERE feed_ingest_version = ? AND is_subscribed = 1\(showID == nil ? "" : " AND id = ?");
        """
        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int(statement, 1, Int32(Self.feedIngestVersion))
        if let showID { sqlite3_bind_int64(statement, 2, showID) }
        var result: [Int64: FeedFreshness] = [:]
        while try nextRow(statement) {
            let freshness = FeedFreshness(
                etag: optionalString(from: statement, column: 1),
                lastModified: optionalString(from: statement, column: 2),
                contentHash: optionalString(from: statement, column: 3)
            )
            if freshness.etag != nil || freshness.lastModified != nil || freshness.contentHash != nil {
                result[sqlite3_column_int64(statement, 0)] = freshness
            }
        }
        return result
    }

    func feedFreshness(showID: Int64) throws -> FeedFreshness? {
        try feedFreshnessByShowID(showID: showID)[showID]
    }

    /// Records what a fetch of the show's feed saw, at the current ingest version.
    func saveFeedFreshness(_ freshness: FeedFreshness, showID: Int64) throws {
        let sql = """
        UPDATE shows
        SET feed_etag = ?, feed_last_modified = ?, feed_content_hash = ?, feed_ingest_version = ?
        WHERE id = ?;
        """
        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        bind(text: freshness.etag, to: statement, at: 1)
        bind(text: freshness.lastModified, to: statement, at: 2)
        bind(text: freshness.contentHash, to: statement, at: 3)
        sqlite3_bind_int(statement, 4, Int32(Self.feedIngestVersion))
        sqlite3_bind_int64(statement, 5, showID)
        try stepDone(statement)
    }

    /// What Share hands out for a show: its website when the feed names one, otherwise the feed
    /// itself, which any podcast app can follow.
    public func shareURL(forShowID showID: Int64) throws -> URL? {
        let sql = "SELECT website_url, feed_url FROM shows WHERE id = ? LIMIT 1;"

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int64(statement, 1, showID)
        guard try nextRow(statement) else { return nil }
        return Self.firstURL(optionalString(from: statement, column: 0), optionalString(from: statement, column: 1))
    }

    /// The episode's Podcasting 2.0 chapters file, when its feed names one.
    public func chaptersURL(forEpisodeID episodeID: Int64) throws -> URL? {
        let sql = "SELECT chapters_url FROM episodes WHERE id = ? LIMIT 1;"

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int64(statement, 1, episodeID)
        guard try nextRow(statement) else { return nil }
        return Self.firstURL(optionalString(from: statement, column: 0))
    }

    /// The publisher's transcript the episode's feed names, when it names one.
    func transcriptLink(forEpisodeID episodeID: Int64) throws -> ParsedTranscriptLink? {
        let sql = "SELECT transcript_url, COALESCE(transcript_type, '') FROM episodes WHERE id = ? LIMIT 1;"

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int64(statement, 1, episodeID)
        guard try nextRow(statement),
              let url = optionalString(from: statement, column: 0), Self.firstURL(url) != nil
        else { return nil }
        return ParsedTranscriptLink(url: url, type: string(from: statement, column: 1))
    }

    /// The transcript kept for the episode, if one was fetched from `sourceURL`: a feed that
    /// has since named another file gets nothing, and is fetched again.
    func storedTranscript(forEpisodeID episodeID: Int64, sourceURL: String) throws -> EpisodeTranscript? {
        let sql = "SELECT is_timed, cues FROM episode_transcripts WHERE episode_id = ? AND source_url = ? LIMIT 1;"

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int64(statement, 1, episodeID)
        bind(text: sourceURL, to: statement, at: 2)
        guard try nextRow(statement),
              let cues = try? JSONDecoder().decode([TranscriptCue].self, from: Data(string(from: statement, column: 1).utf8))
        else { return nil }
        return EpisodeTranscript(cues: cues, isTimed: sqlite3_column_int(statement, 0) != 0)
    }

    /// The transcript made on the device for the episode, if there is one
    /// (`TranscriptGeneration`).
    func storedGeneratedTranscript(forEpisodeID episodeID: Int64) throws -> EpisodeTranscript? {
        let sql = "SELECT is_timed, cues FROM episode_transcripts WHERE episode_id = ? AND source_url LIKE ? LIMIT 1;"

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int64(statement, 1, episodeID)
        bind(text: TranscriptGeneration.sourcePrefix + "%", to: statement, at: 2)
        guard try nextRow(statement),
              let cues = try? JSONDecoder().decode([TranscriptCue].self, from: Data(string(from: statement, column: 1).utf8))
        else { return nil }
        return EpisodeTranscript(cues: cues, isTimed: sqlite3_column_int(statement, 0) != 0)
    }

    /// Whether the episode has a transcript made on the device.
    func hasGeneratedTranscript(forEpisodeID episodeID: Int64) throws -> Bool {
        let sql = "SELECT 1 FROM episode_transcripts WHERE episode_id = ? AND source_url LIKE ? LIMIT 1;"

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int64(statement, 1, episodeID)
        bind(text: TranscriptGeneration.sourcePrefix + "%", to: statement, at: 2)
        return try nextRow(statement)
    }

    /// Episodes with their audio on the device that have no transcript at all (the feed names
    /// none and none was made), not finished, hidden or pulled, newest first: what automatic
    /// transcripts make next.
    func episodesAwaitingGeneratedTranscript(limit: Int, everyShow: Bool = true) throws -> [Int64] {
        let sql = """
        SELECT e.id
        FROM episodes e
        JOIN episode_downloads ed ON ed.episode_id = e.id AND ed.original_audio_url = e.audio_url
        LEFT JOIN listen_states ls ON ls.episode_id = e.id
        LEFT JOIN hidden_episodes he ON he.episode_id = e.id
        WHERE e.id > 0
          AND e.transcript_url IS NULL
          AND NOT EXISTS (SELECT 1 FROM episode_transcripts gt WHERE gt.episode_id = e.id)
          AND COALESCE(ls.is_played, 0) = 0
          AND he.episode_id IS NULL
          AND e.removed_from_feed_at IS NULL
          AND (? OR e.show_id IN (SELECT show_id FROM transcript_shows))
        ORDER BY e.published_at DESC, e.id DESC
        LIMIT ?;
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int(statement, 1, everyShow ? 1 : 0)
        sqlite3_bind_int64(statement, 2, Int64(limit))
        var ids: [Int64] = []
        while try nextRow(statement) {
            ids.append(sqlite3_column_int64(statement, 0))
        }
        return ids
    }

    /// Takes away the transcript made on the device, and marks the episode for the search index
    /// to let go of its words. A publisher's, which has its link to be read again from, stays.
    func deleteGeneratedTranscript(forEpisodeID episodeID: Int64) throws {
        try inTransaction {
            var remove: OpaquePointer?
            try prepare(sql: "DELETE FROM episode_transcripts WHERE episode_id = ? AND source_url LIKE ?;", into: &remove)
            defer { sqlite3_finalize(remove) }
            sqlite3_bind_int64(remove, 1, episodeID)
            bind(text: TranscriptGeneration.sourcePrefix + "%", to: remove, at: 2)
            try stepDone(remove)

            var mark: OpaquePointer?
            try prepare(sql: "UPDATE episodes SET search_index_version = 0 WHERE id = ?;", into: &mark)
            defer { sqlite3_finalize(mark) }
            sqlite3_bind_int64(mark, 1, episodeID)
            try stepDone(mark)
        }
        _ = try? indexEpisodesForSearch(episodeID: episodeID)
    }

    /// Keeps a fetched transcript, and marks its episode for the search index, which carries
    /// a transcript's words once it is here.
    func saveTranscript(_ transcript: EpisodeTranscript, forEpisodeID episodeID: Int64, sourceURL: String) throws {
        let cues = String(decoding: try JSONEncoder().encode(transcript.cues), as: UTF8.self)
        try inTransaction {
            var save: OpaquePointer?
            try prepare(sql: """
            INSERT INTO episode_transcripts (episode_id, source_url, fetched_at, is_timed, cues)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(episode_id) DO UPDATE SET
                source_url = excluded.source_url, fetched_at = excluded.fetched_at,
                is_timed = excluded.is_timed, cues = excluded.cues;
            """, into: &save)
            defer { sqlite3_finalize(save) }
            sqlite3_bind_int64(save, 1, episodeID)
            bind(text: sourceURL, to: save, at: 2)
            sqlite3_bind_double(save, 3, Date().timeIntervalSince1970)
            sqlite3_bind_int(save, 4, transcript.isTimed ? 1 : 0)
            bind(text: cues, to: save, at: 5)
            try stepDone(save)

            var mark: OpaquePointer?
            try prepare(sql: "UPDATE episodes SET search_index_version = 0 WHERE id = ?;", into: &mark)
            defer { sqlite3_finalize(mark) }
            sqlite3_bind_int64(mark, 1, episodeID)
            try stepDone(mark)
        }
        _ = try? indexEpisodesForSearch(episodeID: episodeID)
    }

    /// What Share hands out for an episode: its web page when the feed names one, otherwise the
    /// audio file, which plays anywhere.
    public func shareURL(forEpisodeID episodeID: Int64) throws -> URL? {
        let sql = "SELECT link_url, audio_url FROM episodes WHERE id = ? LIMIT 1;"

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int64(statement, 1, episodeID)
        guard try nextRow(statement) else { return nil }
        return Self.firstURL(optionalString(from: statement, column: 0), optionalString(from: statement, column: 1))
    }

    /// The page first; the feed's or the audio's own address only when it is a plain web
    /// address with no secret in it. A private feed's token is in its
    /// address, and Share sent it to whoever the link went to.
    nonisolated static func firstURL(_ page: String?, _ fallback: String? = nil) -> URL? {
        func url(_ text: String?) -> URL? {
            guard let url = text.flatMap({ URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }),
                  let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
            return url
        }
        if let page = url(page) { return page }
        return url(fallback).flatMap { $0.looksPrivate ? nil : $0 }
    }

    /// Unfollows: the show's row is turned off, and its episodes that nothing holds go
    /// (`pruneUnfollowedEpisodes`); the rest stay as rows, in the lists that hold them, with
    /// their saved marks, bookmarks and hand-made downloads. The cut clears each one's place,
    /// finish and hidden mark. A show left with nothing kept has no row any more.
    ///
    /// `keepingHeldProgress`: Keep Their Progress: the place and finish of each episode a list
    /// holds by hand are written again after the unfollow's cut, past it, so the held
    /// episodes keep them on every device. `followingSync`: another device unfollowed and
    /// wrote its own list fields and snapshots; this one writes none of either, or its later
    /// stamps would overwrite that device's later edits. Returns the files of the downloads
    /// that went with their episodes, for the caller to delete.
    @discardableResult
    public func deleteShow(
        showID: Int64, removing asked: UnfollowRemoval = [], keepingHeldProgress: Bool = false, followingSync: Bool = false
    ) throws -> [String] {
        // A device following another's unfollow removes only its own downloads, which
        // no other device can: what was removed there of what travels arrives as removed.
        let removing: UnfollowRemoval = followingSync ? asked.intersection(.downloads) : asked
        return try withSyncProjecting {
          try inTransaction {
            var files: [String] = []
            var deletedEntry: Int64?
            try withSyncListWrites(writingSnapshots: !followingSync) {
                // A list scoped to this show references it through the legacy `show_id` column
                // too, whose foreign key cascades: detached, so the list outlives the show's row.
                try syncRun("UPDATE episode_lists SET show_id = NULL WHERE show_id = ?;", [.int(showID)])

                let unfollowedFeedKey = try feedURL(forShowID: showID).map { FeedIdentity.key(for: $0) }
                // What Keep Their Progress keeps, read before the cut clears it.
                var kept: [(guid: String, facts: SyncEpisodeFacts)] = []
                if keepingHeldProgress, let unfollowedFeedKey {
                    for id in try heldEpisodesWithProgress(showID: showID, removing: removing) {
                        guard let key = try syncEpisodeKey(episodeID: id) else { continue }
                        kept.append((key.guid, try syncEpisodeFacts(feedKey: unfollowedFeedKey, guid: key.guid)))
                    }
                }
                // What goes, kept in Recently Deleted: read before the cut clears the places.
                // Every unfollow made here has an entry, marked or not, so the show can be got back
                // there; following another device's, only where it removed this device's downloads.
                deletedEntry = try keepRecentlyDeleted(showID: showID, episodes: try recentlyDeletedEpisodes(showID: showID, removing: removing),
                                                       keepingEmpty: !followingSync)
                // `sub` off and the cut, which clears the place, finish and hidden mark of the
                // show's episodes.
                if let unfollowedFeedKey { try syncUnfollow(feedKey: unfollowedFeedKey) }
                if let unfollowedFeedKey, !kept.isEmpty {
                    // Written again, all under one stamp put past the cut (the model's
                    // `keepHeldPlan`; written episode by episode and fact by fact, each took a
                    // stamp of its own, which the real-path conformance found).
                    var writes: [(SyncFieldRef, SyncWrite)] = []
                    for (guid, facts) in kept {
                        let record = SyncRecordKey.episode(feedKey: unfollowedFeedKey, guid: guid)
                        if facts.isPlayed { writes.append((SyncFieldRef(record, SyncEpisodeField.played), .value(.bool(true)))) }
                        if let position = facts.position, position > 0 {
                            writes.append((SyncFieldRef(record, SyncEpisodeField.position), .value(.number(position))))
                        }
                    }
                    if !writes.isEmpty {
                        _ = try writeSyncFields(writes, past: [SyncFieldRef(.show(feedKey: unfollowedFeedKey), SyncShowField.cut)])
                    }
                }
                // What the reader chose to remove of what they marked: each save written
                // off and each bookmark taken away, all under one stamp put past the cut, so
                // they go on every device (the model's `removeMarkedPlan`).
                if let unfollowedFeedKey, !removing.isDisjoint(with: [.saved, .bookmarks]) {
                    var writes: [(SyncFieldRef, SyncWrite)] = []
                    if removing.contains(.saved) {
                        let guids = try syncRows("SELECT guid FROM episodes WHERE show_id = ? AND COALESCE(is_saved, 0) != 0 ORDER BY guid;",
                                                 [.int(showID)]) { self.string(from: $0, column: 0) }
                        for guid in guids {
                            writes.append((SyncFieldRef(.episode(feedKey: unfollowedFeedKey, guid: guid), SyncEpisodeField.saved),
                                           .value(.bool(false))))
                        }
                    }
                    if removing.contains(.bookmarks) {
                        let bookmarks = try syncRows("""
                        SELECT e.guid, m.bookmark_id FROM episode_bookmarks m JOIN episodes e ON e.id = m.episode_id
                        WHERE e.show_id = ? ORDER BY e.guid, m.bookmark_id;
                        """, [.int(showID)]) { (self.string(from: $0, column: 0), self.string(from: $0, column: 1)) }
                        for (guid, id) in bookmarks {
                            writes.append((SyncFieldRef(.episode(feedKey: unfollowedFeedKey, guid: guid), SyncBookmarkField.prefix + id),
                                           .value(.null)))
                        }
                    }
                    if !writes.isEmpty {
                        _ = try writeSyncFields(writes, past: [SyncFieldRef(.show(feedKey: unfollowedFeedKey), SyncShowField.cut)])
                    }
                }
                // The lists' episodes of the show added by hand, let go where the reader chose
                // so: not taken out, so nothing says so when the show comes back. In each
                // list's own write, with its pick.
                if removing.contains(.listEpisodes) {
                    let lists = try syncRows("""
                    SELECT DISTINCT m.list_id FROM episode_list_members m JOIN episodes e ON e.id = m.episode_id
                    WHERE e.show_id = ? AND m.disposition != 'excluded';
                    """, [.int(showID)]) { sqlite3_column_int64($0, 0) }
                    try syncRun("""
                    DELETE FROM episode_list_members WHERE disposition != 'excluded'
                      AND episode_id IN (SELECT id FROM episodes WHERE show_id = ?);
                    """, [.int(showID)])
                    for list in lists {
                        try syncRun("UPDATE episode_lists SET updated_at = ? WHERE id = ?;", [.double(Date().timeIntervalSince1970), .int(list)])
                    }
                }
                // Downloads are this device's: every one of the show's goes where asked.
                if removing.contains(.downloads) {
                    files += try syncRows("""
                    SELECT d.local_filename FROM episode_downloads d JOIN episodes e ON e.id = d.episode_id WHERE e.show_id = ?;
                    """, [.int(showID)]) { self.string(from: $0, column: 0) }
                    try syncRun("DELETE FROM episode_downloads WHERE episode_id IN (SELECT id FROM episodes WHERE show_id = ?);", [.int(showID)])
                    try syncRun("DELETE FROM auto_download_marks WHERE episode_id IN (SELECT id FROM episodes WHERE show_id = ?);", [.int(showID)])
                }
                // What stays is drawn from its `snap` on a device that never had the show: one
                // for each episode the reader marked that has none yet, after the show's and the
                // episodes' writes and before the lists'. Not when following.
                if !followingSync, let unfollowedFeedKey {
                    var snaps: [(SyncFieldRef, SyncWrite)] = []
                    for episode in try unfollowedGroupEpisodes(showID: showID) {
                        let element = Self.syncListElement(feedKey: unfollowedFeedKey, guid: episode.guid)
                        let ref = SyncFieldRef(.episode(feedKey: unfollowedFeedKey, guid: episode.guid), SyncListField.snapshot)
                        if try syncField(ref.record, ref.field) == nil, let snap = try librarySyncSnapshot(element: element) {
                            snaps.append((ref, .value(snap)))
                        }
                    }
                    if !snaps.isEmpty { _ = try writeSyncFields(snaps) }
                }
                // A list limited to shows that had it picks it under Unfollowed Shows. Its place
                // among a list's chosen shows and its episodes taken out by hand stay in the
                // list's fields, which the tables can't show until it is followed again.
                if !followingSync { try pickUnfollowed(showID: showID) }
                try syncRun("DELETE FROM episode_list_shows WHERE show_id = ?;", [.int(showID)])
                // And an episode taken out of a list has no row saying so while its show is
                // unfollowed: the list's field keeps it.
                try syncRun("""
                DELETE FROM episode_list_members WHERE disposition = 'excluded'
                  AND episode_id IN (SELECT id FROM episodes WHERE show_id = ?);
                """, [.int(showID)])
                // The show's own rule goes with its follow; a list's rule is the list's.
                try syncRun("DELETE FROM auto_download_rules WHERE show_id = ?;", [.int(showID)])
                try syncRun("UPDATE shows SET feed_failed_since = NULL WHERE id = ?;", [.int(showID)])
                try setFollowed(showID: showID, false)
                // The show's episodes read as the cut has them.
                if let unfollowedFeedKey { try projectSyncRecords([.show(feedKey: unfollowedFeedKey)]) }
            }
            // Every write of the unfollow made, the lists' too: what is stamped past this
            // was written since, and a restore of the entry leaves it.
            if let deletedEntry { try markRecentlyDeletedThrough(deletedEntry) }
            // After the lists' fields are written: a member let go is written as let go
            // only while its episode still has a row.
            return files + (try pruneUnfollowedEpisodes(showID: showID))
          }
        }
    }

    /// Followed again: the sessions kept when the show was unfollowed go back onto its
    /// episodes. One whose episode has left the feed stays kept.
    func adoptKeptListeningSessions(feedURL: String) throws {
        let feedKey = FeedIdentity.key(for: feedURL)
        var keptFeeds: [String] = []
        var feedsStatement: OpaquePointer?
        try prepare(sql: "SELECT DISTINCT feed_url FROM listen_sessions_kept;", into: &feedsStatement)
        defer { sqlite3_finalize(feedsStatement) }
        while try nextRow(feedsStatement) {
            let kept = string(from: feedsStatement, column: 0)
            if FeedIdentity.key(for: kept) == feedKey { keptFeeds.append(kept) }
        }
        guard !keptFeeds.isEmpty, let showID = try existingShowID(forFeedURL: feedURL) else { return }

        try inTransaction {
            for kept in keptFeeds {
                let moveSQL = """
                INSERT INTO listen_sessions (
                    episode_id, started_at, ended_at, listened_seconds, was_completion,
                    forward_skip_count, backward_skip_count, heard_ranges
                )
                SELECT e.id, k.started_at, k.ended_at, k.listened_seconds, k.was_completion,
                       k.forward_skip_count, k.backward_skip_count, k.heard_ranges
                FROM listen_sessions_kept k
                JOIN episodes e ON e.show_id = ? AND e.guid = k.episode_guid
                WHERE k.feed_url = ?;
                """
                var moveStatement: OpaquePointer?
                try prepare(sql: moveSQL, into: &moveStatement)
                defer { sqlite3_finalize(moveStatement) }
                sqlite3_bind_int64(moveStatement, 1, showID)
                bind(text: kept, to: moveStatement, at: 2)
                try stepDone(moveStatement)

                let dropSQL = """
                DELETE FROM listen_sessions_kept
                WHERE feed_url = ? AND episode_guid IN (SELECT guid FROM episodes WHERE show_id = ?);
                """
                var dropStatement: OpaquePointer?
                try prepare(sql: dropSQL, into: &dropStatement)
                defer { sqlite3_finalize(dropStatement) }
                bind(text: kept, to: dropStatement, at: 1)
                sqlite3_bind_int64(dropStatement, 2, showID)
                try stepDone(dropStatement)
            }
        }
    }

    private func episodeTitlesAndDates(showID: Int64) throws -> [String: (id: Int64, title: String, date: Date)] {
        var statement: OpaquePointer?
        try prepare(sql: "SELECT guid, id, title, published_at FROM episodes WHERE show_id = ?;", into: &statement)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, showID)
        var found: [String: (id: Int64, title: String, date: Date)] = [:]
        while try nextRow(statement) {
            found[string(from: statement, column: 0)] = (
                id: sqlite3_column_int64(statement, 1),
                title: string(from: statement, column: 2),
                date: date(from: statement, column: 3)
            )
        }
        return found
    }

    /// The most changed episodes one refresh of a show logs: a feed that redates its whole
    /// archive would otherwise fill the log.
    private static let changedEpisodesLogged = 5

    /// Notes in the Activity log each episode whose title, or whose date by a day or more, the
    /// feed has changed: the new word replaced the old with no trace.
    private func logChangedEpisodes(
        in feed: ParsedFeed,
        before: [String: (id: Int64, title: String, date: Date)],
        showID: Int64
    ) {
        guard !before.isEmpty else { return }
        var logged = 0
        for episode in feed.episodes {
            guard logged < Self.changedEpisodesLogged else { return }
            guard let was = before[episode.guid] else { continue }
            let titleChanged = was.title.trimmingCharacters(in: .whitespacesAndNewlines)
                != episode.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let dateChanged = abs(was.date.timeIntervalSince(episode.publishedAt)) >= 86_400
            guard titleChanged || dateChanged else { continue }
            try? recordActivity(
                .episodeChanged(titleWas: titleChanged ? was.title : nil, dateWas: dateChanged ? was.date : nil),
                showID: showID,
                episodeID: was.id,
                subject: episode.title
            )
            logged += 1
        }
    }

    func upsertShow(feedURL: String, feed: ParsedFeed) throws -> Int64 {
        if let existingID = try existingShowID(forFeedURL: feedURL) {
            try invalidateSearchIndexIfShowRenamed(showID: existingID, newTitle: feed.title)
            let updateSQL = """
            UPDATE shows
            SET title = ?, author = ?, summary = ?, artwork_url = ?, website_url = ?, is_serial = ?,
                feed_extras = ?, podcast_guid = COALESCE(?, podcast_guid)
            WHERE id = ?;
            """
            var updateStatement: OpaquePointer?
            try prepare(sql: updateSQL, into: &updateStatement)
            defer { sqlite3_finalize(updateStatement) }

            bind(text: feed.title, to: updateStatement, at: 1)
            bind(text: feed.author, to: updateStatement, at: 2)
            bind(text: feed.summary, to: updateStatement, at: 3)
            bind(text: feed.artworkURL, to: updateStatement, at: 4)
            bind(text: feed.websiteURL, to: updateStatement, at: 5)
            sqlite3_bind_int(updateStatement, 6, feed.isSerial ? 1 : 0)
            bind(text: FeedExtrasCoding.column(feed.extras), to: updateStatement, at: 7)
            bind(text: feed.podcastGUID, to: updateStatement, at: 8)
            sqlite3_bind_int64(updateStatement, 9, existingID)

            try stepDone(updateStatement)
            return existingID
        }

        let insertSQL = """
        INSERT INTO shows (feed_url, title, author, summary, artwork_url, added_at, website_url, is_serial, feed_extras, podcast_guid, id)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var insertStatement: OpaquePointer?
        try prepare(sql: insertSQL, into: &insertStatement)
        defer { sqlite3_finalize(insertStatement) }

        bind(text: feedURL, to: insertStatement, at: 1)
        bind(text: feed.title, to: insertStatement, at: 2)
        bind(text: feed.author, to: insertStatement, at: 3)
        bind(text: feed.summary, to: insertStatement, at: 4)
        bind(text: feed.artworkURL, to: insertStatement, at: 5)
        sqlite3_bind_double(insertStatement, 6, Date().timeIntervalSince1970)
        bind(text: feed.websiteURL, to: insertStatement, at: 7)
        sqlite3_bind_int(insertStatement, 8, feed.isSerial ? 1 : 0)
        bind(text: FeedExtrasCoding.column(feed.extras), to: insertStatement, at: 9)
        bind(text: feed.podcastGUID, to: insertStatement, at: 10)
        // The id it had before it was let go, if it was.
        if let retired = try retiredShowID(feedURL: feedURL) {
            sqlite3_bind_int64(insertStatement, 11, retired)
        } else {
            sqlite3_bind_null(insertStatement, 11)
        }

        try stepDone(insertStatement)
        return sqlite3_last_insert_rowid(db)
    }

    func existingShowID(forFeedURL feedURL: String) throws -> Int64? {
        let sql = "SELECT id FROM shows WHERE feed_url = ? LIMIT 1;"

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        bind(text: feedURL, to: statement, at: 1)

        if try nextRow(statement) {
            return sqlite3_column_int64(statement, 0)
        }

        // The same feed under a different spelling (http for https, a trailing slash) is the
        // same show: matched on `FeedIdentity`, so it refreshes rather than duplicating. A
        // library is a few hundred shows at most, so comparing in Swift is cheap.
        let key = FeedIdentity.key(for: feedURL)
        let allSQL = "SELECT id, feed_url FROM shows;"
        var allStatement: OpaquePointer?
        try prepare(sql: allSQL, into: &allStatement)
        defer { sqlite3_finalize(allStatement) }

        while try nextRow(allStatement) {
            if FeedIdentity.key(for: string(from: allStatement, column: 1)) == key {
                return sqlite3_column_int64(allStatement, 0)
            }
        }
        return nil
    }

    /// Moves a GUID-less episode stored under its old identifier (`audioURL|epochSeconds`) to its
    /// current one, so the refresh updates that row — keeping its listening history, downloads and
    /// list memberships — rather than adding the episode again beside it.
    private func showHasGUIDsNamedByAudio(showID: Int64) throws -> Bool {
        var statement: OpaquePointer?
        try prepare(sql: "SELECT 1 FROM episodes WHERE show_id = ? AND instr(guid, '#') > 0 LIMIT 1;", into: &statement)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, showID)
        return try nextRow(statement)
    }

    /// Renames an episode's row from its GUID's other spelling (`ParsedEpisode.alternateGUID`),
    /// so its position, save and list memberships stay with it. With `audioURL`, only a row
    /// with that audio is taken.
    func adoptAlternateGUID(showID: Int64, from alternate: String, to guid: String, audioURL: String?) throws {
        let sql = """
        UPDATE episodes SET guid = ?
        WHERE show_id = ? AND guid = ? AND (? IS NULL OR audio_url = ?)
          AND NOT EXISTS (SELECT 1 FROM episodes WHERE show_id = ? AND guid = ?);
        """
        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        bind(text: guid, to: statement, at: 1)
        sqlite3_bind_int64(statement, 2, showID)
        bind(text: alternate, to: statement, at: 3)
        if let audioURL {
            bind(text: audioURL, to: statement, at: 4)
            bind(text: audioURL, to: statement, at: 5)
        } else {
            sqlite3_bind_null(statement, 4)
            sqlite3_bind_null(statement, 5)
        }
        sqlite3_bind_int64(statement, 6, showID)
        bind(text: guid, to: statement, at: 7)
        try stepDone(statement)
        if sqlite3_changes(db) > 0 { try carrySyncFactsAfterGUIDChange(showID: showID, from: alternate, to: guid) }
    }

    /// Sync keys an episode's facts by its GUID: a row renamed carries them to its new name.
    private func carrySyncFactsAfterGUIDChange(showID: Int64, from oldGUID: String, to newGUID: String) throws {
        guard let feedURL = try feedURL(forShowID: showID) else { return }
        let feedKey = FeedIdentity.key(for: feedURL)
        try carrySyncEpisodeFacts(feedKey: feedKey, from: oldGUID, to: newGUID)
        try projectSyncRecords([.episode(feedKey: feedKey, guid: newGUID)])
    }

    func adoptLegacyGUID(showID: Int64, prefix: String, guid: String) throws {
        let oldGUID = try syncRows(
            "SELECT guid FROM episodes WHERE show_id = ? AND substr(guid, 1, length(?)) = ? ORDER BY id LIMIT 1;",
            [.int(showID), .text(prefix), .text(prefix)]
        ) { string(from: $0, column: 0) }.first
        let sql = """
        UPDATE episodes SET guid = ?
        WHERE id = (
            SELECT id FROM episodes
            WHERE show_id = ? AND substr(guid, 1, length(?)) = ?
            ORDER BY id
            LIMIT 1
        )
        AND NOT EXISTS (SELECT 1 FROM episodes WHERE show_id = ? AND guid = ?);
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        bind(text: guid, to: statement, at: 1)
        sqlite3_bind_int64(statement, 2, showID)
        bind(text: prefix, to: statement, at: 3)
        bind(text: prefix, to: statement, at: 4)
        sqlite3_bind_int64(statement, 5, showID)
        bind(text: guid, to: statement, at: 6)
        try stepDone(statement)
        if sqlite3_changes(db) > 0, let oldGUID {
            try carrySyncFactsAfterGUIDChange(showID: showID, from: oldGUID, to: guid)
        }
    }

    func upsertEpisode(showID: Int64, episode: ParsedEpisode) throws {
        let sql = """
        INSERT INTO episodes (show_id, guid, title, description, audio_url, published_at, duration, artwork_url, link_url, chapters_url, transcript_url, transcript_type, added_at, season, season_name, episode_number, episode_type, feed_extras, id, feed_duration, enclosure_bytes)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, \(Self.retiredEpisodeIDSQL), ?7, ?20)
        ON CONFLICT(show_id, guid)
        DO UPDATE SET
            -- Re-index for search only when the searchable text changed, so a refresh that
            -- brings nothing new leaves the index alone.
            search_index_version = CASE
                WHEN episodes.title IS NOT excluded.title
                    OR COALESCE(episodes.description, '') IS NOT COALESCE(excluded.description, '')
                    OR episodes.feed_extras IS NOT excluded.feed_extras
                THEN 0
                ELSE episodes.search_index_version
            END,
            title = excluded.title,
            description = excluded.description,
            audio_url = excluded.audio_url,
            published_at = excluded.published_at,
            duration = CASE
                WHEN episodes.duration_measured = 1 AND episodes.duration > 0 THEN episodes.duration
                WHEN excluded.duration IS NOT NULL AND excluded.duration > 0 THEN excluded.duration
                ELSE episodes.duration
            END,
            -- The feed's own figure, whatever was measured: what filters and sorts read, so a
            -- list reads alike on every device.
            feed_duration = excluded.feed_duration,
            enclosure_bytes = excluded.enclosure_bytes,
            artwork_url = excluded.artwork_url,
            link_url = excluded.link_url,
            chapters_url = excluded.chapters_url,
            transcript_url = excluded.transcript_url,
            transcript_type = excluded.transcript_type,
            season = excluded.season,
            season_name = excluded.season_name,
            episode_number = excluded.episode_number,
            episode_type = excluded.episode_type,
            feed_extras = excluded.feed_extras,
            -- Listed again, so not (or no longer) pulled: a re-release under the same GUID.
            removed_from_feed_at = NULL;
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int64(statement, 1, showID)
        bind(text: episode.guid, to: statement, at: 2)
        bind(text: episode.title, to: statement, at: 3)
        bind(text: episode.description, to: statement, at: 4)
        bind(text: episode.audioURL, to: statement, at: 5)
        sqlite3_bind_double(statement, 6, episode.publishedAt.timeIntervalSince1970)

        // A length of zero or less is no length, as a row made from a snapshot stores it: kept as
        // 0 here and none there, two devices ordered the episode differently.
        if let duration = episode.duration, duration > 0 {
            sqlite3_bind_double(statement, 7, duration)
        } else {
            sqlite3_bind_null(statement, 7)
        }

        bind(text: episode.artworkURL, to: statement, at: 8)
        bind(text: episode.linkURL, to: statement, at: 9)
        bind(text: episode.chaptersURL, to: statement, at: 10)
        bind(text: episode.transcript?.url, to: statement, at: 11)
        bind(text: episode.transcript?.type, to: statement, at: 12)
        // When this library first saw it; an update leaves it as it was.
        sqlite3_bind_double(statement, 13, Date().timeIntervalSince1970)
        bind(optionalInt: episode.numbering.season, to: statement, at: 14)
        bind(text: episode.numbering.seasonName, to: statement, at: 15)
        bind(optionalInt: episode.numbering.episode, to: statement, at: 16)
        bind(text: episode.numbering.kind?.rawValue, to: statement, at: 17)
        bind(text: FeedExtrasCoding.column(episode.extras), to: statement, at: 18)
        bind(text: Self.retiredEpisodeKey(showID: showID, guid: episode.guid), to: statement, at: 19)
        if let bytes = episode.audioByteCount {
            sqlite3_bind_int64(statement, 20, bytes)
        } else {
            sqlite3_bind_null(statement, 20)
        }

        try stepDone(statement)

    }

    // MARK: - Episodes pulled from the feed

    /// Marks the show's episodes the feed no longer lists as removed by the publisher — the
    /// accidental early release that gets taken down, say — so the app can explain a dead link
    /// instead of reporting a missing file, and warn before a download of one is deleted.
    ///
    /// Many feeds list only their most recent episodes, so older ones drop off without being
    /// pulled. Only episodes inside the window the feed covers count: there a missing episode was
    /// taken down; outside it, it just aged out (see `listedWindowStart`). An empty feed marks
    /// nothing, since that's far more likely a broken fetch than everything pulled.
    func markEpisodesRemovedFromFeed(showID: Int64, feed: ParsedFeed) throws {
        guard let windowStart = Self.listedWindowStart(feed.episodes.map(\.publishedAt)) else { return }
        let listedGUIDs = Set(feed.episodes.map(\.guid))

        let candidatesSQL = """
        SELECT id, guid FROM episodes
        WHERE show_id = ? AND removed_from_feed_at IS NULL AND published_at >= ?;
        """
        var candidates: OpaquePointer?
        try prepare(sql: candidatesSQL, into: &candidates)
        defer { sqlite3_finalize(candidates) }
        sqlite3_bind_int64(candidates, 1, showID)
        sqlite3_bind_double(candidates, 2, windowStart.timeIntervalSince1970)

        var removedIDs: [Int64] = []
        while try nextRow(candidates) {
            let guid = sqlite3_column_text(candidates, 1).map { String(cString: $0) } ?? ""
            if !listedGUIDs.contains(guid) {
                removedIDs.append(sqlite3_column_int64(candidates, 0))
            }
        }
        guard !removedIDs.isEmpty else { return }

        let markSQL = "UPDATE episodes SET removed_from_feed_at = ? WHERE id = ?;"
        var mark: OpaquePointer?
        try prepare(sql: markSQL, into: &mark)
        defer { sqlite3_finalize(mark) }
        let now = Date().timeIntervalSince1970
        for id in removedIDs {
            sqlite3_reset(mark)
            sqlite3_bind_double(mark, 1, now)
            sqlite3_bind_int64(mark, 2, id)
            try stepDone(mark)
        }
    }

    /// The start of the run of recent episodes a feed lists: the oldest date reached walking back
    /// from the newest before an unusually long gap. Feeds that keep only their latest episodes
    /// often bookmark a trailer or a few evergreen episodes from years back; counting from those would
    /// stretch the window over everything that aged out in between and mark it all as pulled.
    nonisolated static func listedWindowStart(_ dates: [Date]) -> Date? {
        let newestFirst = dates.sorted(by: >)
        guard var start = newestFirst.first else { return nil }
        guard newestFirst.count > 2 else { return newestFirst.last }

        let gaps = zip(newestFirst, newestFirst.dropFirst()).map { $0.timeIntervalSince($1) }
        let medianGap = gaps.sorted()[gaps.count / 2]
        // Ten times the show's usual spacing, and never under a month, so a holiday break or a
        // missed week doesn't cut the window short.
        let breakGap = max(30 * 86_400, medianGap * 10)

        for (date, gap) in zip(newestFirst.dropFirst(), gaps) {
            if gap > breakGap { break }
            start = date
        }
        return start
    }

    /// Whether the publisher has pulled this episode from its feed.
    public func isEpisodeRemovedFromFeed(episodeID: Int64) throws -> Bool {
        let sql = "SELECT removed_from_feed_at IS NOT NULL FROM episodes WHERE id = ? LIMIT 1;"
        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, episodeID)
        guard try nextRow(statement) else { return false }
        return sqlite3_column_int(statement, 0) != 0
    }
}

extension URL {
    /// Whether the address may carry a secret: credentials, a query, which is where most
    /// private feeds put their token, or a path segment that reads as a token rather than a name
    /// (`/private/<uuid>.rss`, `/feeds/<token>`). A public address taken for a private one only
    /// isn't shared, so the rule leans that way.
    public var looksPrivate: Bool {
        user != nil || password != nil || !(query ?? "").isEmpty || pathComponents.contains(where: Self.isOpaqueToken)
    }

    /// 24 hex digits or more, dashes allowed (a UUID, a key), or a run of 24 letters and
    /// digits with both in it (base64). A slug's words are shorter, and a date has no letters.
    static func isOpaqueToken(_ component: String) -> Bool {
        let stem = (component as NSString).deletingPathExtension
        let isHex = { (c: Character) in c.isASCII && c.isHexDigit }
        if stem.filter(isHex).count >= 24, stem.allSatisfy({ isHex($0) || $0 == "-" }) {
            return true
        }
        let runs = stem.split { !($0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "=" || $0 == "+")) }
        return runs.contains { run in
            run.count >= 24 && run.contains(where: \.isNumber) && run.contains(where: \.isLetter)
        }
    }
}
