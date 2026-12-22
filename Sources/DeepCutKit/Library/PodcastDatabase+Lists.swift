// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

private extension Set where Element == Int64 {
    var singleElement: Int64? {
        count == 1 ? first : nil
    }
}

extension PodcastDatabase {
    /// Saves a new episode list and returns its row id, so callers that need to attach a
    /// membership overlay (a snapshot's included episodes) can do so in the same flow.
    @discardableResult
    public func saveEpisodeList(
        title: String,
        showID: Int64?,
        selectedShowIDs: Set<Int64>? = nil,
        selectedListIDs: Set<Int64> = [],
        sort: EpisodeSortOption,
        filter: EpisodeFilterOption,
        downloadedOnly: Bool,
        savedOnly: Bool = false,
        transcriptOnly: Bool = false,
        bookmarksOnly: Bool = false,
        seasonsOnly: Bool = false,
        season: Int? = nil,
        dateFilter: EpisodeDateFilter = .any,
        lengthFilter: EpisodeLengthFilter = .any,
        showHidden: Bool,
        searchText: String,
        randomSeed: UInt64?
    ) throws -> Int64 {
        return try withSyncListWrites(lists: []) {
            let sql = """
            INSERT INTO episode_lists (
                title,
                entity_type,
                show_id,
                sort_option,
                filter_option,
                downloaded_only,
                saved_only,
                show_hidden,
                search_text,
                random_seed,
                date_filter,
                display_order,
                created_at,
                updated_at
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, COALESCE((SELECT MAX(display_order) + 1 FROM episode_lists), 0), ?, ?);
            """

            return try inTransaction {
                var statement: OpaquePointer?
                try prepare(sql: sql, into: &statement)
                defer { sqlite3_finalize(statement) }

                bind(text: title, to: statement, at: 1)
                bind(text: ListEntityType.episodes.rawValue, to: statement, at: 2)
                if let showID {
                    sqlite3_bind_int64(statement, 3, showID)
                } else {
                    sqlite3_bind_null(statement, 3)
                }
                bind(text: sort.rawValue, to: statement, at: 4)
                bind(text: filter.rawValue, to: statement, at: 5)
                sqlite3_bind_int(statement, 6, downloadedOnly ? 1 : 0)
                sqlite3_bind_int(statement, 7, savedOnly ? 1 : 0)
                sqlite3_bind_int(statement, 8, showHidden ? 1 : 0)
                bind(text: searchText, to: statement, at: 9)
                bind(text: randomSeed.map(String.init), to: statement, at: 10)
                bind(text: dateFilter.storageString, to: statement, at: 11)
                let now = Date().timeIntervalSince1970
                sqlite3_bind_double(statement, 12, now)
                sqlite3_bind_double(statement, 13, now)

                try stepDone(statement)
                let listID = sqlite3_last_insert_rowid(db)
                try saveEpisodeListLengthFilter(lengthFilter, listID: listID)
                try saveEpisodeListTranscriptOnly(transcriptOnly, listID: listID)
                try saveEpisodeListBookmarksOnly(bookmarksOnly, listID: listID)
                try saveEpisodeListSeasons(seasonsOnly: seasonsOnly, season: season, listID: listID)
                try saveEpisodeListShowScope(listID: listID, selectedShowIDs: selectedShowIDs)
                try saveEpisodeListListSources(listID: listID, selectedListIDs: selectedListIDs)
                return listID
            }
        }
    }

    /// The list's length filter, written apart from the rest of its row.
    private func saveEpisodeListLengthFilter(_ filter: EpisodeLengthFilter, listID: Int64) throws {
        var statement: OpaquePointer?
        try prepare(sql: "UPDATE episode_lists SET length_filter = ? WHERE id = ?;", into: &statement)
        defer { sqlite3_finalize(statement) }
        bind(text: filter.storageString, to: statement, at: 1)
        sqlite3_bind_int64(statement, 2, listID)
        try stepDone(statement)
    }

    /// The list's Has Transcript, written apart from the rest of its row.
    private func saveEpisodeListTranscriptOnly(_ transcriptOnly: Bool, listID: Int64) throws {
        try syncRun("UPDATE episode_lists SET transcript_only = ? WHERE id = ?;", [.int(transcriptOnly ? 1 : 0), .int(listID)])
    }

    /// The list's Has Bookmarks, written apart from the rest of its row.
    private func saveEpisodeListBookmarksOnly(_ bookmarksOnly: Bool, listID: Int64) throws {
        try syncRun("UPDATE episode_lists SET bookmarks_only = ? WHERE id = ?;", [.int(bookmarksOnly ? 1 : 0), .int(listID)])
    }

    /// The list's Has Seasons and season, written apart from the rest of its row.
    private func saveEpisodeListSeasons(seasonsOnly: Bool, season: Int?, listID: Int64) throws {
        try syncRun(
            "UPDATE episode_lists SET seasons_only = ?, season = ? WHERE id = ?;",
            [.int(seasonsOnly ? 1 : 0), .int(season.map(Int64.init)), .int(listID)]
        )
    }

    /// Marks a list as one that was filtered to Up Next, as a backup or another device's
    /// record from an older build has it: `retireUpNextLists` then deals with it.
    func markEpisodeListFilteredToUpNext(listID: Int64) throws {
        try syncRun("UPDATE episode_lists SET queued_only = 1 WHERE id = ?;", [.int(listID)])
    }

    /// A list can no longer be filtered to Up Next or put in its order:
    /// such a list looked like the queue, and adding to it queued nothing. Up Next is the
    /// root's own name now. A list whose only narrowing was that filter is deleted, as
    /// without it it would be the whole library; one with other settings keeps them and
    /// loses the filter; Play Order becomes newest first. The column stays, read by nothing
    /// else, so a record from a device that still has the filter can be told. Returns how
    /// many lists were deleted.
    @discardableResult
    public func retireUpNextLists() throws -> Int {
        return try withSyncListWrites {
            try inTransaction {
                try syncRun(
                    "UPDATE episode_lists SET sort_option = ? WHERE sort_option = 'queueOrder';",
                    [.text(EpisodeSortOption.newestFirst.rawValue)]
                )
                let marked = try syncRows("SELECT id FROM episode_lists WHERE queued_only != 0;", []) {
                    sqlite3_column_int64($0, 0)
                }
                guard !marked.isEmpty else { return 0 }
                let lists = try loadEpisodeLists()
                var deleted = 0
                for id in marked {
                    if let list = lists.first(where: { $0.id == id }), list.holdsWholeLibrary {
                        try deleteEpisodeList(id: id)
                        deleted += 1
                    } else {
                        try syncRun("UPDATE episode_lists SET queued_only = 0 WHERE id = ?;", [.int(id)])
                    }
                }
                return deleted
            }
        }
    }

    public func loadEpisodeLists() throws -> [EpisodeList] {
        // Two batch lookups instead of N+1 per-list queries. loadEpisodeLists
        // is called on every list-view entry (via loadShowsForSelector), so
        // N+1 here adds noticeable DB-actor pressure on libraries with many
        // saved smart lists.
        let allShowScopes = try loadAllEpisodeListShowScopes()
        let allListSources = try loadAllEpisodeListListSources()
        let allMembers = try loadAllEpisodeListMembers()

        let sql = """
        SELECT
            id,
            title,
            entity_type,
            show_id,
            sort_option,
            filter_option,
            downloaded_only,
            show_hidden,
            search_text,
            random_seed,
            display_order,
            created_at,
            updated_at,
            is_snapshot,
            has_show_scope,
            date_filter,
            has_source_scope,
            saved_only,
            icon,
            length_filter,
            subscribed_only,
            library_preview,
            library_covers,
            library_collapses_finished,
            queued_only,
            includes_unsubscribed,
            unsubscribed_shows,
            transcript_only,
            bookmarks_only,
            seasons_only,
            season,
            list_group
        FROM episode_lists
        WHERE entity_type = ?
        ORDER BY display_order ASC, updated_at DESC, id DESC;
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        bind(text: ListEntityType.episodes.rawValue, to: statement, at: 1)

        var rows: [EpisodeList] = []
        while try nextRow(statement) {
            let sortRaw = string(from: statement, column: 4)
            let filterRaw = string(from: statement, column: 5)
            // Fall back rather than silently dropping the list row: enum
            // cases come and go across builds, and we don't want a build
            // mismatch to make user-created smart lists vanish from the
            // library. The raw value stays in the DB so the list recovers its
            // original filter the next time a build that knows the case loads
            // it. A legacy "downloaded" filter written by an older build is
            // folded on the next launch's schema pass; until then it reads as
            // its nearest current shape.
            let sort = EpisodeSortOption(rawValue: sortRaw) ?? .newestFirst
            let resolvedFilter = EpisodeFilterOption.resolvingLegacy(
                rawValue: filterRaw,
                hidePlayed: false,
                downloadedOnly: sqlite3_column_int(statement, 6) != 0
            )
            let filter = resolvedFilter.filter

            let entityTypeRaw = string(from: statement, column: 2)
            guard let entityType = ListEntityType(rawValue: entityTypeRaw) else {
                continue
            }

            let randomSeedString = optionalString(from: statement, column: 9)
            let randomSeed = randomSeedString.flatMap(UInt64.init)

            let listID = sqlite3_column_int64(statement, 0)
            // A scoped list whose shows have all been unfollowed has no scope rows left; it is
            // limited to no shows, not to every show.
            let hasShowScope = sqlite3_column_int(statement, 14) != 0
            let selectedListIDs = allListSources[listID] ?? []
            // Likewise a list drawn only from source lists that have all been deleted holds
            // nothing, not every episode: it reads as limited to no shows.
            let hasLostSources = sqlite3_column_int(statement, 16) != 0 && selectedListIDs.isEmpty
            // The old `show_id` column is not read: no field carries it, so a list set to All
            // Shows on another device would still read here as limited to the show it names.
            let selectedShowIDs: Set<Int64>? = hasShowScope
                ? allShowScopes[listID] ?? []
                : allShowScopes[listID] ?? (hasLostSources ? [] : nil)
            let members = allMembers[listID]

            rows.append(
                EpisodeList(
                    id: listID,
                    title: string(from: statement, column: 1),
                    showID: selectedShowIDs?.singleElement,
                    selectedShowIDs: selectedShowIDs,
                    selectedListIDs: selectedListIDs,
                    sortOption: sort,
                    filterOption: filter,
                    downloadedOnly: resolvedFilter.downloadedOnly,
                    savedOnly: sqlite3_column_int(statement, 17) != 0,
                    transcriptOnly: sqlite3_column_int(statement, 27) != 0,
                    bookmarksOnly: sqlite3_column_int(statement, 28) != 0,
                    seasonsOnly: sqlite3_column_int(statement, 29) != 0,
                    season: sqlite3_column_type(statement, 30) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(statement, 30)),
                    showHidden: sqlite3_column_int(statement, 7) != 0,
                    searchText: string(from: statement, column: 8),
                    randomSeed: randomSeed,
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 11)),
                    updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 12)),
                    displayOrder: Int(sqlite3_column_int(statement, 10)),
                    entityType: entityType,
                    dateFilter: EpisodeDateFilter(storageString: optionalString(from: statement, column: 15)),
                    lengthFilter: EpisodeLengthFilter(storageString: optionalString(from: statement, column: 19)),
                    followedOnly: sqlite3_column_int(statement, 20) != 0,
                    includesUnfollowed: sqlite3_column_int(statement, 25) != 0,
                    unfollowedShowKeys: UnfollowedChoice.keys(storage: optionalString(from: statement, column: 26)),
                    libraryPreview: LibraryListPreviewPlan.amount(Int(sqlite3_column_int(statement, 21))),
                    libraryCovers: LibraryCoverSize.read(Int(sqlite3_column_int(statement, 22))).covers,
                    libraryCoverSize: LibraryCoverSize.read(Int(sqlite3_column_int(statement, 22))).size,
                    libraryCollapsesFinished: sqlite3_column_type(statement, 23) == SQLITE_NULL
                        ? nil
                        : sqlite3_column_int(statement, 23) != 0,
                    icon: ListIcon(storageString: optionalString(from: statement, column: 18)),
                    includedEpisodeIDs: members?.included ?? [],
                    excludedEpisodeIDs: members?.excluded ?? [],
                    shownEpisodeIDs: members?.shown ?? [],
                    isSnapshot: sqlite3_column_int(statement, 13) != 0,
                    groupID: optionalString(from: statement, column: 31).flatMap { $0.isEmpty ? nil : $0 }
                )
            )
        }

        return rows
    }

    public func renameEpisodeList(id: Int64, title: String) throws {
        try withSyncListWrites(lists: [id]) {
            let sql = """
            UPDATE episode_lists
            SET title = ?, updated_at = ?
            WHERE id = ?;
            """

            var statement: OpaquePointer?
            try prepare(sql: sql, into: &statement)
            defer { sqlite3_finalize(statement) }

            bind(text: title, to: statement, at: 1)
            sqlite3_bind_double(statement, 2, Date().timeIntervalSince1970)
            sqlite3_bind_int64(statement, 3, id)
            try stepDone(statement)
        }
    }

    /// Whether the list takes in Unfollowed Episodes as a group. A change to what it holds.
    public func updateEpisodeListIncludesUnfollowed(id: Int64, includes: Bool) throws {
        try withSyncListWrites(lists: [id]) {
            try syncRun(
                "UPDATE episode_lists SET includes_unsubscribed = ?, updated_at = ? WHERE id = ? AND includes_unsubscribed != ?;",
                [.int(includes ? 1 : 0), .double(Date().timeIntervalSince1970), .int(id), .int(includes ? 1 : 0)]
            )
        }
    }

    /// The unfollowed shows a list takes one by one. A change to what it holds.
    public func updateEpisodeListUnfollowedShows(id: Int64, keys: Set<String>) throws {
        try withSyncListWrites(lists: [id]) {
            let stored = UnfollowedChoice.storage(keys)
            try syncRun(
                "UPDATE episode_lists SET unsubscribed_shows = ?, updated_at = ? WHERE id = ? AND unsubscribed_shows != ?;",
                [.text(stored), .double(Date().timeIntervalSince1970), .int(id), .text(stored)]
            )
        }
    }

    /// Written on its own beside the list's row, as its length filter is.
    public func updateEpisodeListFollowedOnly(id: Int64, followedOnly: Bool) throws {
        try withSyncListWrites(lists: [id]) {
            try syncRun(
                "UPDATE episode_lists SET subscribed_only = ? WHERE id = ? AND subscribed_only != ?;",
                [.int(followedOnly ? 1 : 0), .int(id), .int(followedOnly ? 1 : 0)]
            )
        }
    }

    /// How many of the list's first episodes the library shows under its name. Not a change to
    /// what the list holds, so `updated_at` stays.
    public func updateEpisodeListLibraryPreview(id: Int64, amount: Int) throws {
        try withSyncListWrites(lists: [id]) {
            let amount = LibraryListPreviewPlan.amount(amount)
            try syncRun(
                "UPDATE episode_lists SET library_preview = ? WHERE id = ? AND library_preview != ?;",
                [.int(Int64(amount)), .int(id), .int(Int64(amount))]
            )
        }
    }

    /// Whether the library shows the list's preview as a band of covers, and how big
    /// (`LibraryCoverSize`, one stored number). Not a change to what the list holds, so
    /// `updated_at` stays.
    public func updateEpisodeListLibraryCovers(id: Int64, covers: Bool, size: LibraryCoverSize = .small) throws {
        let stored = Int64(LibraryCoverSize.stored(covers: covers, size: size))
        try withSyncListWrites(lists: [id]) {
            try syncRun(
                "UPDATE episode_lists SET library_covers = ? WHERE id = ? AND library_covers != ?;",
                [.int(stored), .int(id), .int(stored)]
            )
        }
    }

    /// Collapse Finished for the list's preview in the library. Not a change to what the list
    /// holds, so `updated_at` stays.
    public func updateEpisodeListCollapsesFinished(id: Int64, collapses: Bool) throws {
        try withSyncListWrites(lists: [id]) {
            try syncRun(
                "UPDATE episode_lists SET library_collapses_finished = ? WHERE id = ? AND library_collapses_finished IS NOT ?;",
                [.int(collapses ? 1 : 0), .int(id), .int(collapses ? 1 : 0)]
            )
        }
    }

    /// Takes in the amounts a device kept for itself before they were the lists' own. A list
    /// that has one already keeps it.
    public func carryOverLibraryPreviews(_ amounts: [Int64: Int]) throws {
        try withSyncListWrites(lists: Set(amounts.keys)) {
            try inTransaction {
                for (id, amount) in amounts {
                    let amount = LibraryListPreviewPlan.amount(amount)
                    guard amount > 0 else { continue }
                    try syncRun(
                        "UPDATE episode_lists SET library_preview = ? WHERE id = ? AND library_preview = 0;",
                        [.int(Int64(amount)), .int(id)]
                    )
                }
            }
        }
    }

    /// Sets the list's icon, or puts back its default with nil. Not a change to what the list
    /// holds, so `updated_at` stays.
    public func updateEpisodeListIcon(id: Int64, icon: ListIcon?) throws {
        try withSyncListWrites(lists: [id]) {
            let sql = "UPDATE episode_lists SET icon = ? WHERE id = ?;"

            var statement: OpaquePointer?
            try prepare(sql: sql, into: &statement)
            defer { sqlite3_finalize(statement) }

            bind(text: icon?.storageString, to: statement, at: 1)
            sqlite3_bind_int64(statement, 2, id)
            try stepDone(statement)
        }
    }

    public func updateEpisodeListQuery(
        id: Int64,
        sort: EpisodeSortOption,
        filter: EpisodeFilterOption,
        downloadedOnly: Bool,
        savedOnly: Bool = false,
        transcriptOnly: Bool = false,
        bookmarksOnly: Bool = false,
        seasonsOnly: Bool = false,
        season: Int? = nil,
        dateFilter: EpisodeDateFilter = .any,
        lengthFilter: EpisodeLengthFilter = .any,
        showHidden: Bool,
        searchText: String,
        randomSeed: UInt64?,
        selectedShowIDs: Set<Int64>? = nil,
        selectedListIDs: Set<Int64> = []
    ) throws {
        try withSyncListWrites(lists: [id]) {
            try inTransaction {
                try validateEpisodeListListSources(parentID: id, selectedListIDs: selectedListIDs)

                let sql = """
                UPDATE episode_lists
                SET sort_option = ?,
                    filter_option = ?,
                    downloaded_only = ?,
                    saved_only = ?,
                    show_hidden = ?,
                    search_text = ?,
                    random_seed = ?,
                    show_id = ?,
                    date_filter = ?,
                    updated_at = ?
                WHERE id = ?;
                """

                var statement: OpaquePointer?
                try prepare(sql: sql, into: &statement)
                defer { sqlite3_finalize(statement) }

                bind(text: sort.rawValue, to: statement, at: 1)
                bind(text: filter.rawValue, to: statement, at: 2)
                sqlite3_bind_int(statement, 3, downloadedOnly ? 1 : 0)
                sqlite3_bind_int(statement, 4, savedOnly ? 1 : 0)
                sqlite3_bind_int(statement, 5, showHidden ? 1 : 0)
                bind(text: searchText, to: statement, at: 6)
                bind(text: randomSeed.map(String.init), to: statement, at: 7)
                // The old single-show column, no longer read (`loadEpisodeLists`): cleared.
                sqlite3_bind_null(statement, 8)
                bind(text: dateFilter.storageString, to: statement, at: 9)
                sqlite3_bind_double(statement, 10, Date().timeIntervalSince1970)
                sqlite3_bind_int64(statement, 11, id)
                try stepDone(statement)
                try saveEpisodeListLengthFilter(lengthFilter, listID: id)
                try saveEpisodeListTranscriptOnly(transcriptOnly, listID: id)
                try saveEpisodeListBookmarksOnly(bookmarksOnly, listID: id)
                try saveEpisodeListSeasons(seasonsOnly: seasonsOnly, season: season, listID: id)
                try saveEpisodeListShowScope(listID: id, selectedShowIDs: selectedShowIDs)
                try saveEpisodeListListSources(listID: id, selectedListIDs: selectedListIDs)
            }
        }
    }

    private func loadAllEpisodeListShowScopes() throws -> [Int64: Set<Int64>] {
        let sql = "SELECT list_id, show_id FROM episode_list_shows;"

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        var result: [Int64: Set<Int64>] = [:]
        while try nextRow(statement) {
            let listID = sqlite3_column_int64(statement, 0)
            let showID = sqlite3_column_int64(statement, 1)
            result[listID, default: []].insert(showID)
        }
        return result
    }

    // MARK: - Membership overlay

    /// A member's `disposition`: `included` and `excluded` add to and take from the list's base,
    /// and `shown` is included whatever the list's settings say (added with Add Anyway).
    struct EpisodeListMembership: Sendable {
        var included: Set<Int64> = []
        var excluded: Set<Int64> = []
        /// Also in `included`.
        var shown: Set<Int64> = []

        init(included: Set<Int64> = [], excluded: Set<Int64> = [], shown: Set<Int64> = []) {
            self.included = included
            self.excluded = excluded
            self.shown = shown
        }
    }

    /// One batch read of every list's membership overlay, keyed by list id — mirrors
    /// `loadAllEpisodeListShowScopes` so `loadEpisodeLists` stays free of N+1 queries.
    private func loadAllEpisodeListMembers() throws -> [Int64: EpisodeListMembership] {
        let sql = "SELECT list_id, episode_id, disposition FROM episode_list_members;"

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        var result: [Int64: EpisodeListMembership] = [:]
        while try nextRow(statement) {
            let listID = sqlite3_column_int64(statement, 0)
            let episodeID = sqlite3_column_int64(statement, 1)
            let disposition = string(from: statement, column: 2)
            if disposition == "excluded" {
                result[listID, default: EpisodeListMembership()].excluded.insert(episodeID)
            } else {
                result[listID, default: EpisodeListMembership()].included.insert(episodeID)
                if disposition == "shown" {
                    result[listID, default: EpisodeListMembership()].shown.insert(episodeID)
                }
            }
        }
        return result
    }

    /// Adds an episode to a list's result: force-includes it and clears any prior exclusion.
    /// Idempotent — a base-query episode gets a harmless redundant `included` row.
    func addEpisodeToList(listID: Int64, episodeID: Int64) throws {
        try addEpisodesToList(listID: listID, episodeIDs: [episodeID])
    }

    /// Batch form, in one transaction: a multi-select add is all-or-nothing rather than a sequence
    /// of separate writes that can be interrupted part-way through. Those in `showingAnyway` are
    /// shown whatever the list's settings say. Returns how many weren't already in the list by
    /// hand, so "Added 3" isn't said of three it already held.
    @discardableResult
    public func addEpisodesToList(listID: Int64, episodeIDs: [Int64], showingAnyway: Set<Int64> = []) throws -> Int {
        return try withSyncListWrites(lists: [listID]) {
            guard !episodeIDs.isEmpty else {
                return 0
            }
            var added = 0

            // One taken out before goes in at the end, as any added episode does: its excluded
            // row's place (0) kept, it stood first (found by the real-path conformance).
            let sql = """
            INSERT INTO episode_list_members (list_id, episode_id, disposition, position)
            VALUES (?1, ?2, ?3, ?4)
            ON CONFLICT(list_id, episode_id) DO UPDATE SET disposition = excluded.disposition,
                position = CASE WHEN episode_list_members.disposition = 'excluded' THEN excluded.position
                                ELSE episode_list_members.position END;
            """

            try inTransaction {
                // The next place, read once: read for each row, thousands added at once (a Select
                // All) scanned the list's members thousands of times.
                var position = try nextListMemberPosition(listID: listID)
                // Both statements prepared once and reset for each episode.
                var heldCheck: OpaquePointer?
                try prepare(sql: "SELECT 1 FROM episode_list_members WHERE list_id = ? AND episode_id = ? AND disposition != 'excluded';",
                            into: &heldCheck)
                defer { sqlite3_finalize(heldCheck) }
                var statement: OpaquePointer?
                try prepare(sql: sql, into: &statement)
                defer { sqlite3_finalize(statement) }
                for episodeID in episodeIDs {
                    sqlite3_reset(heldCheck)
                    sqlite3_bind_int64(heldCheck, 1, listID)
                    sqlite3_bind_int64(heldCheck, 2, episodeID)
                    if try !nextRow(heldCheck) { added += 1 }
                    sqlite3_reset(statement)
                    sqlite3_bind_int64(statement, 1, listID)
                    sqlite3_bind_int64(statement, 2, episodeID)
                    bind(text: showingAnyway.contains(episodeID) ? "shown" : "included", to: statement, at: 3)
                    sqlite3_bind_int64(statement, 4, position)
                    try stepDone(statement)
                    position += 1
                }
                try touchEpisodeList(id: listID)
            }
            return added
        }
    }

    /// How many episodes have been taken out of a list by hand (Remove from List).
    public func excludedEpisodeCount(listID: Int64) throws -> Int {
        try orderedListMemberIDs(listID: listID).excluded.count
    }

    /// Puts back every episode removed from a list by hand: each is in the list again if the
    /// list's settings still select it. Returns how many.
    @discardableResult
    public func restoreExcludedEpisodes(listID: Int64) throws -> Int {
        return try withSyncListWrites(lists: [listID]) {
            let count = try excludedEpisodeCount(listID: listID)
            guard count > 0 else { return 0 }
            var statement: OpaquePointer?
            try prepare(sql: "DELETE FROM episode_list_members WHERE list_id = ? AND disposition = 'excluded';", into: &statement)
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, listID)
            try stepDone(statement)
            // And in the list's fields, the removals of episodes of shows not here, which the
            // tables can't show.
            try forgetSyncListRemovals(listID: listID)
            try touchEpisodeList(id: listID)
            return count
        }
    }

    /// Removes an episode from a list's result: force-excludes it, overriding both the base
    /// query and any prior inclusion. Set-algebra semantics mean this needs no knowledge of
    /// the base set — `(base ∪ included) − excluded` drops it either way. An episode of a show
    /// that isn't followed is in a list only by hand, so it is simply no longer its member.
    public func removeEpisodeFromList(listID: Int64, episodeID: Int64) throws {
        try withSyncListWrites(lists: [listID]) {
            let ofUnfollowedShow = try !syncRows(
                "SELECT 1 FROM episodes e WHERE e.id = ? AND e.show_id IN (\(Self.unfollowedShowIDsSQL));",
                [.int(episodeID)]
            ) { _ in true }.isEmpty
            if ofUnfollowedShow {
                try syncRun("DELETE FROM episode_list_members WHERE list_id = ? AND episode_id = ?;", [.int(listID), .int(episodeID)])
            } else {
                try syncRun(
                    """
                    INSERT INTO episode_list_members (list_id, episode_id, disposition, position)
                    VALUES (?, ?, 'excluded', 0)
                    ON CONFLICT(list_id, episode_id) DO UPDATE SET disposition = 'excluded';
                    """,
                    [.int(listID), .int(episodeID)]
                )
            }
            try touchEpisodeList(id: listID)
        }
    }

    /// Freezes an ordered episode list into a list as `included` members with ascending
    /// `position` (a frozen list's order). Replaces any existing overlay.
    func snapshotEpisodesIntoList(listID: Int64, orderedEpisodeIDs: [Int64]) throws {
        try withSyncListWrites(lists: [listID]) {
            try inTransaction {
                let deleteSQL = "DELETE FROM episode_list_members WHERE list_id = ?;"
                var deleteStatement: OpaquePointer?
                try prepare(sql: deleteSQL, into: &deleteStatement)
                defer { sqlite3_finalize(deleteStatement) }
                sqlite3_bind_int64(deleteStatement, 1, listID)
                try stepDone(deleteStatement)

                let insertSQL = """
                INSERT OR REPLACE INTO episode_list_members (list_id, episode_id, disposition, position)
                VALUES (?, ?, 'included', ?);
                """
                var insertStatement: OpaquePointer?
                try prepare(sql: insertSQL, into: &insertStatement)
                defer { sqlite3_finalize(insertStatement) }
                for (position, episodeID) in orderedEpisodeIDs.enumerated() {
                    sqlite3_reset(insertStatement)
                    sqlite3_bind_int64(insertStatement, 1, listID)
                    sqlite3_bind_int64(insertStatement, 2, episodeID)
                    sqlite3_bind_int64(insertStatement, 3, Int64(position))
                    try stepDone(insertStatement)
                }
                // The frozen members *are* this list; mark it so its base stays its members rather than
                // falling back to the whole library the way an unscoped query list does.
                try setEpisodeListIsSnapshot(listID: listID, isSnapshot: true)
                try touchEpisodeList(id: listID)
            }
        }
    }

    /// Ordered membership for export: included episode ids in `position` order, plus the excluded
    /// set. The list model carries membership as unordered sets, so snapshot order is read here.
    func orderedListMemberIDs(listID: Int64) throws -> (included: [Int64], excluded: [Int64]) {
        let sql = """
        SELECT episode_id, disposition
        FROM episode_list_members
        WHERE list_id = ?
        ORDER BY position ASC, episode_id ASC;
        """
        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, listID)

        var included: [Int64] = []
        var excluded: [Int64] = []
        while try nextRow(statement) {
            let episodeID = sqlite3_column_int64(statement, 0)
            if string(from: statement, column: 1) == "excluded" {
                excluded.append(episodeID)
            } else {
                included.append(episodeID)
            }
        }
        return (included, excluded)
    }

    /// Replaces a list's entire membership overlay in one shot — used by list import so a
    /// re-import is idempotent rather than accumulating members. Included keep their given order;
    /// those also in `shownEpisodeIDs` are shown whatever the list's settings say.
    func setEpisodeListMembers(
        listID: Int64,
        orderedIncludedEpisodeIDs: [Int64],
        excludedEpisodeIDs: Set<Int64>,
        shownEpisodeIDs: Set<Int64> = []
    ) throws {
        try withSyncListWrites(lists: [listID]) {
            let deleteSQL = "DELETE FROM episode_list_members WHERE list_id = ?;"
            var deleteStatement: OpaquePointer?
            try prepare(sql: deleteSQL, into: &deleteStatement)
            defer { sqlite3_finalize(deleteStatement) }
            sqlite3_bind_int64(deleteStatement, 1, listID)
            try stepDone(deleteStatement)

            let insertSQL = """
            INSERT OR REPLACE INTO episode_list_members (list_id, episode_id, disposition, position)
            VALUES (?, ?, ?, ?);
            """
            for (position, episodeID) in orderedIncludedEpisodeIDs.enumerated() {
                let disposition = shownEpisodeIDs.contains(episodeID) ? "shown" : "included"
                try insertMember(sql: insertSQL, listID: listID, episodeID: episodeID, disposition: disposition, position: position)
            }
            // Excluded episodes that are also in the included list would contradict; included wins.
            for episodeID in excludedEpisodeIDs.subtracting(orderedIncludedEpisodeIDs).sorted() {
                try insertMember(sql: insertSQL, listID: listID, episodeID: episodeID, disposition: "excluded", position: 0)
            }
            try touchEpisodeList(id: listID)
        }
    }

    func setEpisodeListIsSnapshot(listID: Int64, isSnapshot: Bool) throws {
        try withSyncListWrites(lists: [listID]) {
            let sql = "UPDATE episode_lists SET is_snapshot = ? WHERE id = ?;"
            var statement: OpaquePointer?
            try prepare(sql: sql, into: &statement)
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int(statement, 1, isSnapshot ? 1 : 0)
            sqlite3_bind_int64(statement, 2, listID)
            try stepDone(statement)
        }
    }

    private func insertMember(sql: String, listID: Int64, episodeID: Int64, disposition: String, position: Int) throws {
        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, listID)
        sqlite3_bind_int64(statement, 2, episodeID)
        bind(text: disposition, to: statement, at: 3)
        sqlite3_bind_int64(statement, 4, Int64(position))
        try stepDone(statement)
    }

    private func touchEpisodeList(id: Int64) throws {
        let sql = "UPDATE episode_lists SET updated_at = ? WHERE id = ?;"
        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, Date().timeIntervalSince1970)
        sqlite3_bind_int64(statement, 2, id)
        try stepDone(statement)
    }

    private func loadAllEpisodeListListSources() throws -> [Int64: Set<Int64>] {
        let sql = "SELECT parent_list_id, child_list_id FROM episode_list_sources;"

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        var result: [Int64: Set<Int64>] = [:]
        while try nextRow(statement) {
            let parentID = sqlite3_column_int64(statement, 0)
            let childID = sqlite3_column_int64(statement, 1)
            result[parentID, default: []].insert(childID)
        }
        return result
    }

    func saveEpisodeListShowScope(listID: Int64, selectedShowIDs: Set<Int64>?) throws {
        try withSyncListWrites(lists: [listID]) {
            let deleteSQL = """
            DELETE FROM episode_list_shows
            WHERE list_id = ?;
            """

            var deleteStatement: OpaquePointer?
            try prepare(sql: deleteSQL, into: &deleteStatement)
            defer { sqlite3_finalize(deleteStatement) }

            sqlite3_bind_int64(deleteStatement, 1, listID)
            try stepDone(deleteStatement)

            if let selectedShowIDs, !selectedShowIDs.isEmpty {
                let insertSQL = """
                INSERT OR IGNORE INTO episode_list_shows (list_id, show_id)
                VALUES (?, ?);
                """

                for showID in selectedShowIDs.sorted() {
                    var insertStatement: OpaquePointer?
                    try prepare(sql: insertSQL, into: &insertStatement)
                    defer { sqlite3_finalize(insertStatement) }

                    sqlite3_bind_int64(insertStatement, 1, listID)
                    sqlite3_bind_int64(insertStatement, 2, showID)
                    try stepDone(insertStatement)
                }
            }

            // Written only once the rows it describes are in place: a failed insert must not leave a
            // list flagged as show-scoped with a partial — or empty — scope.
            let flagSQL = "UPDATE episode_lists SET has_show_scope = ? WHERE id = ?;"
            var flagStatement: OpaquePointer?
            try prepare(sql: flagSQL, into: &flagStatement)
            defer { sqlite3_finalize(flagStatement) }

            sqlite3_bind_int(flagStatement, 1, selectedShowIDs == nil ? 0 : 1)
            sqlite3_bind_int64(flagStatement, 2, listID)
            try stepDone(flagStatement)
        }
    }

    private func loadEpisodeListListSources(listID: Int64) throws -> Set<Int64> {
        let sql = """
        SELECT child_list_id
        FROM episode_list_sources
        WHERE parent_list_id = ?
        ORDER BY child_list_id ASC;
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int64(statement, 1, listID)

        var ids = Set<Int64>()
        while try nextRow(statement) {
            ids.insert(sqlite3_column_int64(statement, 0))
        }

        return ids
    }

    func saveEpisodeListListSources(listID: Int64, selectedListIDs: Set<Int64>) throws {
        try withSyncListWrites(lists: [listID]) {
            let cleanedIDs = selectedListIDs.filter { $0 != listID }
            try validateEpisodeListListSources(parentID: listID, selectedListIDs: cleanedIDs)

            let deleteSQL = """
            DELETE FROM episode_list_sources
            WHERE parent_list_id = ?;
            """

            var deleteStatement: OpaquePointer?
            try prepare(sql: deleteSQL, into: &deleteStatement)
            defer { sqlite3_finalize(deleteStatement) }

            sqlite3_bind_int64(deleteStatement, 1, listID)
            try stepDone(deleteStatement)

            if !cleanedIDs.isEmpty {
                let insertSQL = """
                INSERT OR IGNORE INTO episode_list_sources (parent_list_id, child_list_id)
                VALUES (?, ?);
                """

                for childID in cleanedIDs.sorted() {
                    var insertStatement: OpaquePointer?
                    try prepare(sql: insertSQL, into: &insertStatement)
                    defer { sqlite3_finalize(insertStatement) }

                    sqlite3_bind_int64(insertStatement, 1, listID)
                    sqlite3_bind_int64(insertStatement, 2, childID)
                    try stepDone(insertStatement)
                }
            }

            // Kept apart from the source rows, which cascade away when a source list is deleted, and
            // written only after the rows are in place.
            let flagSQL = "UPDATE episode_lists SET has_source_scope = ? WHERE id = ?;"
            var flagStatement: OpaquePointer?
            try prepare(sql: flagSQL, into: &flagStatement)
            defer { sqlite3_finalize(flagStatement) }

            sqlite3_bind_int(flagStatement, 1, cleanedIDs.isEmpty ? 0 : 1)
            sqlite3_bind_int64(flagStatement, 2, listID)
            try stepDone(flagStatement)
        }
    }

    private func validateEpisodeListListSources(parentID: Int64, selectedListIDs: Set<Int64>) throws {
        guard !selectedListIDs.isEmpty else {
            return
        }
        guard !selectedListIDs.contains(parentID) else {
            throw PodcastDatabaseError.sqlite(message: "A list can’t include itself.")
        }

        for childID in selectedListIDs {
            if try episodeListDescendants(of: childID).contains(parentID) {
                throw PodcastDatabaseError.sqlite(message: "A list can’t include a list that already includes it.")
            }
        }
    }

    /// Whether `parentID` drawing on `childID` would make a list include itself.
    func episodeListSourceWouldLoop(parentID: Int64, childID: Int64) throws -> Bool {
        try childID == parentID || episodeListDescendants(of: childID).contains(parentID)
    }

    private func episodeListDescendants(of listID: Int64) throws -> Set<Int64> {
        var visited = Set<Int64>()
        var stack = [listID]

        while let current = stack.popLast() {
            guard visited.insert(current).inserted else {
                continue
            }

            let children = try loadEpisodeListListSources(listID: current)
            stack.append(contentsOf: children)
        }

        visited.remove(listID)
        return visited
    }

    /// Deletes a list. A starting list deleted stays deleted on a device that joins later with
    /// its own copy: the deletion is the list's stamped `live` field, later than the copy's.
    /// Deletes the list. `keeping` puts it in Recently Deleted first (a reader's delete; not
    /// a list retired by the library itself).
    public func deleteEpisodeList(id: Int64, keeping: Bool = false) throws {
        if keeping { try keepRecentlyDeletedList(id: id) }
        try retireListRowID(id)
        try withSyncListWrites(lists: [id]) {
            try syncRun("DELETE FROM episode_lists WHERE id = ?;", [.int(id)])
        }
    }

    func updateEpisodeListDisplayOrder(id: Int64, displayOrder: Int) throws {
        try withSyncListWrites(lists: [id]) {
            let sql = """
            UPDATE episode_lists
            SET display_order = ?, updated_at = ?
            WHERE id = ?;
            """

            var statement: OpaquePointer?
            try prepare(sql: sql, into: &statement)
            defer { sqlite3_finalize(statement) }

            sqlite3_bind_int(statement, 1, Int32(displayOrder))
            sqlite3_bind_double(statement, 2, Date().timeIntervalSince1970)
            sqlite3_bind_int64(statement, 3, id)
            try stepDone(statement)
        }
    }

    /// Renumbers the Lists section in one transaction. A drag renumbers every row, so doing this
    /// as N separate awaits left the UI waiting on N actor hops — and could half-apply an order.
    func updateListDisplayOrders(episodeListOrders: [Int64: Int]) throws {
        try withSyncListWrites(lists: Set(episodeListOrders.keys)) {
            guard !episodeListOrders.isEmpty else {
                return
            }

            try inTransaction {
                let updatedAt = Date().timeIntervalSince1970

                if !episodeListOrders.isEmpty {
                    let sql = """
                    UPDATE episode_lists
                    SET display_order = ?, updated_at = ?
                    WHERE id = ?;
                    """
                    var statement: OpaquePointer?
                    try prepare(sql: sql, into: &statement)
                    defer { sqlite3_finalize(statement) }

                    for (id, displayOrder) in episodeListOrders {
                        sqlite3_reset(statement)
                        sqlite3_bind_int(statement, 1, Int32(displayOrder))
                        sqlite3_bind_double(statement, 2, updatedAt)
                        sqlite3_bind_int64(statement, 3, id)
                        try stepDone(statement)
                    }
                }
            }
        }
    }

    /// Settings → Restore Default Lists: makes again whichever of the lists a library starts with
    /// are gone, as new, after the reader's own. Returns how many it made.
    @discardableResult
    public func restoreDefaultEpisodeLists() throws -> Int {
        return try withSyncListWrites(lists: []) {
            try inTransaction {
                var made = 0
                for list in DefaultEpisodeList.allCases {
                    let exists = try syncRows("SELECT 1 FROM episode_lists WHERE sync_id = ?;", [.text(list.syncID)]) { _ in true }.first != nil
                    guard !exists else { continue }
                    let next = try syncRows("SELECT COALESCE(MAX(display_order) + 1, 0) FROM episode_lists;") {
                        Int(sqlite3_column_int64($0, 0))
                    }.first ?? 0
                    try Self.insertDefaultList(list, displayOrder: next, updatedAt: Date().timeIntervalSince1970, on: db)
                    made += 1
                }
                return made
            }
        }
    }

    /// Which starting lists were deleted, as an earlier design kept it (a list's stamped `live`
    /// says so now): a library may still hold it, kept out of backups and never synced.
    nonisolated static let removedDefaultListsPrefKey = "lists.defaults.removed"

    /// Preferences that describe this library's own lists as they stand, not the reader: a
    /// backup doesn't carry them, since restoring one would say a list here is gone, or was
    /// never made, when it's there.
    nonisolated static let libraryPrefsKeptOutOfBackups: Set<String> = [
        removedDefaultListsPrefKey, defaultListsSeededPrefKey,
        "lists.allEpisodesRowIndex", "lists.allEpisodesIcon"
    ]
}

// MARK: - Library preferences

extension PodcastDatabase {
    // Library-scoped key-value preferences (`library_prefs`). These belong to the library, so
    // they go with it to another device, unlike per-device `UserDefaults`.

    /// Every library preference, for a backup.
    func allLibraryPreferences() throws -> [String: String] {
        var statement: OpaquePointer?
        try prepare(sql: "SELECT key, value FROM library_prefs;", into: &statement)
        defer { sqlite3_finalize(statement) }
        var preferences: [String: String] = [:]
        while try nextRow(statement) {
            preferences[string(from: statement, column: 0)] = string(from: statement, column: 1)
        }
        return preferences
    }

    func loadLibraryPreference(key: String) throws -> String? {
        let sql = "SELECT value FROM library_prefs WHERE key = ?;"

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        bind(text: key, to: statement, at: 1)
        guard try nextRow(statement) else {
            return nil
        }
        return string(from: statement, column: 0)
    }

    func saveLibraryPreference(key: String, value: String) throws {
        // A synced one is sync's `prefs` field, projected into the table.
        if Self.librarySyncsPreference(key) {
            try syncSetPref(key, .string(value))
            return
        }
        let sql = """
        INSERT INTO library_prefs (key, value) VALUES (?, ?)
        ON CONFLICT(key) DO UPDATE SET value = excluded.value;
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        bind(text: key, to: statement, at: 1)
        bind(text: value, to: statement, at: 2)
        try stepDone(statement)
    }

    func deleteLibraryPreference(key: String) throws {
        if Self.librarySyncsPreference(key) {
            try syncSetPref(key, nil)
            return
        }
        var statement: OpaquePointer?
        try prepare(sql: "DELETE FROM library_prefs WHERE key = ?;", into: &statement)
        defer { sqlite3_finalize(statement) }

        bind(text: key, to: statement, at: 1)
        try stepDone(statement)
    }

    /// Where the Shows section's sort and filter are kept. Named here so the step that carries
    /// them over from the old `show_lenses` table writes the same keys.
    nonisolated static let showsSortOptionPrefKey = "shows.sortOption"
    nonisolated static let showsFilterOptionPrefKey = "shows.filterOption"
    nonisolated static let showsLibraryPlacePrefKey = "shows.libraryPlace"
    nonisolated static let showsLibraryPreviewPrefKey = "shows.libraryPreview"
    nonisolated static let showsLibraryCoversPrefKey = "shows.libraryCovers"
    nonisolated static let showsLibraryGroupPrefKey = "shows.libraryGroup"

    /// The Shows section's sort and filter. A value this build doesn't know (a retired sort, or
    /// one from a newer build) falls back to its default rather than failing the load.
    public func loadShowsViewOptions() throws -> ShowsViewOptions {
        var options = ShowsViewOptions()
        if let raw = try loadLibraryPreference(key: Self.showsSortOptionPrefKey),
           let sort = ShowSortOption(rawValue: raw) {
            options.sortOption = sort
        }
        if let raw = try loadLibraryPreference(key: Self.showsFilterOptionPrefKey),
           let filter = ShowFilterOption(rawValue: raw) {
            options.filterOption = filter
        }
        if let raw = try loadLibraryPreference(key: Self.showsLibraryPlacePrefKey), let place = Int(raw) {
            options.libraryPlace = max(0, place)
        }
        if let raw = try loadLibraryPreference(key: Self.showsLibraryPreviewPrefKey), let amount = Int(raw) {
            options.libraryPreview = LibraryListPreviewPlan.shownAmount(amount)
        }
        if let raw = try loadLibraryPreference(key: Self.showsLibraryCoversPrefKey) {
            let read = LibraryCoverSize.read(Int(raw) ?? 1)
            options.libraryCovers = read.covers
            options.libraryCoverSize = read.size
        }
        if let raw = try loadLibraryPreference(key: Self.showsLibraryGroupPrefKey), !raw.isEmpty {
            options.libraryGroup = raw
        }
        return options
    }

    public func saveShowsViewOptions(_ options: ShowsViewOptions) throws {
        try inTransaction {
            try saveLibraryPreference(key: Self.showsSortOptionPrefKey, value: options.sortOption.rawValue)
            try saveLibraryPreference(key: Self.showsFilterOptionPrefKey, value: options.filterOption.rawValue)
            try saveLibraryPreference(key: Self.showsLibraryPlacePrefKey, value: String(options.libraryPlace))
            try saveLibraryPreference(key: Self.showsLibraryPreviewPrefKey, value: String(options.libraryPreview))
            try saveLibraryPreference(key: Self.showsLibraryCoversPrefKey, value: String(
                LibraryCoverSize.stored(covers: options.libraryCovers, size: options.libraryCoverSize)
            ))
            try saveLibraryPreference(key: Self.showsLibraryGroupPrefKey, value: options.libraryGroup ?? "")
        }
    }
}

// MARK: - Up Next

/// Up Next as it stands: every episode in play order, the first `handPickedCount` of them put
/// there by hand and the rest following the list or show play began in.
public struct PlayQueueState: Equatable, Sendable {
    public var episodeIDs: [Int64] = []
    public var handPickedCount = 0

    public var handPicked: [Int64] { Array(episodeIDs.prefix(handPickedCount)) }
    var fromSource: [Int64] { Array(episodeIDs.dropFirst(handPickedCount)) }

    public init(episodeIDs: [Int64] = [], handPickedCount: Int = 0) {
        self.episodeIDs = episodeIDs
        self.handPickedCount = handPickedCount
    }
}

/// What putting episodes up next did, for the words said after it and for its Undo.
public struct UpNextAddition: Equatable, Sendable {
    /// Put up next by hand that weren't so before, by row id, in the order given.
    public var added: [Int64] = []
    /// Up next by hand already, and given a new place.
    public var moved: [Int64] = []
    /// Asked for and left out: Up Next had no room.
    public var leftOut = 0
    /// The hand-picked episodes in their order before the add.
    public var handPickedBefore: [Int64] = []
    /// Up Next as it is now.
    public var queue: [Int64] = []

    /// Every episode the add wrote: those it added and those it moved.
    public var written: [Int64] { added + moved }
}

extension PodcastDatabase {
    /// The most that can be put in by hand; an add past it is left out.
    /// 200 is what Up Next shows, so a device holds no entry by hand it doesn't show.
    static let playQueueLimit = 200

    public func playQueueState() throws -> PlayQueueState {
        var statement: OpaquePointer?
        try prepare(
            sql: "SELECT episode_id, from_source FROM play_queue ORDER BY from_source, position, episode_id;",
            into: &statement
        )
        defer { sqlite3_finalize(statement) }
        var state = PlayQueueState()
        while try nextRow(statement) {
            state.episodeIDs.append(sqlite3_column_int64(statement, 0))
            if sqlite3_column_int(statement, 1) == 0 { state.handPickedCount += 1 }
        }
        return state
    }

    /// Up Next, first to play first.
    func queuedEpisodeIDs() throws -> [Int64] {
        try playQueueState().episodeIDs
    }

    /// Puts episodes at the front of the hand-picked ones (Play Next) or at their end (Play
    /// Last), in the order given, 200 at most (Play Last: as many as there is room for). One already up next by hand moves to its new place; one
    /// following the list becomes hand-picked. A finished one is marked unplayed in the
    /// same write, as Replay does at its tap: nothing up next is finished. Returns Up Next as
    /// it is now.
    ///
    /// Sync: each is an operation on Up Next's fields (`syncUpNextAdd`), and the
    /// hand-picked rows are their projection.
    @discardableResult
    public func enqueue(episodeIDs: [Int64], keeping: [PodcastEpisode] = [], atFront: Bool) throws -> [Int64] {
        try putUpNext(episodeIDs: episodeIDs, keeping: keeping, atFront: atFront).queue
    }

    /// `enqueue`, saying what it did: what was added, what only moved, and how many were
    /// left out for want of room.
    public func putUpNext(episodeIDs: [Int64], keeping: [PodcastEpisode] = [], atFront: Bool) throws -> UpNextAddition {
        try inTransaction {
            // One drawn from a feed (`keeping`) gets its row first, and goes by its row's id.
            var rows: [Int64: Int64] = [:]
            for episode in keeping where episode.isPreview { rows[episode.id] = try keepEpisode(episode).id }
            let episodeIDs = episodeIDs.compactMap { rows[$0] ?? ($0 > 0 ? $0 : nil) }
            // By sets: thousands at once (a Select All) were compared each with each.
            var seen = Set<Int64>()
            var adding = episodeIDs.filter { seen.insert($0).inserted }
            let current = try playQueueState()
            let kept = current.handPicked.filter { !seen.contains($0) }
            // Play Next always works: what it pushes past the 200 shown drops out of view and
            // is still kept in the fields. Play Last adds only where there is room to show it.
            let room = atFront ? Self.playQueueLimit : max(0, Self.playQueueLimit - kept.count)
            let asked = adding.count
            adding = Array(adding.prefix(room))
            let wasHandPicked = Set(current.handPicked)
            var addition = UpNextAddition(
                added: adding.filter { !wasHandPicked.contains($0) },
                moved: adding.filter { wasHandPicked.contains($0) },
                leftOut: asked - adding.count,
                handPickedBefore: current.handPicked
            )
            var elements: [String] = []
            for id in adding {
                if let element = try syncUpNextElement(episodeID: id) { elements.append(element) }
            }
            try syncUpNextAdd(elements, atFront: atFront)
            // The unmarked episodes' tables, then Up Next's.
            try projectSyncRecords(elements.map {
                let parts = Self.syncListElementParts($0)
                return .episode(feedKey: parts.feedKey, guid: parts.guid)
            })
            try projectSyncUpNext()
            addition.queue = try queuedEpisodeIDs()
            return addition
        }
    }

    /// Undoes an add: what it added is taken out, and what it only moved goes back where it
    /// stood among the hand-picked. Anything put up next since stays, after those. Returns
    /// Up Next as it is now.
    @discardableResult
    public func takeBackUpNext(_ addition: UpNextAddition) throws -> [Int64] {
        try inTransaction {
            if !addition.added.isEmpty { try dequeue(episodeIDs: addition.added) }
            guard !addition.moved.isEmpty else { return try queuedEpisodeIDs() }
            let remaining = try playQueueState().handPicked
            let there = Set(remaining), before = Set(addition.handPickedBefore)
            let restored = addition.handPickedBefore.filter(there.contains) + remaining.filter { !before.contains($0) }
            guard restored != remaining else { return try queuedEpisodeIDs() }
            return try reorderQueue(to: restored, handPicked: restored.count, moved: Set(addition.moved))
        }
    }

    /// Takes episodes out of Up Next, whichever part they are in: a hand-picked one is taken
    /// out of the fields, one following the list out of this device's rows. Returns it as
    /// it is now.
    @discardableResult
    public func dequeue(episodeIDs: [Int64]) throws -> [Int64] {
        try inTransaction {
            let going = Set(episodeIDs)
            let current = try playQueueState()
            guard current.episodeIDs.contains(where: going.contains) else { return current.episodeIDs }
            var elements: [String] = []
            for id in current.handPicked where going.contains(id) {
                if let element = try syncUpNextElement(episodeID: id) { elements.append(element) }
            }
            try syncUpNextRemove(elements)
            try projectSyncUpNext()
            try writeQueueFromSource(current.fromSource.filter { !going.contains($0) })
            return try queuedEpisodeIDs()
        }
    }

    /// Up Next in a new order, its first `handPicked` episodes the hand-picked ones: a drag
    /// that carries one of the list's episodes up among them makes it one of them. Only
    /// episodes already there are kept, and one the order leaves out stays in its own part,
    /// after the rest, so a move made over a stale reading loses nothing. `moved`: the rows
    /// the drag moved, which take new keys (a move doesn't reassert the others).
    @discardableResult
    func reorderQueue(to episodeIDs: [Int64], handPicked: Int? = nil, moved: Set<Int64> = []) throws -> [Int64] {
        try inTransaction {
            let current = try playQueueState()
            let there = Set(current.episodeIDs)
            var ordered: [Int64] = []
            for id in episodeIDs where there.contains(id) && !ordered.contains(id) { ordered.append(id) }
            let placed = Set(ordered)
            let count = min(max(handPicked ?? ordered.count, 0), ordered.count)
            let hand = Array(ordered.prefix(count)) + current.handPicked.filter { !placed.contains($0) }
            var elements: [String] = []
            var movedElements = Set<String>()
            for id in hand {
                guard let element = try syncUpNextElement(episodeID: id) else { continue }
                elements.append(element)
                if moved.contains(id) { movedElements.insert(element) }
            }
            try syncUpNextReorder(elements, moved: movedElements)
            try projectSyncUpNext()
            try writeQueueFromSource(Array(ordered.dropFirst(count)) + current.fromSource.filter { !placed.contains($0) })
            return try queuedEpisodeIDs()
        }
    }

    /// The episodes that follow in the list or show play began in, as the player reads them.
    /// One that is hand-picked stays where it is. True if anything changed. Only this device's
    /// rows (`from_source` 1) are written: the hand-picked ones are the fields'.
    @discardableResult
    func setQueueFromSource(_ episodeIDs: [Int64]) throws -> Bool {
        try inTransaction {
            let current = try playQueueState()
            let handPicked = Set(current.handPicked)
            var following: [Int64] = []
            for id in episodeIDs where !handPicked.contains(id) && !following.contains(id) { following.append(id) }
            guard following != current.fromSource else { return false }
            try writeQueueFromSource(following)
            return true
        }
    }

    /// Takes out what was put there by hand, the finished ones hidden among it too. What
    /// follows the list stays: that is the player's to say, by Continue to Next Episode.
    public func clearQueue() throws {
        try inTransaction {
            try syncUpNextClear()
            try projectSyncUpNext()
        }
    }

    /// This device's rows of what follows the list. An episode that has gone since it
    /// was read is left out.
    @discardableResult
    func writeQueueFromSource(_ fromSource: [Int64]) throws -> [Int64] {
        try execute("DELETE FROM play_queue WHERE from_source != 0;")
        let sql = """
        INSERT OR IGNORE INTO play_queue (episode_id, position, from_source)
        SELECT ?2, ?1, 1 WHERE EXISTS (SELECT 1 FROM episodes WHERE id = ?2);
        """
        for (position, episodeID) in fromSource.enumerated() {
            var statement: OpaquePointer?
            try prepare(sql: sql, into: &statement)
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, Int64(position))
            sqlite3_bind_int64(statement, 2, episodeID)
            try stepDone(statement)
        }
        return try queuedEpisodeIDs()
    }
}
