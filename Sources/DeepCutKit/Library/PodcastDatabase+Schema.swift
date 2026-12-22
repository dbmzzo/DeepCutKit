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
    /// Up Next made with a foreign key to `episodes` is set aside, to be made again without
    /// one and filled back in (`restoreMovedPlayQueue`). In two steps, each safe to repeat.
    nonisolated static func movePlayQueueOffEpisodeKey(on db: OpaquePointer) throws {
        guard tableExists("play_queue", in: db) else { return }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "PRAGMA foreign_key_list(play_queue);", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW
        else { return }
        sqlite3_finalize(statement)
        statement = nil
        let part = columnExists("from_source", in: "play_queue", db: db) ? "from_source" : "0"
        try execute(sql: "DROP TABLE IF EXISTS play_queue_moved;", on: db)
        try execute(
            sql: "CREATE TABLE play_queue_moved AS SELECT episode_id, position, \(part) AS from_source FROM play_queue;",
            on: db
        )
        try execute(sql: "DROP TABLE play_queue;", on: db)
    }

    nonisolated static func restoreMovedPlayQueue(on db: OpaquePointer) throws {
        guard tableExists("play_queue_moved", in: db) else { return }
        try execute(
            sql: """
            INSERT OR IGNORE INTO play_queue (episode_id, position, from_source)
            SELECT episode_id, position, from_source FROM play_queue_moved;
            """,
            on: db
        )
        try execute(sql: "DROP TABLE play_queue_moved;", on: db)
    }

    nonisolated static func tableExists(_ table: String, in db: OpaquePointer) -> Bool {
        let sql = "SELECT 1 FROM sqlite_master WHERE type = ? AND name = ? LIMIT 1;"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            return false
        }

        sqlite3_bind_text(statement, 1, "table", -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(statement, 2, table, -1, SQLITE_TRANSIENT)

        return sqlite3_step(statement) == SQLITE_ROW
    }

    nonisolated static func columnExists(_ column: String, in table: String, db: OpaquePointer) -> Bool {
        let sql = "PRAGMA table_info('\(table)');"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            return false
        }

        while sqlite3_step(statement) == SQLITE_ROW {
            guard let name = sqlite3_column_text(statement, 1) else {
                continue
            }

            if String(cString: name).caseInsensitiveCompare(column) == .orderedSame {
                return true
            }
        }

        return false
    }

    /// Brings the schema up to date and applies the library's data fixes, on every launch. That's
    /// deliberate: an older build run on the same library can write rows in an old shape, and
    /// the next launch of this one folds them in again. So every step here has to leave alone
    /// whatever this build writes; a fix that must run only once needs a gate of its own, as the
    /// snapshot backfill has in its column. A stored schema version wouldn't do for these steps:
    /// older builds don't know to lower it, so their rows would never be caught. One-time repairs
    /// are another matter, and are recorded in `PRAGMA user_version` (`completedRepairsVersion`).
    /// `testALaunchLeavesWhatThisBuildWroteAlone` holds every step to this.
    nonisolated static func configureDatabase(
        on db: OpaquePointer,
        progress: ((Double, String) -> Void)? = nil
    ) throws {
        // PRAGMAs must run outside a transaction; schema DDL and column additions are batched.
        let pragmas = [
            // Wait for a lock rather than throwing SQLITE_BUSY. First, so the journal mode, which
            // needs the file's lock, waits too when another process holds it.
            "PRAGMA busy_timeout = 5000;",
            "PRAGMA foreign_keys = ON;",
            "PRAGMA journal_mode = WAL;",
            "PRAGMA synchronous = NORMAL;"
        ]

        var statements = [
            """
            CREATE TABLE IF NOT EXISTS shows (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                feed_url TEXT NOT NULL UNIQUE,
                title TEXT NOT NULL,
                author TEXT,
                summary TEXT,
                artwork_url TEXT,
                added_at REAL NOT NULL
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS episodes (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                show_id INTEGER NOT NULL,
                guid TEXT NOT NULL,
                title TEXT NOT NULL,
                description TEXT,
                audio_url TEXT NOT NULL,
                published_at REAL NOT NULL,
                duration REAL,
                artwork_url TEXT,
                removed_from_feed_at REAL,
                FOREIGN KEY(show_id) REFERENCES shows(id) ON DELETE CASCADE,
                UNIQUE(show_id, guid)
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS listen_states (
                episode_id INTEGER PRIMARY KEY,
                position_seconds REAL NOT NULL DEFAULT 0,
                is_played INTEGER NOT NULL DEFAULT 0,
                play_count INTEGER NOT NULL DEFAULT 0,
                last_played_at REAL,
                FOREIGN KEY(episode_id) REFERENCES episodes(id) ON DELETE CASCADE
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS listen_sessions (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                episode_id INTEGER NOT NULL,
                started_at REAL NOT NULL,
                ended_at REAL NOT NULL,
                listened_seconds REAL NOT NULL,
                was_completion INTEGER NOT NULL DEFAULT 0,
                forward_skip_count INTEGER NOT NULL DEFAULT 0,
                backward_skip_count INTEGER NOT NULL DEFAULT 0,
                FOREIGN KEY(episode_id) REFERENCES episodes(id) ON DELETE CASCADE
            );
            """,
            // Sessions of shows no longer in the library: what was listened to stays in the
            // Listening totals after an unfollow. Named by feed and GUID, with the titles as
            // they were, since there is no episode row left to join; following again moves
            // them back.
            """
            CREATE TABLE IF NOT EXISTS listen_sessions_kept (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                feed_url TEXT NOT NULL,
                episode_guid TEXT NOT NULL,
                show_title TEXT NOT NULL,
                episode_title TEXT NOT NULL,
                started_at REAL NOT NULL,
                ended_at REAL NOT NULL,
                listened_seconds REAL NOT NULL,
                was_completion INTEGER NOT NULL DEFAULT 0,
                forward_skip_count INTEGER NOT NULL DEFAULT 0,
                backward_skip_count INTEGER NOT NULL DEFAULT 0,
                heard_ranges TEXT
            );
            """,
            "CREATE INDEX IF NOT EXISTS idx_sessions_kept_started ON listen_sessions_kept(started_at DESC);",
            "CREATE INDEX IF NOT EXISTS idx_sessions_kept_feed ON listen_sessions_kept(feed_url, episode_guid);",
            // The ids of shows and episodes whose rows were let go (`pruneUnfollowedEpisodes`),
            // given back when the row is made again, so an id names the same show or episode
            // across an unfollow and a follow. A show by its feed key; an episode by its show's
            // id and its GUID (`retiredEpisodeKey`); a deleted list by its sync id
            // (`retireListRowID`); each key kept as a digest (`retiredKey`), so the table holds
            // no feed's address. No row other than its own ever takes such an id, as row ids
            // are never handed out twice.
            """
            CREATE TABLE IF NOT EXISTS retired_row_ids (
                kind TEXT NOT NULL,
                key TEXT NOT NULL,
                id INTEGER NOT NULL,
                PRIMARY KEY(kind, key)
            ) WITHOUT ROWID;
            """,
            """
            CREATE TABLE IF NOT EXISTS hidden_episodes (
                episode_id INTEGER PRIMARY KEY,
                hidden_at REAL NOT NULL,
                FOREIGN KEY(episode_id) REFERENCES episodes(id) ON DELETE CASCADE
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS episode_downloads (
                episode_id INTEGER PRIMARY KEY,
                original_audio_url TEXT NOT NULL,
                local_filename TEXT NOT NULL,
                downloaded_at REAL NOT NULL,
                byte_count INTEGER,
                FOREIGN KEY(episode_id) REFERENCES episodes(id) ON DELETE CASCADE
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS episode_lists (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                title TEXT NOT NULL,
                entity_type TEXT NOT NULL DEFAULT 'episodes',
                show_id INTEGER,
                sort_option TEXT NOT NULL,
                filter_option TEXT NOT NULL,
                hide_played INTEGER NOT NULL DEFAULT 0,
                downloaded_only INTEGER NOT NULL DEFAULT 0,
                saved_only INTEGER NOT NULL DEFAULT 0,
                date_filter TEXT,
                icon TEXT,
                show_hidden INTEGER NOT NULL DEFAULT 0,
                search_text TEXT NOT NULL DEFAULT '',
                keyword_normalized_name TEXT,
                random_seed TEXT,
                is_snapshot INTEGER NOT NULL DEFAULT 0,
                has_show_scope INTEGER NOT NULL DEFAULT 0,
                has_source_scope INTEGER NOT NULL DEFAULT 0,
                display_order INTEGER NOT NULL DEFAULT 0,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                FOREIGN KEY(show_id) REFERENCES shows(id) ON DELETE CASCADE
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS episode_list_shows (
                list_id INTEGER NOT NULL,
                show_id INTEGER NOT NULL,
                PRIMARY KEY(list_id, show_id),
                FOREIGN KEY(list_id) REFERENCES episode_lists(id) ON DELETE CASCADE,
                FOREIGN KEY(show_id) REFERENCES shows(id) ON DELETE CASCADE
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS episode_list_sources (
                parent_list_id INTEGER NOT NULL,
                child_list_id INTEGER NOT NULL,
                PRIMARY KEY(parent_list_id, child_list_id),
                FOREIGN KEY(parent_list_id) REFERENCES episode_lists(id) ON DELETE CASCADE,
                FOREIGN KEY(child_list_id) REFERENCES episode_lists(id) ON DELETE CASCADE
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS episode_list_members (
                list_id INTEGER NOT NULL,
                episode_id INTEGER NOT NULL,
                disposition TEXT NOT NULL,
                position INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY(list_id, episode_id),
                FOREIGN KEY(list_id) REFERENCES episode_lists(id) ON DELETE CASCADE,
                FOREIGN KEY(episode_id) REFERENCES episodes(id) ON DELETE CASCADE
            );
            """,
            // Small library-scoped preferences that should live (and migrate) with the library
            // rather than per-device defaults — e.g. where the built-in All Episodes row sits
            // among the saved lists.
            """
            CREATE TABLE IF NOT EXISTS library_prefs (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            """,
            // What the app did, for Settings → Activity (`PodcastDatabase+ActivityLog`). No
            // foreign keys: an entry outlives the show or episode it was about.
            """
            CREATE TABLE IF NOT EXISTS event_log (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                occurred_at REAL NOT NULL,
                is_problem INTEGER NOT NULL DEFAULT 0,
                payload TEXT NOT NULL,
                subject TEXT,
                show_id INTEGER,
                episode_id INTEGER
            );
            """,
            // A show's and the library's date orders settle a tie by GUID (`sqlOrderClause`).
            "CREATE INDEX IF NOT EXISTS idx_episodes_show_published_guid ON episodes(show_id, published_at DESC, guid DESC);",
            // A backup's list members are found by GUID alone, which UNIQUE(show_id, guid) can't answer.
            "CREATE INDEX IF NOT EXISTS idx_episodes_guid ON episodes(guid);",
            // Library-wide lists (All Episodes, Latest) sort and page on published_at across shows.
            "CREATE INDEX IF NOT EXISTS idx_episodes_published_guid ON episodes(published_at DESC, guid DESC);",
            "CREATE INDEX IF NOT EXISTS idx_episode_list_shows_show ON episode_list_shows(show_id);",
            "CREATE INDEX IF NOT EXISTS idx_episode_list_sources_child ON episode_list_sources(child_list_id);",
            "CREATE INDEX IF NOT EXISTS idx_episode_list_members_episode ON episode_list_members(episode_id);",
            "CREATE INDEX IF NOT EXISTS idx_states_played ON listen_states(is_played, play_count);",
            // Recently Played sorts on the listen time.
            "CREATE INDEX IF NOT EXISTS idx_states_last_played ON listen_states(last_played_at DESC);",
            "CREATE INDEX IF NOT EXISTS idx_sessions_episode_started ON listen_sessions(episode_id, started_at DESC);",
            // The Listening screen reads sessions by date across every episode.
            "CREATE INDEX IF NOT EXISTS idx_sessions_started ON listen_sessions(started_at DESC);",
            "CREATE INDEX IF NOT EXISTS idx_episode_downloads_audio ON episode_downloads(episode_id, original_audio_url);",
            // listen_states.episode_id is an INTEGER PRIMARY KEY, which already has an index of
            // its own; the separate index was pure write overhead.
            "DROP INDEX IF EXISTS idx_states_episode_id;",
            "CREATE INDEX IF NOT EXISTS idx_episode_lists_updated ON episode_lists(updated_at DESC);"
        ]

        // A publisher's transcript, once fetched: its lines as JSON (`[TranscriptCue]`), and the
        // address it came from, so a feed that names another file is fetched again. Goes with
        // its episode. Feed-derived and device-only: not synced, not in backups.
        statements.append(
            """
            CREATE TABLE IF NOT EXISTS episode_transcripts (
                episode_id INTEGER PRIMARY KEY REFERENCES episodes(id) ON DELETE CASCADE,
                source_url TEXT NOT NULL,
                fetched_at REAL NOT NULL,
                is_timed INTEGER NOT NULL,
                cues TEXT NOT NULL
            );
            """
        )

        // Up Next (`PodcastDatabase.queuedEpisodeIDs`): what the player will play, in order.
        // First the episodes put there by hand (`from_source` 0), then the ones that follow in
        // the list or show play began in (1), which the player writes and keeps current. Goes
        // with its episode. This device's own: no sync trigger, not in backups.
        // No foreign key (it once held episodes with no row, by a negative id): an episode's
        // row goes with it by the trigger. A table made with the key is made again without it
        // (`movePlayQueueOffEpisodeKey`).
        statements += [
            """
            CREATE TABLE IF NOT EXISTS play_queue (
                episode_id INTEGER PRIMARY KEY,
                position INTEGER NOT NULL,
                from_source INTEGER NOT NULL DEFAULT 0
            );
            """,
            """
            CREATE TRIGGER IF NOT EXISTS play_queue_episode_gone
            AFTER DELETE ON episodes
            BEGIN DELETE FROM play_queue WHERE episode_id = OLD.id; END;
            """,
        ]
        // Nothing in the queue is finished: an episode leaves it the instant
        // it is, however that comes about (a mark, Mark All, another device's by sync). One
        // queued while finished is marked unplayed first (`enqueue`).
        statements += [
            "DROP TRIGGER IF EXISTS play_queue_finished_update;",
            """
            CREATE TRIGGER play_queue_finished_update
            AFTER UPDATE OF is_played ON listen_states WHEN NEW.is_played != 0
            BEGIN DELETE FROM play_queue WHERE episode_id = NEW.episode_id; END;
            """,
            "DROP TRIGGER IF EXISTS play_queue_finished_insert;",
            """
            CREATE TRIGGER play_queue_finished_insert
            AFTER INSERT ON listen_states WHEN NEW.is_played != 0
            BEGIN DELETE FROM play_queue WHERE episode_id = NEW.episode_id; END;
            """,
            // Any that were finished before the triggers were there, or got past them: the
            // triggers act only when the mark is written, and these marks were already.
            "DELETE FROM play_queue WHERE episode_id IN (SELECT episode_id FROM listen_states WHERE is_played != 0);",
        ]

        statements += PodcastDatabase.autoDownloadSchema
        statements += PodcastDatabase.archiveSchema
        statements += PodcastDatabase.newEpisodeNoticeSchema
        statements += PodcastDatabase.transcriptShowSchema
        statements += PodcastDatabase.recentlyDeletedSchema
        statements += PodcastDatabase.recentlyDeletedListsAndBookmarksSchema

        // After `episodes`, which the full-text index's cleanup trigger watches.
        statements += PodcastDatabase.searchSchemaStatements

        let columnOperations: [(table: String, column: String, alterSQL: String)] = [
            (
                table: "episodes",
                column: "artwork_url",
                alterSQL: "ALTER TABLE episodes ADD COLUMN artwork_url TEXT;"
            ),
            (
                table: "episodes",
                column: "is_saved",
                alterSQL: "ALTER TABLE episodes ADD COLUMN is_saved INTEGER NOT NULL DEFAULT 0;"
            ),
            (
                // When the publisher pulled this episode from the feed (NULL while it's still
                // listed). Set and cleared on each refresh; see `markEpisodesRemovedFromFeed`.
                table: "episodes",
                column: "removed_from_feed_at",
                alterSQL: "ALTER TABLE episodes ADD COLUMN removed_from_feed_at REAL;"
            ),
            (
                // The show's website and each episode's web page, from the feed's `<link>`s:
                // what Share hands out. NULL until a refresh after this column was added.
                table: "shows",
                column: "website_url",
                alterSQL: "ALTER TABLE shows ADD COLUMN website_url TEXT;"
            ),
            (
                table: "episodes",
                column: "link_url",
                alterSQL: "ALTER TABLE episodes ADD COLUMN link_url TEXT;"
            ),
            (
                // Podcasting 2.0 chapters (`<podcast:chapters url>`), read when the audio file
                // carries none of its own.
                table: "episodes",
                column: "chapters_url",
                alterSQL: "ALTER TABLE episodes ADD COLUMN chapters_url TEXT;"
            ),
            (
                // The publisher's transcript (`<podcast:transcript url type>`): the one file of
                // those the item lists that is read, and the type the feed gave it.
                table: "episodes",
                column: "transcript_url",
                alterSQL: "ALTER TABLE episodes ADD COLUMN transcript_url TEXT;"
            ),
            (
                table: "episodes",
                column: "transcript_type",
                alterSQL: "ALTER TABLE episodes ADD COLUMN transcript_type TEXT;"
            ),
            (
                // Which version of the full-text index this episode's entry is at (0 = none).
                // See `PodcastDatabase+Search`.
                table: "episodes",
                column: "search_index_version",
                alterSQL: "ALTER TABLE episodes ADD COLUMN search_index_version INTEGER NOT NULL DEFAULT 0;"
            ),
            (
                // 1 once `duration` holds the length the player measured. Feeds often list
                // a length that excludes inserted ads, so a refresh keeps the measured one.
                table: "episodes",
                column: "duration_measured",
                alterSQL: "ALTER TABLE episodes ADD COLUMN duration_measured INTEGER NOT NULL DEFAULT 0;"
            ),
            (
                // The feed's own length, kept apart from a measured `duration`: filters and
                // sorts read it, so a list reads alike on devices that measured differently.
                table: "episodes",
                column: "feed_duration",
                alterSQL: "ALTER TABLE episodes ADD COLUMN feed_duration REAL;"
            ),
            (
                // How large the feed says the audio is (the enclosure's `length`), written by
                // every refresh: what an archive's size is worked out from before anything is
                // fetched. A fact of the feed: not synced, not in backups.
                table: "episodes",
                column: "enclosure_bytes",
                alterSQL: "ALTER TABLE episodes ADD COLUMN enclosure_bytes INTEGER;"
            ),
            (
                // Where the publisher places the episode (`EpisodeNumbering`): its season
                // (`podcast:season`, `itunes:season`), that season's name, its number and its kind
                // (`itunes:episodeType`). Facts of the feed, filled by every refresh: not synced
                // and not in backups.
                table: "episodes",
                column: "season",
                alterSQL: "ALTER TABLE episodes ADD COLUMN season INTEGER;"
            ),
            (
                table: "episodes",
                column: "season_name",
                alterSQL: "ALTER TABLE episodes ADD COLUMN season_name TEXT;"
            ),
            (
                table: "episodes",
                column: "episode_number",
                alterSQL: "ALTER TABLE episodes ADD COLUMN episode_number INTEGER;"
            ),
            (
                table: "episodes",
                column: "episode_type",
                alterSQL: "ALTER TABLE episodes ADD COLUMN episode_type TEXT;"
            ),
            (
                // Podcasting 2.0's people and funding of the episode, as `EpisodeFeedExtras`
                // JSON (NULL for none); on a show, its people, funding, update frequency and
                // podroll as `ShowFeedExtras`. Facts of the
                // feed, written whole by every refresh: not synced and not in backups.
                table: "episodes",
                column: "feed_extras",
                alterSQL: "ALTER TABLE episodes ADD COLUMN feed_extras TEXT;"
            ),
            (
                table: "shows",
                column: "feed_extras",
                alterSQL: "ALTER TABLE shows ADD COLUMN feed_extras TEXT;"
            ),
            (
                // The channel's `<podcast:guid>`: the show's own identity, whatever its address.
                // A fact of the feed.
                table: "shows",
                column: "podcast_guid",
                alterSQL: "ALTER TABLE shows ADD COLUMN podcast_guid TEXT;"
            ),
            (
                // Where the feed is fetched from once it has moved (`<itunes:new-feed-url>`,
                // checked first). The show's identity stays `feed_url`, which names its sync
                // records. This device's: not synced and not in backups.
                table: "shows",
                column: "moved_to_url",
                alterSQL: "ALTER TABLE shows ADD COLUMN moved_to_url TEXT;"
            ),
            (
                // The channel's `<itunes:type>serial</itunes:type>`: a show meant to be heard
                // first episode first, whose page opens in Episode Order. A fact of the feed.
                table: "shows",
                column: "is_serial",
                alterSQL: "ALTER TABLE shows ADD COLUMN is_serial INTEGER NOT NULL DEFAULT 0;"
            ),
            (
                // When this library first saw the episode, which a refresh's new episodes are
                // told by (`episodeIDs(addedSince:)`). Set on insert and never changed; the
                // episodes already here when it was added are given their publish date. This
                // device's own: not synced and not in backups.
                table: "episodes",
                column: "added_at",
                alterSQL: "ALTER TABLE episodes ADD COLUMN added_at REAL;"
            ),
            (
                // When the show's feed last answered a refresh, changed or not. NULL until one.
                table: "shows",
                column: "last_refreshed_at",
                alterSQL: "ALTER TABLE shows ADD COLUMN last_refreshed_at REAL;"
            ),
            (
                table: "listen_sessions",
                column: "forward_skip_count",
                alterSQL: "ALTER TABLE listen_sessions ADD COLUMN forward_skip_count INTEGER NOT NULL DEFAULT 0;"
            ),
            (
                table: "listen_sessions",
                column: "backward_skip_count",
                alterSQL: "ALTER TABLE listen_sessions ADD COLUMN backward_skip_count INTEGER NOT NULL DEFAULT 0;"
            ),
            (
                // Where in the episode the session played, as `HeardRange.encode` text.
                // NULL for sessions recorded before this column existed.
                table: "listen_sessions",
                column: "heard_ranges",
                alterSQL: "ALTER TABLE listen_sessions ADD COLUMN heard_ranges TEXT;"
            ),
            (
                table: "episode_lists",
                column: "length_filter",
                alterSQL: "ALTER TABLE episode_lists ADD COLUMN length_filter TEXT;"
            ),
            // A list that keeps only the episodes in the player's queue.
            (
                table: "episode_lists",
                column: "queued_only",
                alterSQL: "ALTER TABLE episode_lists ADD COLUMN queued_only INTEGER NOT NULL DEFAULT 0;"
            ),
            // A table made before this column existed.
            (
                table: "play_queue",
                column: "from_source",
                alterSQL: "ALTER TABLE play_queue ADD COLUMN from_source INTEGER NOT NULL DEFAULT 0;"
            ),
            // Stored names below keep "subscribed"/"unsubscribed", from when following was called
            // subscribing; they never change.
            // A Listened list that leaves out what was played from shows not followed.
            // Unfollowed Episodes as one of the list's shows.
            (
                table: "episode_lists",
                column: "includes_unsubscribed",
                alterSQL: "ALTER TABLE episode_lists ADD COLUMN includes_unsubscribed INTEGER NOT NULL DEFAULT 0;"
            ),
            // The unfollowed shows picked one by one, a feed key a line.
            (
                table: "episode_lists",
                column: "unsubscribed_shows",
                alterSQL: "ALTER TABLE episode_lists ADD COLUMN unsubscribed_shows TEXT NOT NULL DEFAULT '';"
            ),
            (
                table: "episode_lists",
                column: "subscribed_only",
                alterSQL: "ALTER TABLE episode_lists ADD COLUMN subscribed_only INTEGER NOT NULL DEFAULT 0;"
            ),
            // How many of the list's first episodes the library shows under its name.
            (
                table: "episode_lists",
                column: "library_preview",
                alterSQL: "ALTER TABLE episode_lists ADD COLUMN library_preview INTEGER NOT NULL DEFAULT 0;"
            ),
            // Whether the library shows that preview as a band of covers, not rows.
            (
                table: "episode_lists",
                column: "library_covers",
                alterSQL: "ALTER TABLE episode_lists ADD COLUMN library_covers INTEGER NOT NULL DEFAULT 0;"
            ),
            // Collapse Finished, once the reader has set it: NULL is the list's default.
            (
                table: "episode_lists",
                column: "library_collapses_finished",
                alterSQL: "ALTER TABLE episode_lists ADD COLUMN library_collapses_finished INTEGER;"
            ),
            // Has Transcript: keep only episodes whose feed names a transcript; a switch like
            // `saved_only`.
            (
                table: "episode_lists",
                column: "transcript_only",
                alterSQL: "ALTER TABLE episode_lists ADD COLUMN transcript_only INTEGER NOT NULL DEFAULT 0;"
            ),
            // Whether the show is followed. A show the reader has kept something of without
            // following has a row too, with this off: it isn't refreshed, isn't among the
            // Shows, and its episodes are in a list only where the list holds them.
            (
                table: "shows",
                column: "is_subscribed",
                alterSQL: "ALTER TABLE shows ADD COLUMN is_subscribed INTEGER NOT NULL DEFAULT 1;"
            ),
            // Has Bookmarks: keep only episodes with a bookmark kept in them; a switch like
            // `saved_only`.
            (
                table: "episode_lists",
                column: "bookmarks_only",
                alterSQL: "ALTER TABLE episode_lists ADD COLUMN bookmarks_only INTEGER NOT NULL DEFAULT 0;"
            ),
            // Has Seasons: keep only episodes the feed places in a season; a switch like `bookmarks_only`.
            (
                table: "episode_lists",
                column: "seasons_only",
                alterSQL: "ALTER TABLE episode_lists ADD COLUMN seasons_only INTEGER NOT NULL DEFAULT 0;"
            ),
            // One season, by number, of each of the list's shows; NULL for every season.
            (
                table: "episode_lists",
                column: "season",
                alterSQL: "ALTER TABLE episode_lists ADD COLUMN season INTEGER;"
            ),
            // The group a list stands in on the root, by the group's id; NULL or '' for none.
            // A group removed elsewhere reads as none (`ListGroup.resolve`).
            (
                table: "episode_lists",
                column: "list_group",
                alterSQL: "ALTER TABLE episode_lists ADD COLUMN list_group TEXT;"
            ),
            // Since when the show's feed has failed to refresh; NULL once a refresh succeeds.
            (
                table: "shows",
                column: "feed_failed_since",
                alterSQL: "ALTER TABLE shows ADD COLUMN feed_failed_since REAL;"
            ),
            // When `is_played` last changed, kept by a trigger. Sync merges played by its own
            // latest change, so a position saved later on another device can't undo it.
            (
                table: "listen_states",
                column: "played_changed_at",
                alterSQL: "ALTER TABLE listen_states ADD COLUMN played_changed_at REAL;"
            ),
            (
                table: "episode_lists",
                column: "entity_type",
                alterSQL: "ALTER TABLE episode_lists ADD COLUMN entity_type TEXT NOT NULL DEFAULT 'episodes';"
            ),
            (
                table: "episode_lists",
                column: "display_order",
                alterSQL: "ALTER TABLE episode_lists ADD COLUMN display_order INTEGER NOT NULL DEFAULT 0;"
            ),
            (
                // Keyword lists' predicate, from when lists could be built on the keyword index.
                // Only read once more, by `convertKeywordListsToTextSearches`; kept so that
                // migration has a column to read on every install.
                table: "episode_lists",
                column: "keyword_normalized_name",
                alterSQL: "ALTER TABLE episode_lists ADD COLUMN keyword_normalized_name TEXT;"
            ),
            (
                // Marks a list whose contents are only its frozen members (a saved related/
                // ranked snapshot). A library-wide query list carries no show scope either, so
                // without this flag the two look identical and an exclusion on a library-wide
                // list resolves its base to nothing. Backfilled below.
                table: "episode_lists",
                column: "is_snapshot",
                alterSQL: "ALTER TABLE episode_lists ADD COLUMN is_snapshot INTEGER NOT NULL DEFAULT 0;"
            ),
            (
                // Whether the list is limited to chosen shows, kept apart from its scope rows:
                // those cascade away when a show is unfollowed, and a list whose shows are all
                // gone must stay limited to none rather than read as every show. Backfilled below.
                table: "episode_lists",
                column: "has_show_scope",
                alterSQL: "ALTER TABLE episode_lists ADD COLUMN has_show_scope INTEGER NOT NULL DEFAULT 0;"
            ),
            (
                // Whether the list is drawn from source lists, kept apart from its source rows:
                // those cascade away when a source list is deleted, and a list left with no
                // sources must hold nothing rather than read as every episode. Backfilled below.
                table: "episode_lists",
                column: "has_source_scope",
                alterSQL: "ALTER TABLE episode_lists ADD COLUMN has_source_scope INTEGER NOT NULL DEFAULT 0;"
            ),
            (
                // Download state split out of the filter choice into its own switch. Legacy
                // rows are folded into it below; `hide_played` is left in place (always 0
                // from here on) so a downgraded build still reads a valid row.
                table: "episode_lists",
                column: "downloaded_only",
                alterSQL: "ALTER TABLE episode_lists ADD COLUMN downloaded_only INTEGER NOT NULL DEFAULT 0;"
            ),
            (
                // Keep only saved (favorite) episodes; a switch like `downloaded_only`.
                table: "episode_lists",
                column: "saved_only",
                alterSQL: "ALTER TABLE episode_lists ADD COLUMN saved_only INTEGER NOT NULL DEFAULT 0;"
            ),
            (
                // The publish-date filter as `EpisodeDateFilter.storageString` JSON; NULL is Any,
                // so existing rows (and rows a build without date filters writes) keep every date.
                table: "episode_lists",
                column: "date_filter",
                alterSQL: "ALTER TABLE episode_lists ADD COLUMN date_filter TEXT;"
            ),
            (
                // The list's own icon as `ListIcon.storageString`; NULL is its default, so existing
                // rows (and rows a build without icons writes) keep the icon they had.
                table: "episode_lists",
                column: "icon",
                alterSQL: "ALTER TABLE episode_lists ADD COLUMN icon TEXT;"
            ),
            (
                // What the last full fetch of the feed saw (see `FeedFreshness`), so a refresh can
                // skip a feed that hasn't changed. Only trusted while `feed_ingest_version` matches
                // `PodcastDatabase.feedIngestVersion`.
                table: "shows",
                column: "feed_etag",
                alterSQL: "ALTER TABLE shows ADD COLUMN feed_etag TEXT;"
            ),
            (
                table: "shows",
                column: "feed_last_modified",
                alterSQL: "ALTER TABLE shows ADD COLUMN feed_last_modified TEXT;"
            ),
            (
                table: "shows",
                column: "feed_content_hash",
                alterSQL: "ALTER TABLE shows ADD COLUMN feed_content_hash TEXT;"
            ),
            (
                table: "shows",
                column: "feed_ingest_version",
                alterSQL: "ALTER TABLE shows ADD COLUMN feed_ingest_version INTEGER NOT NULL DEFAULT 0;"
            ),
            // What a list is called in iCloud: its row id differs on every device.
            (
                table: "episode_lists",
                column: "sync_id",
                alterSQL: "ALTER TABLE episode_lists ADD COLUMN sync_id TEXT;"
            )
        ]

        let totalSteps = pragmas.count + statements.count + columnOperations.count
        var completedSteps = 0

        for pragma in pragmas {
            completedSteps += 1
            progress?(
                Double(completedSteps) / Double(max(totalSteps, 1)),
                "Applying library updates (\(completedSteps)/\(totalSteps))…"
            )
            try execute(sql: pragma, on: db)
        }

        // Possibly Related Episodes and keywords are gone, so their tables left on this
        // install are dead weight — a vector blob per episode, and every name the keyword
        // index ever found, that nothing reads. Noted before the transaction because the
        // VACUUM that actually returns the pages to the filesystem cannot run inside one.
        let vestigialTables = [
            "episode_embeddings",
            "episode_keywords_mentions", "show_keywords_index_state",
            "show_keyword_overrides", "show_keyword_override_aliases", "mention_feedback",
            // The keyword tables' names before they were renamed from people.
            "episode_people_mentions", "show_people_index_state",
            "show_person_overrides", "show_person_override_aliases"
        ]
        let hadVestigialTables = vestigialTables.contains { tableExists($0, in: db) }
        // Typo correction is gone too. Its word list was a view onto `episode_search`, holding
        // no pages of its own, so dropping it leaves nothing for a VACUUM to reclaim.
        let vestigialViews = ["episode_search_vocab"]

        let repairsDone = userVersion(of: db)
        // The episodes already here when `added_at` arrives are dated by their publishing,
        // once, on the launch that adds the column.
        let needsAddedAtBackfill = tableExists("episodes", in: db) && !columnExists("added_at", in: "episodes", db: db)

        // Batch schema DDL + column migrations into one transaction so each statement
        // doesn't trigger its own WAL fsync — the bulk of post-migration schema work
        // after a legacy adoption happens here.
        try execute(sql: "BEGIN IMMEDIATE TRANSACTION;", on: db)
        do {
            // Sync's list guard is a trigger kept in the file: off while the migrations below
            // run (their repairs leave the lists as they read), on again at the end.
            try PodcastDatabase.dropSyncListGuard(on: db)
            // First, so every step below finds the lists under the names this build uses.
            try PodcastDatabase.renameLensSchemaToLists(on: db)

            // An episode's saved mark was a favourite, then a bookmark, under those names.
            try PodcastDatabase.carryOverRenamedSavedStorage(on: db)
            // Bookmarks were pins, under those names.
            try PodcastDatabase.carryOverRenamedBookmarkStorage(on: db)

            // Saved keyword lists become the text search that finds the same episodes, before
            // the index they were built on goes.
            try PodcastDatabase.convertKeywordListsToTextSearches(on: db)

            // Dropping takes its indexes with it. IF EXISTS makes this idempotent, and
            // after the first run the tables are gone, so nothing below repeats.
            for table in vestigialTables + vestigialViews {
                try execute(sql: "DROP TABLE IF EXISTS \(table);", on: db)
            }

            // The full-text index gained a column for transcripts. It keeps no text of its own,
            // so an older one is dropped and made again below; `searchIndexVersion` went up with
            // it, which fills it in again.
            // The same again for the notes of the bookmarks kept in an episode, and for the people a
            // feed names on it; and once more when soundbites' titles were taken out of it.
            if tableExists("episode_search", in: db),
               !columnExists("people", in: "episode_search", db: db) || columnExists("highlights", in: "episode_search", db: db) {
                try execute(sql: "DROP TABLE episode_search;", on: db)
            }

            try PodcastDatabase.movePlayQueueOffEpisodeKey(on: db)

            for statement in statements {
                completedSteps += 1
                progress?(
                    Double(completedSteps) / Double(max(totalSteps, 1)),
                    "Applying library updates (\(completedSteps)/\(totalSteps))…"
                )
                try execute(sql: statement, on: db)
            }

            for operation in columnOperations + PodcastDatabase.recentlyDeletedColumns {
                completedSteps += 1
                progress?(
                    Double(completedSteps) / Double(max(totalSteps, 1)),
                    "Validating library schema (\(completedSteps)/\(totalSteps))…"
                )
                try addColumnIfMissing(
                    table: operation.table,
                    column: operation.column,
                    alterSQL: operation.alterSQL,
                    on: db
                )
            }
            if needsAddedAtBackfill {
                try execute(sql: "UPDATE episodes SET added_at = published_at WHERE added_at IS NULL;", on: db)
            }
            try execute(sql: "CREATE INDEX IF NOT EXISTS idx_episodes_added ON episodes(added_at DESC);", on: db)
            // A show's seasons (`seasons(showID:)`) and a page narrowed to one.
            try execute(sql: "CREATE INDEX IF NOT EXISTS idx_episodes_show_season ON episodes(show_id, season);", on: db)
            // The search index's backlog (`episodesNeedingSearchIndex`): only the episodes behind
            // this build's index, so with every one current the pass at launch reads none.
            try PodcastDatabase.installSearchBacklogIndex(on: db)
            try PodcastDatabase.restoreMovedPlayQueue(on: db)
            // Before the starting lists are made, so their changes are caught like any other's.
            try PodcastDatabase.installSyncSchema(on: db)
            // Sync's field store, its exchange bookkeeping, and the projections.
            try PodcastDatabase.installSyncFieldSchema(on: db)
            try PodcastDatabase.installSyncExchangeSchema(on: db)
            // The episode facts' projections, the feed keys and the write guard.
            try PodcastDatabase.installSyncProjection(on: db)
            try execute(sql: "DROP INDEX IF EXISTS idx_episode_lists_system_kind;", on: db)
            // Replaced by the same with the GUID after the date, which the date orders break ties by.
            try execute(sql: "DROP INDEX IF EXISTS idx_episodes_show_published;", on: db)
            try execute(sql: "DROP INDEX IF EXISTS idx_episodes_published;", on: db)
            // A feed's zero length, stored as 0 before it was stored as none: once, then nothing matches.
            try execute(sql: "UPDATE episodes SET duration = NULL WHERE duration <= 0;", on: db)
            // The feed's length beside a shown one: where nothing was measured they are the same.
            // A measured row gets its feed's when the feed is next read in full (`feedIngestVersion`).
            try execute(sql: "UPDATE episodes SET feed_duration = duration WHERE feed_duration IS NULL AND duration_measured = 0 AND duration IS NOT NULL;", on: db)
            try seedDefaultEpisodeLists(on: db)
            try PodcastDatabase.removeShowFavoriteColumn(on: db)
            try PodcastDatabase.retireShowLists(on: db)
            // Once the lists are fields, their tables are the projection's alone: these
            // repairs, for rows an older build wrote, ran on every open and wrote the tables
            // past it (the harness found `has_source_scope` set by a restart, which no field
            // said). Before the lists are seeded they still run, so the seed takes them repaired.
            // A probe that fails says nothing, and is not "not seeded": the repairs would run on
            // a seeded library, so the open fails instead.
            var listsSeeded = false
            var seededStatement: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT 1 FROM \(PodcastDatabase.syncStateTable) WHERE key = 'seededLists';", -1, &seededStatement, nil) == SQLITE_OK else {
                sqlite3_finalize(seededStatement)
                throw PodcastDatabaseError.sqlite(message: String(cString: sqlite3_errmsg(db)))
            }
            let stepped = sqlite3_step(seededStatement)
            sqlite3_finalize(seededStatement)
            switch stepped {
            case SQLITE_ROW: listsSeeded = true
            case SQLITE_DONE: listsSeeded = false
            default: throw PodcastDatabaseError.sqlite(message: String(cString: sqlite3_errmsg(db)))
            }
            if !listsSeeded {
                try PodcastDatabase.backfillEpisodeListShowScopes(on: db)
                try PodcastDatabase.backfillEpisodeListSourceScopes(on: db)
                try PodcastDatabase.foldLegacyEpisodeListFilters(on: db)
            }
            // Retired row ids are found by a digest of their key, never the feed's address.
            try PodcastDatabase.digestRetiredRowKeys(on: db)
            // The list tables' write guard, once every migration of them has run.
            try PodcastDatabase.installSyncListGuard(on: db)
            // The hand-picked rows of Up Next are the projection's alone.
            try PodcastDatabase.installSyncUpNextGuard(on: db)
            // The synced preferences are the projection's alone.
            try PodcastDatabase.installSyncPrefsGuard(on: db)
            // The listen-state repairs run once the library is open, as operations
            // (`repairListenStatesAtLaunch`): a projected column can't be written here.
            if repairsDone < completedRepairsVersion {
                try execute(sql: "PRAGMA user_version = \(completedRepairsVersion);", on: db)
            }
            try execute(sql: "COMMIT;", on: db)
        } catch {
            try? execute(sql: "ROLLBACK;", on: db)
            throw error
        }

        // DROP TABLE only marks the pages free inside the file; without a VACUUM the
        // database never shrinks on disk. Gated on having actually dropped something,
        // because VACUUM rewrites the whole file and must not run on every launch.
        // Best-effort: failing to reclaim space is not a reason to fail startup, and
        // the next launch will not retry since the table is already gone.
        if hadVestigialTables {
            progress?(1.0, "Reclaiming space…")
            try? execute(sql: "VACUUM;", on: db)
        }
    }

    nonisolated static func addColumnIfMissing(
        table: String,
        column: String,
        alterSQL: String,
        on db: OpaquePointer
    ) throws {
        guard !columnExists(column, in: table, db: db) else {
            return
        }

        try execute(sql: alterSQL, on: db, ignoringDuplicateColumn: true)
    }

    /// A keyword list matched episodes whose notes mention a name. The same name as a quoted
    /// phrase finds those episodes by text, so the list keeps its meaning (and its shows, sort,
    /// filters, and hand-edited members) once the keyword index is gone. Idempotent: the
    /// predicate is cleared as it's converted.
    nonisolated static func convertKeywordListsToTextSearches(on db: OpaquePointer) throws {
        guard columnExists("keyword_normalized_name", in: "episode_lists", db: db) else {
            return
        }
        try execute(
            sql: """
            UPDATE episode_lists
            SET search_text = TRIM(COALESCE(search_text, '') || ' "' || REPLACE(TRIM(keyword_normalized_name), '"', '') || '"'),
                keyword_normalized_name = NULL
            WHERE keyword_normalized_name IS NOT NULL
              AND TRIM(keyword_normalized_name) != '';
            """,
            on: db
        )
    }

    /// Shows can't be saved any more; only episodes can. Drops the shows' flag from a library
    /// that has it. Finds nothing to do after the first run.
    nonisolated static func removeShowFavoriteColumn(on db: OpaquePointer) throws {
        if columnExists("is_favorite", in: "shows", db: db) {
            try execute(sql: "ALTER TABLE shows DROP COLUMN is_favorite;", on: db)
        }
    }

    /// Lists were "lenses" in an earlier schema: `episode_smart_lists` and its
    /// three side tables, keyed by `lens_id`. Renames them in place, so a library keeps its
    /// lists. SQLite rewrites the foreign keys that point at a renamed table or column. The old
    /// indexes go; the schema statements make them again under their new names. Finds nothing
    /// to do after the first run, and leaves the old tables alone where the new ones exist (an
    /// older build run on this library since would have made them again, empty).
    nonisolated static func renameLensSchemaToLists(on db: OpaquePointer) throws {
        let tables = [
            ("episode_smart_lists", "episode_lists"),
            ("episode_smart_list_shows", "episode_list_shows"),
            ("episode_smart_list_sources", "episode_list_sources"),
            ("episode_smart_list_members", "episode_list_members")
        ]
        // SQLite doesn't rewrite a trigger's body when a table it names is renamed, and then
        // refuses the column renames below because that trigger no longer parses. The triggers
        // that name these tables are sync's, which `installSyncSchema` makes again on every
        // launch, so they go first.
        if tables.contains(where: { tableExists($0.0, in: db) }) {
            for trigger in try triggersNamingLensTables(in: db) {
                try execute(sql: "DROP TRIGGER IF EXISTS \"\(trigger.replacingOccurrences(of: "\"", with: "\"\""))\";", on: db)
            }
        }

        for (old, new) in tables where tableExists(old, in: db) && !tableExists(new, in: db) {
            try execute(sql: "ALTER TABLE \(old) RENAME TO \(new);", on: db)
        }

        let columns = [
            (table: "episode_list_shows", old: "lens_id", new: "list_id"),
            (table: "episode_list_members", old: "lens_id", new: "list_id"),
            (table: "episode_list_sources", old: "parent_lens_id", new: "parent_list_id"),
            (table: "episode_list_sources", old: "child_lens_id", new: "child_list_id")
        ]
        for column in columns
            where columnExists(column.old, in: column.table, db: db)
            && !columnExists(column.new, in: column.table, db: db)
        {
            try execute(
                sql: "ALTER TABLE \(column.table) RENAME COLUMN \(column.old) TO \(column.new);",
                on: db
            )
        }

        let indexes = [
            "idx_smart_lists_updated", "idx_episode_smart_lists_system_kind",
            "idx_episode_smart_lists_sync_id",
            "idx_episode_smart_list_shows_show", "idx_episode_smart_list_sources_child",
            "idx_episode_smart_list_members_episode"
        ]
        for index in indexes {
            try execute(sql: "DROP INDEX IF EXISTS \(index);", on: db)
        }
    }

    /// The triggers on, or naming, a list table under its old name.
    nonisolated static func triggersNamingLensTables(in db: OpaquePointer) throws -> [String] {
        let sql = """
        SELECT name FROM sqlite_master
        WHERE type = 'trigger' AND (tbl_name LIKE 'episode_smart_list%' OR sql LIKE '%episode_smart_list%');
        """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw PodcastDatabaseError.sqlite(message: String(cString: sqlite3_errmsg(db)))
        }
        var names: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let text = sqlite3_column_text(statement, 0) { names.append(String(cString: text)) }
        }
        return names
    }

    /// Saved show lists are gone, and with them the `show_lenses` table. Its default row held
    /// the Shows section's sort and filter, which now live in `library_prefs`: they are carried
    /// over, unless already set there, and the table is dropped. After `library_prefs` exists.
    /// Finds nothing to do after the first run.
    nonisolated static func retireShowLists(on db: OpaquePointer) throws {
        guard tableExists("show_lenses", in: db) else { return }
        // Its preferences are written here, before the projection's guard is put back.
        for event in ["insert", "update", "delete"] {
            try execute(sql: "DROP TRIGGER IF EXISTS \(PodcastDatabase.syncGuardPrefix)prefs_\(event);", on: db)
        }
        let carried = [
            (key: showsSortOptionPrefKey, column: "sort_option"),
            (key: showsFilterOptionPrefKey, column: "filter_option")
        ]
        for pref in carried
            where columnExists(pref.column, in: "show_lenses", db: db)
            && columnExists("is_default", in: "show_lenses", db: db)
        {
            // Both names are this file's own constants; nothing here comes from the library.
            try execute(
                sql: """
                INSERT OR IGNORE INTO library_prefs (key, value)
                SELECT '\(pref.key)', \(pref.column) FROM show_lenses WHERE is_default = 1 LIMIT 1;
                """,
                on: db
            )
        }
        try execute(sql: "DROP TABLE show_lenses;", on: db)
    }

    /// The one-time repairs a library has had, recorded in `PRAGMA user_version`. Only those: the
    /// steps every launch runs don't read it. 1: lists made members-only by mistake put back.
    nonisolated static let completedRepairsVersion: Int32 = 1

    nonisolated static func userVersion(of db: OpaquePointer) -> Int32 {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW
        else {
            return 0
        }
        return sqlite3_column_int(statement, 0)
    }

    /// Gives every show-scoped list a scope row for its legacy `show_id` and sets
    /// `has_show_scope`, so the scope survives `deleteShow` detaching `show_id` and the scope rows
    /// cascading away. Runs every launch, so a row an older build writes after an upgrade is
    /// caught too; a list set back to all shows has neither, so it is left alone.
    nonisolated static func backfillEpisodeListShowScopes(on db: OpaquePointer) throws {
        try execute(
            sql: """
            INSERT OR IGNORE INTO episode_list_shows (list_id, show_id)
            SELECT id, show_id FROM episode_lists
            WHERE show_id IS NOT NULL;
            """,
            on: db
        )
        try execute(
            sql: """
            UPDATE episode_lists
            SET has_show_scope = 1
            WHERE has_show_scope = 0
              AND id IN (SELECT list_id FROM episode_list_shows);
            """,
            on: db
        )
    }

    /// Sets `has_source_scope` on every list drawn from source lists, so it stays limited to them
    /// once they are deleted and the source rows cascade away. Runs every launch, so a row an
    /// older build writes after an upgrade is caught too.
    nonisolated static func backfillEpisodeListSourceScopes(on db: OpaquePointer) throws {
        try execute(
            sql: """
            UPDATE episode_lists
            SET has_source_scope = 1
            WHERE has_source_scope = 0
              AND id IN (SELECT parent_list_id FROM episode_list_sources);
            """,
            on: db
        )
    }

    /// Rewrites lists saved before download state became its own switch: a "downloaded" filter
    /// becomes Any (or Unplayed, if Hide Played was on) plus `downloaded_only`, and Hide Played
    /// folds into the status it was narrowing. Mirrors `EpisodeFilterOption.resolvingLegacy`.
    /// Runs every launch, so a row an older build writes after an upgrade is folded too; once
    /// folded, nothing matches and it's a no-op.
    nonisolated static func foldLegacyEpisodeListFilters(on db: OpaquePointer) throws {
        try execute(
            sql: """
            UPDATE episode_lists
            SET downloaded_only = 1,
                filter_option = 'all'
            WHERE filter_option = 'downloaded';
            """,
            on: db
        )
        try execute(
            sql: """
            UPDATE episode_lists
            SET filter_option = CASE filter_option
                    WHEN 'all' THEN 'unplayed'
                    WHEN 'listened' THEN 'inProgress'
                    ELSE filter_option
                END,
                hide_played = 0
            WHERE hide_played = 1;
            """,
            on: db
        )
    }

    nonisolated static let defaultListsSeededPrefKey = "lists.defaults.seeded"

    /// Makes the lists a library starts with, once. They're ordinary lists from then on, so a
    /// deleted one stays deleted: nothing here runs again for a library that has been through it.
    nonisolated static func seedDefaultEpisodeLists(on db: OpaquePointer) throws {
        let seeded = try seedRows(db, "SELECT 1 FROM library_prefs WHERE key = ?;", [defaultListsSeededPrefKey])
        guard seeded.isEmpty else { return }
        for (index, list) in DefaultEpisodeList.allCases.enumerated() {
            try insertDefaultList(list, displayOrder: index, updatedAt: 0, on: db)
        }
        try seedRun(db, "INSERT OR REPLACE INTO library_prefs (key, value) VALUES (?, '1');", [defaultListsSeededPrefKey])
    }

    /// One of the starting lists, as new. `updatedAt` is 0 for a new library's: untouched, it
    /// gives way to the same list as another device already has it.
    nonisolated static func insertDefaultList(
        _ list: DefaultEpisodeList,
        displayOrder: Int,
        updatedAt: Double,
        on db: OpaquePointer
    ) throws {
        try seedRun(db, """
        INSERT INTO episode_lists (
            title, entity_type, sort_option, filter_option, search_text, icon, display_order,
            created_at, updated_at, sync_id, library_preview, saved_only, date_filter
        )
        VALUES (?, ?, ?, ?, '', ?, ?, ?, ?, ?, ?, ?, ?);
        """, [
            list.title, ListEntityType.episodes.rawValue, list.sort.rawValue, list.filter.rawValue,
            ListIcon.symbol(list.symbol).storageString, String(displayOrder),
            String(Date().timeIntervalSince1970), String(updatedAt), list.syncID,
            String(list.libraryPreview), list.savedOnly ? "1" : "0", list.dateFilter.storageString
        ])
    }

    private nonisolated static func seedRun(_ db: OpaquePointer, _ sql: String, _ binds: [String?] = []) throws {
        _ = try seedRows(db, sql, binds)
    }

    /// Runs a statement with text (or NULL) parameters and returns each row's columns as text.
    private nonisolated static func seedRows(
        _ db: OpaquePointer,
        _ sql: String,
        _ binds: [String?] = []
    ) throws -> [[String?]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw PodcastDatabaseError.sqlite(message: String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in binds.enumerated() {
            if let value {
                sqlite3_bind_text(statement, Int32(offset + 1), value, -1, SQLITE_TRANSIENT)
            } else {
                sqlite3_bind_null(statement, Int32(offset + 1))
            }
        }
        var rows: [[String?]] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw PodcastDatabaseError.sqlite(message: String(cString: sqlite3_errmsg(db)))
            }
            rows.append((0 ..< sqlite3_column_count(statement)).map { column in
                sqlite3_column_text(statement, column).map { String(cString: $0) }
            })
        }
        return rows
    }
}
