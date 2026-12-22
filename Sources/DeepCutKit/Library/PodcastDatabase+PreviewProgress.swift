// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// What is kept of an episode of a show that isn't followed, written the library's way: each
/// of these makes the episode's row first (`keepEpisode`) and then goes down the path a
/// followed show's episode takes. Also what a list takes of the unfollowed shows, and what a
/// follow or an unfollow does to that.
extension PodcastDatabase {
    /// Saved an episode drawn from a feed, or takes the saved mark off.
    public func setPreviewSaved(feedURL: String, episode: PodcastEpisode, isSaved: Bool) throws {
        try setSaved([episode], isSaved: isSaved)
    }

    /// Writes where episodes stand, each as given: a list's Mark All as Finished and its Undo.
    /// One drawn from a feed gets its row first.
    public func setPreviewListenStates(_ states: [(episode: PodcastEpisode, state: EpisodeListenState)]) throws {
        try withSyncEpisodeBatch {
            var byID: [Int64: EpisodeListenState] = [:]
            for (episode, state) in states { byID[try keepEpisode(episode).id] = state }
            try restoreListenStates(byID)
        }
    }

    /// Real listen positions for a feed's episodes, keyed by GUID, whether or not its show is
    /// followed.
    func listenPositions(feedURL: String) throws -> [String: Double] {
        try keptEpisodes(feedURL: feedURL).compactMapValues { $0.state.positionSeconds > 0 ? $0.state.positionSeconds : nil }
    }

    /// Forgets what is kept of one episode of a show that isn't followed by listening or
    /// saving: where it was left, its finish and its saved mark. The removal travels with
    /// sync, as any other change to the record does.
    public func removePreview(feedURL: String, episodeGUID: String) throws {
        try changeSyncEpisodeAndProject(feedKey: FeedIdentity.key(for: feedURL), guid: episodeGUID,
                                        SyncEpisodeChange(played: false, position: 0, save: false, lastPlayed: .cleared))
    }

    /// How many episodes of shows that aren't followed have something listened to kept: a
    /// place, a last-played time or a finished mark.
    public func previewListeningCount() throws -> Int {
        try syncRows("""
        SELECT COUNT(*) FROM listen_states ls JOIN episodes e ON e.id = ls.episode_id
        WHERE e.show_id IN (\(Self.unfollowedShowIDsSQL))
          AND (COALESCE(ls.last_played_at, 0) > 0 OR ls.position_seconds > 0 OR ls.is_played != 0);
        """) { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
    }

    /// Forgets what was listened to of every episode of a show that isn't followed. A
    /// saved one keeps its saved mark alone.
    public func clearPreviewListening() throws {
        try withSyncEpisodeBatch {
            let ids = try syncRows("""
            SELECT ls.episode_id FROM listen_states ls JOIN episodes e ON e.id = ls.episode_id
            WHERE e.show_id IN (\(Self.unfollowedShowIDsSQL));
            """) { sqlite3_column_int64($0, 0) }
            for id in ids {
                try changeEpisodeFacts(episodeID: id, SyncEpisodeChange(played: false, position: 0, lastPlayed: .cleared))
            }
        }
    }

    // MARK: - Episodes of unfollowed shows held by lists

    /// Adds an episode of a show that isn't followed a list: its row is made if it has
    /// none, and it is the list's member as any episode is. Returns whether the list didn't
    /// hold it yet.
    @discardableResult
    public func addHeldEpisode(_ episode: PodcastEpisode, feedURL: String, toList listID: Int64, shown: Bool) throws -> Bool {
        try withSyncListWrites(lists: [listID]) {
            var drawn = episode
            if drawn.previewFeedURL == nil { drawn.previewFeedURL = feedURL }
            let id = try keepEpisode(drawn).id
            return try addEpisodesToList(listID: listID, episodeIDs: [id], showingAnyway: shown ? [id] : []) > 0
        }
    }

    /// Several episodes into a list in one write, those drawn from a feed (`held`) given
    /// their rows first, for a Select All of thousands. Returns how many the list didn't hold
    /// yet.
    public func addToList(
        listID: Int64,
        episodeIDs: [Int64],
        showingAnyway: Set<Int64> = [],
        held: [(episode: PodcastEpisode, shown: Bool)] = []
    ) throws -> Int {
        return try withSyncListWrites(lists: [listID]) {
            try inTransaction {
                var library = episodeIDs
                var shown = showingAnyway
                for (episode, isShown) in held {
                    let id = try keepEpisode(episode).id
                    library.append(id)
                    if isShown { shown.insert(id) }
                }
                return try addEpisodesToList(listID: listID, episodeIDs: library, showingAnyway: shown)
            }
        }
    }

    /// Saved several episodes, or takes the saved mark off them, in one write. One drawn
    /// from a feed gets its row when it is saved; with no row it has no saved mark to take.
    public func setSaved(_ episodes: [PodcastEpisode], isSaved: Bool) throws {
        try withSyncEpisodeBatch {
            for episode in episodes {
                if episode.isPreview {
                    guard let feedURL = episode.previewFeedURL else { continue }
                    if isSaved {
                        try setEpisodeSaved(episodeID: try keepEpisode(episode).id, isSaved: true)
                    } else if let id = try episodeID(feedURL: feedURL, episodeGUID: episode.guid) {
                        try setEpisodeSaved(episodeID: id, isSaved: false)
                    }
                } else {
                    try setEpisodeSaved(episodeID: episode.id, isSaved: isSaved)
                }
            }
        }
    }

    /// The place a list's next hand-added episode takes.
    func nextListMemberPosition(listID: Int64) throws -> Int64 {
        try syncRows(
            "SELECT COALESCE(MAX(position) + 1, 0) FROM episode_list_members WHERE list_id = ?;",
            [.int(listID)]
        ) { sqlite3_column_int64($0, 0) }.first ?? 0
    }

    /// Takes an episode named by its feed and GUID out of a list.
    public func removeHeldEpisode(feedURL: String, episodeGUID: String, fromList listID: Int64) throws {
        guard let id = try episodeID(feedURL: feedURL, episodeGUID: episodeGUID) else { return }
        try removeEpisodeFromList(listID: listID, episodeID: id)
    }

    /// Takes several episodes out of a list in one write. `held`: ones in hand that may still
    /// carry the id they were drawn with.
    func removeFromList(listID: Int64, episodeIDs: [Int64], held: [PodcastEpisode]) throws {
        try withSyncListWrites(lists: [listID]) {
            try inTransaction {
                for episodeID in episodeIDs {
                    try removeEpisodeFromList(listID: listID, episodeID: episodeID)
                }
                for episode in held {
                    if !episode.isPreview {
                        try removeEpisodeFromList(listID: listID, episodeID: episode.id)
                    } else if let feedURL = episode.previewFeedURL {
                        try removeHeldEpisode(feedURL: feedURL, episodeGUID: episode.guid, fromList: listID)
                    }
                }
            }
        }
    }

    private func touchListForSavedMembers(_ listID: Int64) throws {
        try syncRun(
            "UPDATE episode_lists SET updated_at = ? WHERE id = ?;",
            [.double(Date().timeIntervalSince1970), .int(listID)]
        )
    }

    /// What each list that takes any unfollowed show's episodes takes, by list id.
    private func unfollowedChoices(where condition: String, _ binds: [SyncBind]) throws -> [Int64: UnfollowedChoice] {
        let rows = try syncRows(
            """
            SELECT id, includes_unsubscribed, unsubscribed_shows FROM episode_lists
            WHERE (includes_unsubscribed != 0 OR unsubscribed_shows != '') AND \(condition);
            """, binds
        ) { statement -> (Int64, UnfollowedChoice) in
            let keys = UnfollowedChoice.keys(storage: self.optionalString(from: statement, column: 2))
            return (sqlite3_column_int64(statement, 0), sqlite3_column_int(statement, 1) != 0 ? .all : .shows(keys))
        }
        return Dictionary(rows, uniquingKeysWith: { first, _ in first })
    }

    /// The lists limited to shows that take what is kept of this unfollowed show, picked or
    /// as one of every such show, and so have something to lose or gain when it is
    /// followed: what a follow asks about. By name. None where
    /// nothing of the show is kept. Not a list that had the show among its own when it was
    /// unfollowed: its field still names the show, which comes back whole whatever is
    /// answered, so there is nothing to ask of it.
    public func listsTakingUnfollowedShow(feedURL: String) throws -> [String] {
        let key = FeedIdentity.key(for: feedURL)
        let taking = try unfollowedChoices(where: "has_show_scope = 1", []).filter { $0.value.takes(key) }
        guard !taking.isEmpty, let showID = try existingShowID(forFeedURL: feedURL), try !isFollowed(showID: showID),
              try !unfollowedGroupEpisodes(showID: showID).isEmpty else { return [] }
        return try syncRows("SELECT id, title, sync_id FROM episode_lists ORDER BY display_order, id;", []) {
            (id: sqlite3_column_int64($0, 0), title: string(from: $0, column: 1), syncID: self.optionalString(from: $0, column: 2))
        }
        .filter { list in
            guard taking[list.id] != nil else { return false }
            guard let syncID = list.syncID else { return true }
            return try syncFields(of: .list(syncID: syncID))[SyncListField.show + key]?.value.boolValue != true
        }
        .map(\.title)
    }

    /// A show just followed: what each list that took what was kept of it (picked, or as one
    /// of every unfollowed show) takes now. With `.wholeShow` a list limited to shows has
    /// the show among them; with `.keptEpisodes` (the
    /// default where nobody is asked) the episodes that were kept of it become the list's
    /// hand-added ones, and the show is not added. A list not limited to shows takes the kept
    /// episodes either way, unless it is the whole library, which has the show anyway. A
    /// pick is spent; every unfollowed show stays every one. A change to the list, so it is
    /// stamped. Call once the show's episodes are saved.
    func carryUnfollowedPick(intoShowWithFeedURL feedURL: String, carrying: UnfollowedPickCarry, kept keptBefore: Set<String>? = nil) throws {
        try withSyncListWrites {
            let key = FeedIdentity.key(for: feedURL)
            let taking = try unfollowedChoices(where: "1", []).filter { $0.value.takes(key) }
            guard !taking.isEmpty, let showID = try existingShowID(forFeedURL: feedURL) else { return }
            let scopes = Dictionary(
                try syncRows("SELECT id, has_show_scope, has_source_scope, is_snapshot FROM episode_lists;", []) {
                    (
                        sqlite3_column_int64($0, 0),
                        (shows: sqlite3_column_int($0, 1) != 0, limited: sqlite3_column_int($0, 2) != 0 || sqlite3_column_int($0, 3) != 0)
                    )
                },
                uniquingKeysWith: { first, _ in first }
            )
            // What was kept of it, oldest first.
            // As read before the follow where the caller did (`keptEpisodeGUIDs`): a mark
            // whose episode had no row here until the feed brought it was not kept here.
            let kept = try unfollowedGroupEpisodes(showID: showID).reversed().map { (guid: $0.guid, id: $0.id) }
                .filter { keptBefore?.contains($0.guid) ?? true }
            let syncIDs = Dictionary(
                try syncRows("SELECT id, sync_id FROM episode_lists WHERE sync_id IS NOT NULL;", []) {
                    (sqlite3_column_int64($0, 0), string(from: $0, column: 1))
                },
                uniquingKeysWith: { first, _ in first }
            )
            try inTransaction {
                for (listID, choice) in taking.sorted(by: { $0.key < $1.key }) {
                    guard let scope = scopes[listID] else { continue }
                    if scope.shows, carrying == .wholeShow {
                        try syncRun(
                            "INSERT OR IGNORE INTO episode_list_shows (list_id, show_id) VALUES (?, ?);",
                            [.int(listID), .int(showID)]
                        )
                    } else if scope.shows || scope.limited, !kept.isEmpty {
                        // Added by hand now, so held to the list's settings as the group's were;
                        // one taken out of the list by hand stays out, which the list's field
                        // says whether or not its row is still there.
                        let fields = try syncIDs[listID].map { try syncFields(of: .list(syncID: $0)) } ?? [:]
                        var position = try nextListMemberPosition(listID: listID)
                        for (guid, episodeID) in kept {
                            let element = Self.syncListElement(feedKey: key, guid: guid)
                            if fields[SyncListField.member + element]?.value.stringValue == "out" { continue }
                            try syncRun(
                                """
                                INSERT OR IGNORE INTO episode_list_members (list_id, episode_id, disposition, position)
                                VALUES (?, ?, 'included', ?);
                                """,
                                [.int(listID), .int(episodeID), .int(position)]
                            )
                            position += 1
                        }
                        try touchListForSavedMembers(listID)
                    }
                    if case .shows(let keys) = choice {
                        try updateEpisodeListUnfollowedShows(id: listID, keys: keys.subtracting([key]))
                    }
                }
            }
        }
    }

    /// A show about to be unfollowed: a list limited to shows that had it has it picked
    /// among the unfollowed shows, so what is kept of it stays in the list. Not one that
    /// takes every unfollowed show, which has it anyway. Call before the show is deleted.
    func pickUnfollowed(showID: Int64) throws {
        try withSyncListWrites {
            let feeds = try syncRows("SELECT feed_url FROM shows WHERE id = ?;", [.int(showID)]) {
                string(from: $0, column: 0)
            }
            guard let feedURL = feeds.first else { return }
            let key = FeedIdentity.key(for: feedURL)
            let lists = try syncRows(
                """
                SELECT l.id, l.unsubscribed_shows FROM episode_lists l
                JOIN episode_list_shows ls ON ls.list_id = l.id
                WHERE ls.show_id = ? AND l.has_show_scope = 1 AND l.includes_unsubscribed = 0;
                """, [.int(showID)]
            ) { (sqlite3_column_int64($0, 0), UnfollowedChoice.keys(storage: self.optionalString(from: $0, column: 1))) }
            for (listID, keys) in lists {
                try updateEpisodeListUnfollowedShows(id: listID, keys: keys.union([key]))
            }
        }
    }

    /// Each hand-added library episode's place in its list, by episode id, for As Added to set
    /// the saved ones among them.
    public func listMemberPositions(listID: Int64) throws -> [Int64: Int] {
        let rows = try syncRows(
            "SELECT episode_id, position FROM episode_list_members WHERE list_id = ? AND disposition != 'excluded';",
            [.int(listID)]
        ) { (sqlite3_column_int64($0, 0), Int(sqlite3_column_int64($0, 1))) }
        return Dictionary(rows, uniquingKeysWith: { first, _ in first })
    }

    /// How many of a show's episodes lists hold by hand, for the unfollow alert to say
    /// they stay.
    func handAddedEpisodeCount(showID: Int64) throws -> Int {
        try syncRows(
            """
            SELECT COUNT(DISTINCT e.id) FROM episodes e
            JOIN episode_list_members m ON m.episode_id = e.id AND m.disposition != 'excluded'
            WHERE e.show_id = ?;
            """,
            [.int(showID)]
        ) { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
    }
}

extension PodcastDatabase {
    /// An audition's place or save is a fact of its episode's record, which says nothing of
    /// what the row is drawn from: the episode's `snap` is written with it (once, before the
    /// fact, as Up Next and a list's held add write theirs), so a device that never auditioned
    /// it can make the row and show the place or save.
    func writeAuditionSnapshot(feedURL: String, episode: PodcastEpisode) throws {
        let ref = SyncFieldRef(.episode(feedKey: FeedIdentity.key(for: feedURL), guid: episode.guid), SyncListField.snapshot)
        guard try syncField(ref.record, ref.field) == nil else { return }
        var drawn = episode
        if drawn.previewFeedURL == nil { drawn.previewFeedURL = feedURL }
        guard let snap = syncSnapshot(of: drawn) else { return }
        _ = try writeSyncFields([(ref, .value(snap))])
    }
}
