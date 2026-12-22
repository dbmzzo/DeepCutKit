// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// Episodes of shows that aren't followed, kept as ordinary rows.
///
/// There is one kind of episode. A show's row says whether it is followed
/// (`shows.is_subscribed`); an episode of one that isn't has a row from the instant the reader
/// keeps something of it (plays it, saved it, adds it to a list, downloads it, puts it up
/// next, keeps a bookmark in it), made by ``keepEpisode(_:)``. From then on it is read and
/// written as any episode is: its place in `listen_states`, its saved mark on its row, its
/// membership in `episode_list_members`, its download in `episode_downloads`, its place up
/// next in `play_queue`. An episode drawn from a feed with no row yet has a negative id
/// (`EphemeralPreviewEpisode`) and nothing kept.
///
/// Following turns the show's flag on and unfollowing turns it off, deleting only the
/// episodes nothing holds (``pruneUnfollowedEpisodes(showID:)``).
extension PodcastDatabase {
    /// Whether an episode `e` of a show that isn't followed is one the reader kept: a list
    /// holds it by hand, it is saved, it is downloaded, or a bookmark is kept in it. What a
    /// list takes of an unfollowed show (Unfollowed Shows), and what My Library's search
    /// finds of one.
    nonisolated static let keptEpisodeSQL = """
    (COALESCE(e.is_saved, 0) = 1
     OR EXISTS (SELECT 1 FROM episode_list_members km WHERE km.episode_id = e.id AND km.disposition != 'excluded')
     OR EXISTS (SELECT 1 FROM episode_downloads kd WHERE kd.episode_id = e.id)
     OR EXISTS (SELECT 1 FROM episode_bookmarks kmo WHERE kmo.episode_id = e.id))
    """

    /// How long an episode of an unfollowed show that was only started keeps its row.
    nonisolated static let startedEpisodeKeptFor: TimeInterval = 90 * 86_400

    // MARK: Making the row

    /// The row of an episode drawn from a feed: made if it isn't there, under its show's row
    /// (made too, not followed, if the show has none). Its `snap` is written the first time,
    /// so a device without the show can draw it, and what its record's fields already hold (a
    /// place or save from another device) is projected onto the new row. An episode that
    /// has a row already is handed back as it is read now.
    @discardableResult
    public func keepEpisode(_ episode: PodcastEpisode) throws -> PodcastEpisode {
        guard episode.isPreview else {
            return try loadEpisode(episodeID: episode.id) ?? episode
        }
        guard let feedURL = episode.previewFeedURL else { throw PodcastRepositoryError.episodeNotFound }
        return try inTransaction {
            let (id, isNew) = try keptEpisodeRowID(
                feedURL: feedURL, guid: episode.guid, title: episode.title, audioURL: episode.audioURL,
                publishedAt: episode.publishedAt.timeIntervalSince1970, duration: episode.feedDuration,
                artworkURL: episode.episodeArtworkURL, showTitle: episode.showTitle,
                showArtworkURL: episode.showArtworkURL, notes: episode.episodeDescription
            )
            let key = FeedIdentity.key(for: feedURL)
            try writeAuditionSnapshot(feedURL: feedURL, episode: episode)
            try projectSyncRecords([.episode(feedKey: key, guid: episode.guid)])
            if isNew {
                // A list or Up Next that named it while it had no row here can draw it now.
                let element = Self.syncListElement(feedKey: key, guid: episode.guid)
                let named = try syncRows("SELECT field FROM sync_fields WHERE field IN (?, ?);",
                                         [.text(SyncListField.member + element), .text(SyncUpNextField.entry + element)]) {
                    string(from: $0, column: 0)
                }
                if named.contains(where: { $0.hasPrefix(SyncListField.member) }) { try projectSyncLists(nil) }
                if named.contains(where: { $0.hasPrefix(SyncUpNextField.entry) }) { try projectSyncUpNext() }
            }
            guard let kept = try loadEpisode(episodeID: id) else { throw PodcastRepositoryError.episodeNotFound }
            return kept
        }
    }

    /// The rows of several, in the order given.
    public func keepEpisodes(_ episodes: [PodcastEpisode]) throws -> [PodcastEpisode] {
        try inTransaction { try episodes.map { try keepEpisode($0) } }
    }

    /// The row an element (feed key and GUID) names, made from its episode record's `snap`
    /// where there is none: a list's member, an Up Next entry or a place that came by sync for
    /// an episode whose show isn't here. Nil with neither a row nor a snapshot it may be made
    /// from (`canMakeRow`). A row made is given what its record's fields read
    /// (`projectingFacts`; off for the episode's own projection, which does so itself).
    func episodeRowID(element: String, makingFromSnapshot: Bool, projectingFacts: Bool = true) throws -> Int64? {
        if let id = try syncLibraryEpisodeID(element: element) { return id }
        guard makingFromSnapshot, try canMakeRow(element: element) else { return nil }
        let parts = Self.syncListElementParts(element)
        guard case .object(let snap)? = try syncField(.episode(feedKey: parts.feedKey, guid: parts.guid),
                                                      SyncListField.snapshot)?.value,
              let feed = snap["feed"]?.stringValue,
              let title = snap["title"]?.stringValue, let audio = snap["audio"]?.stringValue
        else { return nil }
        let made = try keptEpisodeRowID(
            feedURL: feed, guid: parts.guid, title: title, audioURL: audio,
            publishedAt: snap["date"]?.doubleValue ?? 0, duration: snap["duration"]?.doubleValue,
            artworkURL: snap["art"]?.stringValue, showTitle: snap["show"]?.stringValue,
            showArtworkURL: snap["showArt"]?.stringValue, notes: nil
        )
        if made.isNew, projectingFacts {
            try withSyncProjecting {
                try writeEpisodeProjection(feedKey: parts.feedKey, guid: parts.guid, ids: [made.id])
            }
        }
        return made.id
    }

    /// Whether an element with no row here may be given one from its snapshot. Not while its
    /// show is to be followed here and hasn't come yet: its row is the feed's to make then,
    /// in the feed's order with the rest, unless the feed couldn't be fetched
    /// (`syncFeedsUnfetchable`), when the snapshot is all there is to draw it from.
    func canMakeRow(element: String) throws -> Bool {
        guard try hasSyncSnapshot(element: element) else { return false }
        let feedKey = Self.syncListElementParts(element).feedKey
        guard try syncIsFollowed(feedKey: feedKey), !syncFeedsUnfetchable.contains(feedKey) else { return true }
        return try !syncRows("SELECT 1 FROM shows WHERE feed_key = ? LIMIT 1;", [.text(feedKey)]) { _ in true }.isEmpty
    }

    /// The feeds a follow couldn't be followed (`followSyncFollows`).
    func setSyncFeedsUnfetchable(_ feedKeys: Set<String>) {
        syncFeedsUnfetchable = feedKeys
    }

    /// Finds or makes the row. A row found is left as it is: the feed, when the show is
    /// followed, is what keeps it up to date.
    private func keptEpisodeRowID(
        feedURL: String, guid: String, title: String, audioURL: String, publishedAt: Double,
        duration: Double?, artworkURL: String?, showTitle: String?, showArtworkURL: String?, notes: String?
    ) throws -> (id: Int64, isNew: Bool) {
        let showID: Int64
        if let existing = try existingShowID(forFeedURL: feedURL) {
            showID = existing
        } else {
            try syncRun(
                """
                INSERT INTO shows (feed_url, feed_key, title, artwork_url, added_at, is_subscribed, id)
                VALUES (?, ?, ?, ?, ?, 0, ?);
                """,
                [.text(feedURL), .text(FeedIdentity.key(for: feedURL)), .text(showTitle ?? feedURL),
                 .text(showArtworkURL), .double(Date().timeIntervalSince1970),
                 .int(try retiredShowID(feedURL: feedURL))]
            )
            showID = sqlite3_last_insert_rowid(db)
        }
        if let id = try syncRows("SELECT id FROM episodes WHERE show_id = ? AND guid = ? LIMIT 1;",
                                 [.int(showID), .text(guid)], row: { sqlite3_column_int64($0, 0) }).first {
            return (id, false)
        }
        try syncRun(
            """
            INSERT INTO episodes (show_id, guid, title, description, audio_url, published_at, duration, artwork_url, added_at, id, feed_duration)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, \(Self.retiredEpisodeIDSQL), ?7);
            """,
            [.int(showID), .text(guid), .text(title), .text(notes.flatMap { $0.isEmpty ? nil : $0 }), .text(audioURL),
             .double(publishedAt), .double(duration.flatMap { $0 > 0 ? $0 : nil }), .text(artworkURL),
             .double(Date().timeIntervalSince1970), .text(Self.retiredEpisodeKey(showID: showID, guid: guid))]
        )
        let id = sqlite3_last_insert_rowid(db)
        _ = try? indexEpisodesForSearch(showID: showID)
        return (id, true)
    }

    // MARK: Ids given back

    /// An episode's key among the retired ids: a digest of its show's id and its GUID.
    nonisolated static func retiredEpisodeKey(showID: Int64, guid: String) -> String {
        retiredKey("\(showID)\u{1F}\(guid)")
    }

    /// The id an episode's row had before it was let go, still free, as an `INSERT`'s value
    /// for `id` (NULL, and so a new one, where there is none); bound to `retiredEpisodeKey`.
    nonisolated static let retiredEpisodeIDSQL = """
    (SELECT r.id FROM retired_row_ids r WHERE r.kind = 'episode' AND r.key = ?
        AND NOT EXISTS (SELECT 1 FROM episodes x WHERE x.id = r.id))
    """

    /// The id a show's row had before it was let go, still free; nil for a new one.
    func retiredShowID(feedURL: String) throws -> Int64? {
        try syncRows("""
        SELECT r.id FROM retired_row_ids r WHERE r.kind = 'show' AND r.key = ?
            AND NOT EXISTS (SELECT 1 FROM shows x WHERE x.id = r.id);
        """, [.text(Self.retiredKey(FeedIdentity.key(for: feedURL)))]) { sqlite3_column_int64($0, 0) }.first
    }

    // MARK: Following and unfollowing

    /// Whether the show's row is a followed one.
    public func isFollowed(showID: Int64) throws -> Bool {
        try syncRows("SELECT is_subscribed FROM shows WHERE id = ?;", [.int(showID)]) { sqlite3_column_int($0, 0) != 0 }.first ?? false
    }

    func setFollowed(showID: Int64, _ followed: Bool) throws {
        try syncRun("UPDATE shows SET is_subscribed = ? WHERE id = ? AND is_subscribed != ?;",
                    [.int(followed ? 1 : 0), .int(showID), .int(followed ? 1 : 0)])
        // A restore of the show from Recently Deleted may have left its settings waiting.
        if followed { try takeShowSettingsOnFollow(showID: showID) }
    }

    /// Deletes the episodes of shows that aren't followed that nothing holds: not in a list
    /// by hand, not saved, no bookmark, no download made by hand, not up next, and not
    /// started in the last 90 days. One only started is kept only where its record has a
    /// `snap` (it was played as an episode of a show that isn't followed): without one, a
    /// device that had the show would keep a row no other device could draw, and they would
    /// differ on what was heard. Their listening sessions are kept under the titles they
    /// had (`listen_sessions_kept`), as an unfollow always kept them. A show left with no
    /// episode goes too. `showID`: only that show's, and at once (an unfollow); nil: every
    /// such show's, passing over a row made in the last day, whose download or first save may
    /// still be on its way. Returns the files of the downloads that went with their rows.
    @discardableResult
    func pruneUnfollowedEpisodes(showID: Int64? = nil, now: Date = Date()) throws -> [String] {
        let nowSeconds = now.timeIntervalSince1970
        let unheld = """
        e.show_id IN (SELECT id FROM shows WHERE is_subscribed = 0\(showID.map { " AND id = \($0)" } ?? ""))
        AND COALESCE(e.is_saved, 0) = 0
        AND NOT EXISTS (SELECT 1 FROM episode_list_members km WHERE km.episode_id = e.id AND km.disposition != 'excluded')
        AND NOT EXISTS (SELECT 1 FROM episode_bookmarks kmo WHERE kmo.episode_id = e.id)
        AND NOT EXISTS (SELECT 1 FROM episode_downloads kd WHERE kd.episode_id = e.id
                        AND NOT EXISTS (SELECT 1 FROM auto_download_marks am WHERE am.episode_id = e.id AND am.skipped = 0))
        AND NOT EXISTS (SELECT 1 FROM play_queue q WHERE q.episode_id = e.id)
        AND NOT (
            EXISTS (SELECT 1 FROM listen_states ls WHERE ls.episode_id = e.id
                    AND COALESCE(ls.last_played_at,
                                 CASE WHEN ls.position_seconds > 0 OR ls.is_played != 0 THEN e.added_at END,
                                 0) > \(nowSeconds - Self.startedEpisodeKeptFor))
            AND EXISTS (SELECT 1 FROM sync_fields sf WHERE sf.field = 'snap' AND sf.record =
                        'ep' || char(31) || (SELECT feed_key FROM shows WHERE id = e.show_id) || char(31) || e.guid)
        )
        \(showID == nil ? "AND COALESCE(e.added_at, 0) < \(nowSeconds - 86_400)" : "")
        """
        // Read first: with nothing to let go of (most launches), nothing is written.
        let none = try syncRows("SELECT 1 FROM episodes e WHERE \(unheld) LIMIT 1;") { _ in true }.isEmpty
            && syncRows("SELECT 1 FROM shows WHERE is_subscribed = 0 AND NOT EXISTS (SELECT 1 FROM episodes e WHERE e.show_id = shows.id) LIMIT 1;") { _ in true }.isEmpty
        if none { return [] }
        return try inTransaction {
            let files = try syncRows("""
            SELECT kd.local_filename FROM episode_downloads kd JOIN episodes e ON e.id = kd.episode_id WHERE \(unheld);
            """) { string(from: $0, column: 0) }
            try syncRun("""
            INSERT INTO listen_sessions_kept (
                feed_url, episode_guid, show_title, episode_title, started_at, ended_at,
                listened_seconds, was_completion, forward_skip_count, backward_skip_count, heard_ranges
            )
            SELECT sh.feed_url, e.guid, sh.title, e.title, s.started_at, s.ended_at,
                   s.listened_seconds, s.was_completion, s.forward_skip_count, s.backward_skip_count, s.heard_ranges
            FROM listen_sessions s
            JOIN episodes e ON e.id = s.episode_id
            JOIN shows sh ON sh.id = e.show_id
            WHERE \(unheld);
            """)
            // Their ids, given back if the rows are made again (`retiredEpisodeIDSQL`).
            let episodes = try syncRows("SELECT e.show_id, e.guid, e.id FROM episodes e WHERE \(unheld);") {
                (key: Self.retiredEpisodeKey(showID: sqlite3_column_int64($0, 0), guid: string(from: $0, column: 1)),
                 id: sqlite3_column_int64($0, 2))
            }
            try retireRowIDs(kind: "episode", episodes)
            try syncRun("DELETE FROM episodes WHERE id IN (SELECT e.id FROM episodes e WHERE \(unheld));")
            // A list scoped to a show through the legacy `show_id` column would go with the
            // show's row by cascade: detached first, as an unfollow does.
            let empty = "is_subscribed = 0 AND NOT EXISTS (SELECT 1 FROM episodes e WHERE e.show_id = shows.id)"
            try withSyncProjecting {
                try syncRun("UPDATE episode_lists SET show_id = NULL WHERE show_id IN (SELECT id FROM shows WHERE \(empty));")
            }
            try Self.fillMissingFeedKeys(on: db)
            let shows = try syncRows("SELECT feed_key, id FROM shows WHERE \(empty) AND feed_key IS NOT NULL;") {
                (key: Self.retiredKey(string(from: $0, column: 0)), id: sqlite3_column_int64($0, 1))
            }
            try retireRowIDs(kind: "show", shows)
            try syncRun("DELETE FROM shows WHERE \(empty);")
            // An id given back is in use again: its note goes.
            try syncRun("""
            DELETE FROM retired_row_ids WHERE (kind = 'episode' AND id IN (SELECT id FROM episodes))
                OR (kind = 'show' AND id IN (SELECT id FROM shows));
            """)
            return files
        }
    }

    // MARK: What is kept

    /// Every kept episode of a show that isn't followed (`keptEpisodeSQL`), newest first:
    /// what Unfollowed Shows offers a list. `showID`: only that show's, followed or not
    /// (what a follow finds kept of it).
    public func unfollowedGroupEpisodes(showID: Int64? = nil) throws -> [PodcastEpisode] {
        let scope = showID.map { "e.show_id = \($0)" } ?? "e.show_id IN (\(Self.unfollowedShowIDsSQL))"
        return try loadEpisodes(where: "\(scope) AND \(Self.keptEpisodeSQL)", order: "e.published_at DESC, e.id")
    }

    /// Episodes by a condition over `e` (and `ls`, `he`, `s`, `ed`), as list rows.
    func loadEpisodes(where condition: String, order: String, limit: Int? = nil) throws -> [PodcastEpisode] {
        let sql = """
        SELECT
            e.id, e.show_id, e.guid, e.title, e.audio_url, e.published_at, e.duration,
            COALESCE(ls.position_seconds, 0), COALESCE(ls.is_played, 0), COALESCE(ls.play_count, 0),
            ls.last_played_at,
            CASE WHEN he.episode_id IS NULL THEN 0 ELSE 1 END,
            s.title, s.artwork_url, e.artwork_url, COALESCE(e.is_saved, 0),
            ed.local_filename, ed.downloaded_at, ed.byte_count,
            e.removed_from_feed_at, \(Self.hasTranscriptSQL), COALESCE(e.link_url, '') != '',
            \(Self.episodeTrailingColumnsSQL)
        FROM episodes e
        LEFT JOIN listen_states ls ON ls.episode_id = e.id
        LEFT JOIN hidden_episodes he ON he.episode_id = e.id
        LEFT JOIN shows s ON s.id = e.show_id
        LEFT JOIN episode_downloads ed ON ed.episode_id = e.id AND ed.original_audio_url = e.audio_url
        WHERE \(condition)
        ORDER BY \(order)\(limit.map { " LIMIT \(max(0, $0))" } ?? "");
        """
        return try syncRows(sql) { self.decodeEpisodeListRow(from: $0) }
    }

    /// The shows that aren't followed and have episodes kept from them, by name: what
    /// Unfollowed Shows opens onto in List Settings.
    public func unfollowedShows() throws -> [UnfollowedShow] {
        try PodcastDatabase.fillMissingFeedKeys(on: db)
        return try syncRows("""
        SELECT s.feed_key, s.title, s.artwork_url, COUNT(*) FROM episodes e JOIN shows s ON s.id = e.show_id
        WHERE s.is_subscribed = 0 AND \(Self.keptEpisodeSQL)
        GROUP BY s.id;
        """) { statement in
            UnfollowedShow(
                id: string(from: statement, column: 0), title: string(from: statement, column: 1),
                artworkURL: optionalString(from: statement, column: 2), keptCount: Int(sqlite3_column_int64(statement, 3))
            )
        }
        .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// The rows of a feed's episodes this library has, by GUID: an unfollowed show's page
    /// draws the row's episode in place of the feed's entry where there is one.
    public func keptEpisodes(feedURL: String) throws -> [String: PodcastEpisode] {
        guard let showID = try existingShowID(forFeedURL: feedURL) else { return [:] }
        let episodes = try loadEpisodes(where: "e.show_id = \(showID)", order: "e.id")
        return Dictionary(episodes.map { ($0.guid, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// The episodes of shows that aren't followed that were started or finished, most
    /// recently heard first.
    func startedUnfollowedEpisodes(limit: Int) throws -> [PodcastEpisode] {
        try loadEpisodes(
            where: "e.show_id IN (\(Self.unfollowedShowIDsSQL)) AND COALESCE(ls.last_played_at, 0) > 0 AND he.episode_id IS NULL",
            order: "ls.last_played_at DESC", limit: limit
        )
    }

    /// Episodes by id, whatever show each is of. Not in any order.
    public func loadEpisodes(ids: [Int64]) throws -> [PodcastEpisode] {
        var out: [PodcastEpisode] = []
        for start in stride(from: 0, to: ids.count, by: 2_000) {
            let batch = ids[start..<min(start + 2_000, ids.count)]
            out += try loadEpisodes(where: "e.id IN (\(batch.map(String.init).joined(separator: ", ")))", order: "e.id")
        }
        return out
    }

    /// What a feed says of an episode that its row, made from an episode in hand, lacks: its
    /// notes, web page, chapters and transcript links, and where it stands in its show. What
    /// the row has stays.
    func fillKeptEpisode(episodeID: Int64, from parsed: ParsedEpisode) throws {
        try syncRun(
            """
            UPDATE episodes SET
                description = COALESCE(NULLIF(description, ''), ?),
                link_url = COALESCE(link_url, ?),
                chapters_url = COALESCE(chapters_url, ?),
                transcript_url = COALESCE(transcript_url, ?),
                transcript_type = COALESCE(transcript_type, ?),
                season = COALESCE(season, ?),
                season_name = COALESCE(season_name, ?),
                episode_number = COALESCE(episode_number, ?),
                episode_type = COALESCE(episode_type, ?),
                feed_extras = COALESCE(feed_extras, ?),
                search_index_version = CASE WHEN feed_extras IS NULL AND ? IS NOT NULL THEN 0 ELSE search_index_version END
            WHERE id = ?;
            """,
            [.text(parsed.description), .text(parsed.linkURL), .text(parsed.chaptersURL),
             .text(parsed.transcript?.url), .text(parsed.transcript?.type),
             SyncBind.int(parsed.numbering.season.map(Int64.init)), .text(parsed.numbering.seasonName),
             SyncBind.int(parsed.numbering.episode.map(Int64.init)), .text(parsed.numbering.kind?.rawValue),
             .text(FeedExtrasCoding.column(parsed.extras)), .text(FeedExtrasCoding.column(parsed.extras)),
             .int(episodeID)]
        )
    }

    /// A show has just been followed: what each list that took what was kept of it takes
    /// now (`carryUnfollowedPick`), and every list projected, so the show is among a list's
    /// chosen shows again and its episodes taken out by hand are out again. `carryingPick` is
    /// false when following another device's follow, whose own list fields say what the
    /// lists take.
    /// `kept`: what was kept of the show before it was followed (`keptEpisodeGUIDs`), nil
    /// to read it as the rows stand now.
    func settleListsAfterFollow(
        feedURL: String, carrying: UnfollowedPickCarry = .keptEpisodes, carryingPick: Bool = true, kept: Set<String>? = nil
    ) throws {
        try withSyncListWrites {
            if carryingPick { try carryUnfollowedPick(intoShowWithFeedURL: feedURL, carrying: carrying, kept: kept) }
        }
    }

    /// The GUIDs of what is kept of a show that isn't followed, to be read before a
    /// follow turns its rows into the library's.
    func keptEpisodeGUIDs(feedURL: String) throws -> Set<String> {
        guard let showID = try existingShowID(forFeedURL: feedURL), try !isFollowed(showID: showID) else { return [] }
        return Set(try unfollowedGroupEpisodes(showID: showID).map(\.guid))
    }

    /// Every show's feed address by its row, followed or not: for naming an episode by its
    /// feed and GUID whatever show it is of.
    public func showFeedURLsByRow() throws -> [Int64: String] {
        Dictionary(try syncRows("SELECT id, feed_url FROM shows;") { (sqlite3_column_int64($0, 0), string(from: $0, column: 1)) },
                   uniquingKeysWith: { first, _ in first })
    }

    // MARK: For tests

    /// A list's hand-added members of shows that aren't followed, in the list's order.
    func unfollowedMembersForTesting(listID: Int64) throws -> [(episode: PodcastEpisode, position: Int, isShown: Bool)] {
        let rows = try syncRows("""
        SELECT m.episode_id, m.position, m.disposition FROM episode_list_members m
        JOIN episodes e ON e.id = m.episode_id
        WHERE m.list_id = ? AND m.disposition != 'excluded' AND e.show_id IN (\(Self.unfollowedShowIDsSQL))
        ORDER BY m.position, m.episode_id;
        """, [.int(listID)]) { (sqlite3_column_int64($0, 0), Int(sqlite3_column_int64($0, 1)), self.string(from: $0, column: 2) == "shown") }
        return try rows.compactMap { id, position, shown in
            try loadEpisode(episodeID: id).map { (episode: $0, position: position, isShown: shown) }
        }
    }

    /// An episode drawn from a feed played to `position`, as the player's first save does:
    /// its row made, its place written.
    @discardableResult
    func saveAuditionPlaceForTesting(feedURL: String, episode: PodcastEpisode, position: Double) throws -> PodcastEpisode {
        var drawn = episode
        if drawn.previewFeedURL == nil { drawn.previewFeedURL = feedURL }
        let kept = try keepEpisode(drawn)
        try updateEpisodeProgress(episodeID: kept.id, positionSeconds: position, duration: kept.duration)
        return try loadEpisode(episodeID: kept.id) ?? kept
    }
}
