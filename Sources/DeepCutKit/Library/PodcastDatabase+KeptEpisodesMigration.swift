// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// A library from before an unfollowed show's kept episodes were rows held them in tables
/// of their own: where an audition was left and its saved mark (`preview_progress`), what a
/// list held (`saved_episodes`, `episode_list_saved_members`), downloads
/// (`outside_downloads`, `auto_download_held_marks`) and what was up next
/// (`play_queue_episodes`). Once, each becomes a row (`keepEpisode`) with what was kept of
/// it; then the tables are dropped. No library makes them any more.
extension PodcastDatabase {
    nonisolated static let retiredKeptTables = [
        "preview_progress", "saved_episodes", "episode_list_saved_members",
        "outside_downloads", "play_queue_episodes", "auto_download_held_marks"
    ]

    private func tableExists(_ name: String) throws -> Bool {
        try !syncRows("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?;", [.text(name)]) { _ in true }.isEmpty
    }

    /// Whether the old tables have been carried over (`migrateKeptEpisodesToRows`).
    func keptEpisodesAreRows() throws -> Bool {
        try !syncRows("SELECT 1 FROM \(PodcastDatabase.syncStateTable) WHERE key = 'keptRows';") { _ in true }.isEmpty
    }

    /// Carries the old tables' episodes over to rows, once. At launch, before anything reads
    /// a list.
    public func migrateKeptEpisodesToRows() throws {
        try carryKeptEpisodesToRows()
        // Carried over, or nothing to carry: the old tables go (their indexes and triggers
        // with them).
        for table in Self.retiredKeptTables where try tableExists(table) {
            try syncRun("DROP TABLE \(table);")
        }
    }

    private func carryKeptEpisodesToRows() throws {
        guard try !keptEpisodesAreRows() else { return }
        // A library with nothing in the old tables (every new one) is left unwritten: asked
        // again at the next launch, which costs a few reads.
        var any = try !syncRows("SELECT 1 FROM play_queue WHERE episode_id < 0 LIMIT 1;") { _ in true }.isEmpty
        for table in ["saved_episodes", "preview_progress", "outside_downloads", "play_queue_episodes", "auto_download_held_marks"]
        where try !any && tableExists(table) {
            any = try !syncRows("SELECT 1 FROM \(table) LIMIT 1;") { _ in true }.isEmpty
        }
        guard any else { return }
        try PodcastDatabase.fillMissingFeedKeys(on: db)
        try inTransaction {
            try withSyncProjecting {
                /// The row of each episode carried over, by the id it was drawn with.
                var rows: [Int64: Int64] = [:]
                func keep(feedURL: String, guid: String, statement: OpaquePointer?, from column: Int32) throws -> Int64 {
                    let drawn = EphemeralPreviewEpisode.make(
                        feedURL: feedURL, guid: guid,
                        title: string(from: statement, column: column),
                        showTitle: optionalString(from: statement, column: column + 5) ?? "",
                        episodeDescription: "",
                        audioURL: string(from: statement, column: column + 1),
                        publishedAt: date(from: statement, column: column + 2),
                        duration: optionalDouble(from: statement, column: column + 3),
                        episodeArtworkURL: optionalString(from: statement, column: column + 4),
                        showArtworkURL: optionalString(from: statement, column: column + 6),
                        resumePosition: 0
                    )
                    let id = try keepEpisode(drawn).id
                    rows[drawn.id] = id
                    return id
                }
                let drawnFrom = "title, audio_url, published_at, duration, artwork_url, show_title, show_artwork_url"

                // What lists held, then each list's members, in the places they had.
                if try tableExists("saved_episodes") {
                    _ = try syncRows("SELECT feed_url, episode_guid, \(drawnFrom) FROM saved_episodes;") { statement in
                        try? keep(feedURL: self.string(from: statement, column: 0), guid: self.string(from: statement, column: 1),
                                  statement: statement, from: 2)
                    }
                    if try tableExists("episode_list_saved_members") {
                        let members = try syncRows("""
                        SELECT m.list_id, s.feed_url, m.episode_guid, m.disposition, m.position
                        FROM episode_list_saved_members m
                        JOIN saved_episodes s ON s.feed_key = m.feed_key AND s.episode_guid = m.episode_guid
                        JOIN episode_lists l ON l.id = m.list_id;
                        """) { statement in
                            (list: sqlite3_column_int64(statement, 0), feedURL: self.string(from: statement, column: 1),
                             guid: self.string(from: statement, column: 2), disposition: self.string(from: statement, column: 3),
                             position: sqlite3_column_int64(statement, 4))
                        }
                        for member in members {
                            guard let id = try episodeID(feedURL: member.feedURL, episodeGUID: member.guid) else { continue }
                            try syncRun("""
                            INSERT OR IGNORE INTO episode_list_members (list_id, episode_id, disposition, position) VALUES (?, ?, ?, ?);
                            """, [.int(member.list), .int(id), .text(member.disposition == "shown" ? "shown" : "included"),
                                  .int(member.position)])
                        }
                    }
                }

                // Where an audition was left, and its saved mark: its fields already say so, and
                // are projected onto the row as it is made. One that was only started long ago
                // goes at the next prune.
                if try tableExists("preview_progress") {
                    _ = try syncRows("""
                    SELECT feed_url, episode_guid, \(drawnFrom) FROM preview_progress
                    WHERE title IS NOT NULL AND audio_url IS NOT NULL
                      AND (COALESCE(is_bookmarked, 0) != 0 OR is_played != 0 OR position_seconds > 0 OR updated_at > 0);
                    """) { statement in
                        try? keep(feedURL: self.string(from: statement, column: 0), guid: self.string(from: statement, column: 1),
                                  statement: statement, from: 2)
                    }
                }

                // Downloads: the file where it is, its record the row's.
                if try tableExists("outside_downloads") {
                    let downloads = try syncRows("""
                    SELECT feed_url, episode_guid, \(drawnFrom), episode_id, original_audio_url, local_filename, downloaded_at, byte_count
                    FROM outside_downloads WHERE local_filename IS NOT NULL;
                    """) { statement -> (Int64, Int64, String, String, Date, Int64?)? in
                        guard let id = try? keep(feedURL: self.string(from: statement, column: 0),
                                                 guid: self.string(from: statement, column: 1), statement: statement, from: 2)
                        else { return nil }
                        return (sqlite3_column_int64(statement, 9), id,
                                self.optionalString(from: statement, column: 10) ?? self.string(from: statement, column: 3),
                                self.string(from: statement, column: 11), self.date(from: statement, column: 12),
                                sqlite3_column_type(statement, 13) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 13))
                    }
                    for case let (was, id, original, filename, at, bytes)? in downloads {
                        rows[was] = id
                        if try episodeDownloadRecord(episodeID: id) == nil {
                            try saveEpisodeDownload(episodeID: id, originalAudioURL: original, localFilename: filename,
                                                    downloadedAt: at, byteCount: bytes)
                        }
                    }
                }

                // What was up next by hand from outside the library.
                if try tableExists("play_queue_episodes") {
                    _ = try syncRows("SELECT feed_url, episode_guid, \(drawnFrom) FROM play_queue_episodes;") { statement in
                        try? keep(feedURL: self.string(from: statement, column: 0), guid: self.string(from: statement, column: 1),
                                  statement: statement, from: 2)
                    }
                }

                // A rule's mark on a held episode is its row's.
                if try tableExists("auto_download_held_marks") {
                    let marks = try syncRows("SELECT episode_id, skipped FROM auto_download_held_marks;") {
                        (sqlite3_column_int64($0, 0), sqlite3_column_int64($0, 1))
                    }
                    for (was, skipped) in marks {
                        guard let id = rows[was] else { continue }
                        try syncRun("INSERT OR REPLACE INTO auto_download_marks (episode_id, skipped) VALUES (?, ?);",
                                    [.int(id), .int(skipped)])
                    }
                }

                // Up Next's rows under the ids those episodes were drawn with: the hand-picked
                // ones come back from the fields, the list's part is the player's to read again.
                try syncRun("DELETE FROM play_queue WHERE episode_id < 0;")
                try projectSyncLists(nil)
                try projectSyncUpNext()
                try syncRun("INSERT OR REPLACE INTO \(PodcastDatabase.syncStateTable) (key, value) VALUES ('keptRows', 1);")
            }
        }
    }
}

extension PodcastRepository {
    /// At launch: a library from before kept episodes were rows is carried over, and the
    /// episodes of shows that aren't followed that nothing holds any more go, with the
    /// files of any downloads that went with them.
    public func settleKeptEpisodesAtLaunch() async {
        do {
            try await database.migrateKeptEpisodesToRows()
        } catch {
            IndexingLog.log.error("Couldn’t carry kept episodes over to rows: \(error.localizedDescription, privacy: .public)")
        }
        do {
            try await database.projectEpisodesUnderCurrentReadRules()
        } catch {
            IndexingLog.log.error("Couldn’t project episodes under the current read rules: \(error.localizedDescription, privacy: .public)")
        }
        try? await database.purgeRecentlyDeleted()
        for filename in (try? await database.pruneUnfollowedEpisodes()) ?? [] {
            if let url = EpisodeDownloadStorage.localFileURL(filename: filename) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}
