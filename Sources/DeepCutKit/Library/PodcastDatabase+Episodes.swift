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
    /// The episodes a list's query selects, in its order. A list with hand-edited members is
    /// resolved whole, as `(base ∪ included) − excluded`, then its settings applied over that
    /// exact set; any other is one query, a page of it when the spec asks for one. A library-wide
    /// list with exclusions stays on the paginated path (see `Scope.hasMembershipOverlay`), so
    /// no list can be emptied by routing it down the overlay path with an empty base.
    public func loadEpisodes(_ spec: EpisodeQuerySpec) throws -> [PodcastEpisode] {
        guard let scope = try resolveScope(spec.scope) else {
            return []
        }
        return try queryEpisodes(scope, spec: spec)
    }

    /// A list's episodes as its own screen shows them, with no find and no page.
    public func loadEpisodes(inList list: EpisodeList) throws -> [PodcastEpisode] {
        try loadEpisodes(list.querySpec)
    }

    /// How many episodes `loadEpisodes` would return with no page, without loading them: a
    /// paginated list only has its first page in memory, so it can't count itself.
    public func countEpisodes(_ spec: EpisodeQuerySpec) throws -> Int {
        guard let scope = try resolveScope(spec.scope) else {
            return 0
        }
        let terms = try episodeQueryTerms(scope, spec: spec, ranked: false)
        let sql = """
        SELECT COUNT(*)
        FROM episodes e
        LEFT JOIN listen_states ls ON ls.episode_id = e.id
        LEFT JOIN hidden_episodes he ON he.episode_id = e.id
        LEFT JOIN episode_downloads ed ON ed.episode_id = e.id AND ed.original_audio_url = e.audio_url
        WHERE \(terms.whereSQL);
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        bindEpisodeScope(statement, scope)

        guard try nextRow(statement) else { return 0 }
        return Int(sqlite3_column_int64(statement, 0))
    }

    /// Of the episodes `spec` selects with no find, how many have a transcript to search (the
    /// feed names one, or one is kept here) and how many of those are kept here, which a find
    /// searches: a find says "40 of 200 transcripts searched", as a transcript never fetched
    /// can't be found by its words. Nothing is fetched to count them.
    public func transcriptCoverage(_ spec: EpisodeQuerySpec) throws -> TranscriptCoverage {
        var spec = spec
        spec.findText = ""
        spec.page = nil
        guard let scope = try resolveScope(spec.scope) else { return TranscriptCoverage(searched: 0, of: 0) }
        let terms = try episodeQueryTerms(scope, spec: spec, ranked: false)
        let sql = """
        SELECT COALESCE(SUM(COALESCE(e.transcript_url, '') != '' OR EXISTS (SELECT 1 FROM episode_transcripts kt WHERE kt.episode_id = e.id)), 0),
               COALESCE(SUM(EXISTS (SELECT 1 FROM episode_transcripts kt WHERE kt.episode_id = e.id)), 0)
        FROM episodes e
        LEFT JOIN listen_states ls ON ls.episode_id = e.id
        LEFT JOIN hidden_episodes he ON he.episode_id = e.id
        LEFT JOIN episode_downloads ed ON ed.episode_id = e.id AND ed.original_audio_url = e.audio_url
        WHERE \(terms.whereSQL);
        """
        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }
        bindEpisodeScope(statement, scope)
        guard try nextRow(statement) else { return TranscriptCoverage(searched: 0, of: 0) }
        return TranscriptCoverage(searched: Int(sqlite3_column_int64(statement, 1)), of: Int(sqlite3_column_int64(statement, 0)))
    }

    /// How many bookmarks the episodes `spec` selects hold, and how many of those have a note,
    /// counted in one statement without reading a row: each episode's first
    /// `EpisodeBookmark.perEpisodeLimit` by time, as `bookmarkEntries` reads them.
    public func bookmarkCount(_ spec: EpisodeQuerySpec) throws -> BookmarkCount {
        guard let scope = try resolveScope(spec.scope) else {
            return BookmarkCount(bookmarks: 0, noted: 0)
        }
        let terms = try episodeQueryTerms(scope, spec: spec, ranked: false)
        let sql = """
        SELECT COUNT(*), COALESCE(SUM(p.note != ''), 0)
        FROM (
            SELECT episode_id, note, ROW_NUMBER() OVER (PARTITION BY episode_id ORDER BY time_seconds, bookmark_id) AS place
            FROM episode_bookmarks
        ) p
        JOIN episodes e ON e.id = p.episode_id
        LEFT JOIN listen_states ls ON ls.episode_id = e.id
        LEFT JOIN hidden_episodes he ON he.episode_id = e.id
        LEFT JOIN episode_downloads ed ON ed.episode_id = e.id AND ed.original_audio_url = e.audio_url
        WHERE p.place <= \(EpisodeBookmark.perEpisodeLimit) AND \(terms.whereSQL);
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        bindEpisodeScope(statement, scope)

        guard try nextRow(statement) else { return BookmarkCount(bookmarks: 0, noted: 0) }
        return BookmarkCount(bookmarks: Int(sqlite3_column_int64(statement, 0)), noted: Int(sqlite3_column_int64(statement, 1)))
    }

    /// A list's scope as the WHERE terms take it: which shows, which episodes by id (a source
    /// list's, or a membership overlay's whole resolved set), and which to leave out.
    private struct EpisodeScopeFilter {
        var showIDs: Set<Int64>? = nil
        var episodeIDs: Set<Int64> = []
        var excludedEpisodeIDs: Set<Int64> = []
        /// For the whole library: the episodes it holds by hand, which are in it whether or
        /// not their show is followed.
        var heldEpisodeIDs: Set<Int64> = []
        /// Followed Shows Only (`EpisodeQuerySpec.Scope.followedOnly`).
        var followedOnly = false
        /// The kept episodes of the unfollowed shows the list takes in, as a term over
        /// `e`; nil where it takes none.
        var unfollowedGroupSQL: String? = nil
    }

    /// What a list takes of the unfollowed shows, as a term: the kept episodes of every
    /// such show, or of the ones picked (their rows' ids, written in as numbers).
    private func unfollowedGroupSQL(_ choice: UnfollowedChoice) throws -> String? {
        switch choice {
        case .noShows:
            return nil
        case .all:
            return "(e.show_id IN (\(Self.unfollowedShowIDsSQL)) AND \(Self.keptEpisodeSQL))"
        case .shows(let keys):
            try PodcastDatabase.fillMissingFeedKeys(on: db)
            let ids = try syncRows("SELECT id, feed_key FROM shows WHERE is_subscribed = 0;") {
                (sqlite3_column_int64($0, 0), string(from: $0, column: 1))
            }.filter { keys.contains($0.1) }.map { String($0.0) }
            guard !ids.isEmpty else { return nil }
            return "(e.show_id IN (\(ids.joined(separator: ", "))) AND \(Self.keptEpisodeSQL))"
        }
    }

    /// The shows that aren't followed, whose episodes the whole library doesn't hold.
    nonisolated static let unfollowedShowIDsSQL = "SELECT id FROM shows WHERE is_subscribed = 0"

    /// Resolves a scope's source lists and members to the ids the query binds. Nil when nothing
    /// can match: a list limited to no shows, a list drawn only from source lists that hold
    /// nothing, or an overlay that resolves to no episodes (an empty id filter would otherwise
    /// fall through to "every episode"). `visited` is the chain of lists above this one, when
    /// it is resolved as another list's source.
    private func resolveScope(
        _ scope: EpisodeQuerySpec.Scope,
        listsByID: [Int64: EpisodeList]? = nil,
        visited: Set<Int64> = []
    ) throws -> EpisodeScopeFilter? {
        let group = try unfollowedGroupSQL(scope.unfollowed)
        // With nothing of its own, a list still holds what it takes of the unfollowed shows.
        let groupAlone = group.map {
            EpisodeScopeFilter(showIDs: [], excludedEpisodeIDs: scope.members.excluded, unfollowedGroupSQL: $0)
        }
        if scope.hasMembershipOverlay {
            // (base ∪ included) − excluded, as SQL terms rather than ids: the base's shows stay
            // a `show_id IN`, so a list of 94 shows and one added episode pages like any other
            // instead of binding all 68,000 of its episodes on every load and keystroke. The base
            // is the show / source-list scope, or nothing for a snapshot. Filter, sort and hidden
            // are deliberately not applied here; the query applies them once, over the whole.
            let showIDs = scope.showIDs.flatMap { $0.isEmpty ? nil : $0 }
            var episodeIDs = scope.members.included
            if !scope.sourceListIDs.isEmpty {
                episodeIDs.formUnion(try resolveEpisodeIDs(
                    fromListSources: scope.sourceListIDs,
                    listsByID: listsByID,
                    visited: visited
                ))
            }
            // With no shows, the ids are the whole list; none left means nothing, not everything.
            if showIDs == nil, episodeIDs.subtracting(scope.members.excluded).isEmpty {
                return groupAlone
            }
            return EpisodeScopeFilter(
                showIDs: showIDs,
                episodeIDs: episodeIDs,
                excludedEpisodeIDs: scope.members.excluded,
                unfollowedGroupSQL: group
            )
        }

        // A frozen list with no members left (its shows unfollowed) and nothing behind it
        // holds nothing: with no shows, lists or ids to bind it read as the whole library.
        if scope.members.isSnapshot, scope.showIDs == nil, scope.sourceListIDs.isEmpty {
            return groupAlone
        }

        let sourceEpisodeIDs = try resolveEpisodeIDs(
            fromListSources: scope.sourceListIDs,
            listsByID: listsByID,
            visited: visited
        )
        // Source lists that hold nothing leave nothing, not the whole library.
        if scope.showIDs?.isEmpty ?? !scope.sourceListIDs.isEmpty, sourceEpisodeIDs.isEmpty {
            return groupAlone
        }
        return EpisodeScopeFilter(
            showIDs: scope.showIDs,
            episodeIDs: sourceEpisodeIDs,
            excludedEpisodeIDs: scope.members.excluded,
            heldEpisodeIDs: scope.members.included.union(scope.members.shown),
            followedOnly: scope.followedOnly,
            unfollowedGroupSQL: group
        )
    }

    /// The WHERE terms shared by the episode list query and its count: the show / list scope,
    /// hand-removed episodes, hidden episodes, and (for a shuffle) playability. Bind its
    /// placeholders with `bindEpisodeScope`. The list's own settings come from
    /// `episodeSettingsClauses`.
    private func episodeScopeClauses(
        _ scope: EpisodeScopeFilter,
        sort: EpisodeSortOption,
        showHidden: Bool,
        reachesUnfollowed: Bool = false
    ) -> [String] {
        var whereClauses: [String] = []
        if let showIDs = scope.showIDs {
            var sourceClauses: [String] = []
            let placeholders = Array(repeating: "?", count: showIDs.count).joined(separator: ", ")
            sourceClauses.append("e.show_id IN (\(placeholders))")
            if !scope.episodeIDs.isEmpty {
                let episodePlaceholders = Array(repeating: "?", count: scope.episodeIDs.count).joined(separator: ", ")
                sourceClauses.append("e.id IN (\(episodePlaceholders))")
            }
            if let group = scope.unfollowedGroupSQL { sourceClauses.append(group) }
            whereClauses.append("(\(sourceClauses.joined(separator: " OR ")))")
        } else if !scope.episodeIDs.isEmpty {
            let placeholders = Array(repeating: "?", count: scope.episodeIDs.count).joined(separator: ", ")
            let ids = "e.id IN (\(placeholders))"
            whereClauses.append(scope.unfollowedGroupSQL.map { "(\(ids) OR \($0))" } ?? ids)
        } else if !(reachesUnfollowed && !scope.followedOnly) {
            // The whole library is its followed shows' episodes, whatever the list holds by
            // hand, and what it takes of the unfollowed shows. Ids as literals, so the
            // scope's placeholders stay where they are. A list of what was started or
            // saved reaches every show's, followed or not (`reachesUnfollowed`).
            var sourceClauses = ["e.show_id NOT IN (\(Self.unfollowedShowIDsSQL))"]
            if !scope.heldEpisodeIDs.isEmpty { sourceClauses.append(Self.onlyEpisodesSQLPredicate(scope.heldEpisodeIDs)) }
            if let group = scope.unfollowedGroupSQL { sourceClauses.append(group) }
            whereClauses.append(sourceClauses.count == 1 ? sourceClauses[0] : "(\(sourceClauses.joined(separator: " OR ")))")
        }
        // Hand-removed episodes subtract from whatever the scope above resolved to. Expressed as
        // a NOT IN rather than a Swift set difference so a library-wide list (whose candidate set
        // is every episode) can still be scoped and paginated in SQL.
        if !scope.excludedEpisodeIDs.isEmpty {
            let placeholders = Array(repeating: "?", count: scope.excludedEpisodeIDs.count).joined(separator: ", ")
            whereClauses.append("e.id NOT IN (\(placeholders))")
        }
        if !showHidden {
            whereClauses.append("he.episode_id IS NULL")
        }
        // A shuffled list is for picking something to play now, so it leaves out episodes the
        // publisher pulled that have no download to fall back on. Ordered lists keep them (dimmed)
        // so the history is still there.
        if sort == .random {
            whereClauses.append(Self.playableEpisodeSQLPredicate)
        }
        return whereClauses
    }

    /// Whether the episode `e` has a bookmark kept in it: one lookup in `episode_bookmarks`' key.
    /// The last column of every episode row, and Has Bookmarks' term.
    /// Whether the episode has a transcript to read: the feed names one, or one was made on the
    /// device (`TranscriptGeneration`), which is kept in `episode_transcripts` under its marker.
    nonisolated static let hasTranscriptSQL =
        "(e.transcript_url IS NOT NULL OR EXISTS (SELECT 1 FROM episode_transcripts gt WHERE gt.episode_id = e.id))"
    nonisolated static let hasBookmarksSQL = "EXISTS (SELECT 1 FROM episode_bookmarks pn WHERE pn.episode_id = e.id)"

    /// The last columns of every episode row, over `e` and its show `s`: whether it has a
    /// bookmark, its feed's address where its show isn't followed, and where the publisher places
    /// it (season, its name, number, kind: `decodeNumbering`).
    nonisolated static let episodeTrailingColumnsSQL =
        "\(hasBookmarksSQL),\n            CASE WHEN s.is_subscribed = 0 THEN s.feed_url END,\n            e.season, e.season_name, e.episode_number, e.episode_type, e.feed_duration"

    /// The list's own settings as WHERE terms: status, downloads, publish dates, and its words
    /// (`search`). They hold for every episode but those in `exemptEpisodeIDs` — added by hand with
    /// Add Anyway — which only `exemptSearch`, a find in the list, and the three Has filters
    /// narrow. No placeholders.
    private nonisolated static func episodeSettingsClauses(
        _ settings: EpisodeQuerySpec.Settings,
        search: SearchSQL?,
        exemptEpisodeIDs: Set<Int64>,
        exemptSearch: SearchSQL?
    ) -> [String] {
        var clauses = [settings.filter.sqlPredicate]
        if settings.downloadedOnly {
            clauses.append(EpisodeFilterOption.downloadedSQLPredicate)
        }
        if settings.savedOnly {
            clauses.append("COALESCE(e.is_saved, 0) = 1")
        }
        // A number from the app's own settings, written in as a number.
        if let season = settings.season {
            clauses.append("(\(EffectiveNumberingSQL.season)) = \(season)")
        }
        if let datePredicate = settings.dateFilter.sqlPredicate() {
            clauses.append(datePredicate)
        }
        if let lengthPredicate = settings.lengthFilter.sqlPredicate() {
            clauses.append(lengthPredicate)
        }
        clauses += search?.clauses ?? []
        // Has Transcript, Has Bookmarks and Has Seasons narrow every episode, those added by hand
        // too, so the list's sentence is true of each row. Has Transcript is a transcript the
        // feed names, the same on every device: one made or fetched here doesn't count.
        var everyEpisode: [String] = []
        if settings.transcriptOnly {
            everyEpisode.append("COALESCE(e.transcript_url, '') != ''")
        }
        if settings.bookmarksOnly {
            everyEpisode.append(hasBookmarksSQL)
        }
        if settings.seasonsOnly {
            everyEpisode.append("(\(EffectiveNumberingSQL.season)) IS NOT NULL")
        }
        guard !exemptEpisodeIDs.isEmpty else {
            return clauses + everyEpisode
        }
        let exempt = [onlyEpisodesSQLPredicate(exemptEpisodeIDs)] + (exemptSearch?.clauses ?? [])
        return ["((\(clauses.joined(separator: " AND "))) OR (\(exempt.joined(separator: " AND "))))"] + everyEpisode
    }

    /// Binds `episodeScopeClauses`' placeholders, in the order it wrote them, from index 1.
    private func bindEpisodeScope(_ statement: OpaquePointer?, _ scope: EpisodeScopeFilter) {
        var bindIndex: Int32 = 1
        if let showIDs = scope.showIDs {
            for showID in showIDs.sorted() {
                sqlite3_bind_int64(statement, bindIndex, showID)
                bindIndex += 1
            }
        }
        for episodeID in scope.episodeIDs.sorted() {
            sqlite3_bind_int64(statement, bindIndex, episodeID)
            bindIndex += 1
        }
        for episodeID in scope.excludedEpisodeIDs.sorted() {
            sqlite3_bind_int64(statement, bindIndex, episodeID)
            bindIndex += 1
        }
    }

    /// Show names find a list's episodes only where the list spans shows; on one show's list
    /// they'd match every row.
    private nonisolated static func searchIncludesShowTitles(_ scope: EpisodeScopeFilter) -> Bool {
        scope.showIDs?.count != 1
    }

    /// What the row, id and count queries share: the WHERE for a resolved scope and the spec's
    /// settings and search, and the search's CTE and join when it ranks.
    private struct EpisodeQueryTerms {
        let search: SearchSQL?
        let whereSQL: String
    }

    private func episodeQueryTerms(
        _ scope: EpisodeScopeFilter,
        spec: EpisodeQuerySpec,
        ranked: Bool
    ) throws -> EpisodeQueryTerms {
        let settings = spec.settings
        let includingShowTitles = Self.searchIncludesShowTitles(scope)
        let search = try searchSQL(for: spec.searchText, includingShowTitles: includingShowTitles, ranked: ranked)
        let exemptEpisodeIDs = spec.exemptEpisodeIDs
        let exemptSearch = exemptEpisodeIDs.isEmpty
            ? nil
            : try searchSQL(for: spec.isFinding ? spec.findText : nil, includingShowTitles: includingShowTitles)
        // A list of what was started, saved or bookmarked is of every show's, followed or not.
        let reaches = settings.filter == .listened || settings.savedOnly || settings.bookmarksOnly
        var whereClauses = episodeScopeClauses(scope, sort: settings.sort, showHidden: settings.showHidden,
                                               reachesUnfollowed: reaches)
            + Self.episodeSettingsClauses(
                settings,
                search: search,
                exemptEpisodeIDs: exemptEpisodeIDs,
                exemptSearch: exemptSearch
            )
        if let onlyEpisodeIDs = spec.onlyEpisodeIDs {
            whereClauses.append(Self.onlyEpisodesSQLPredicate(onlyEpisodeIDs))
        }
        whereClauses += spec.bounds.sqlClauses
        if let fold = showNameFold(scope, spec: spec) {
            whereClauses.append("(e.show_id NOT IN (\(fold.shows)) OR (\(fold.ownMatch)))")
        }
        return EpisodeQueryTerms(search: search, whereSQL: whereClauses.joined(separator: " AND "))
    }

    /// The fold of show-name matches, when this query asks for it and it means anything: a find,
    /// over a list that spans shows.
    private func showNameFold(_ scope: EpisodeScopeFilter, spec: EpisodeQuerySpec) -> (shows: String, ownMatch: String)? {
        guard spec.foldsShowNameMatches, spec.isFinding, Self.searchIncludesShowTitles(scope) else { return nil }
        return showNameFoldSQL(for: spec.searchText)
    }

    /// The shows a find matched by name, each with how many of its episodes the list holds:
    /// the rows `foldsShowNameMatches` left out, a row a show. Empty when the spec doesn't fold.
    public func showNameMatches(_ spec: EpisodeQuerySpec) throws -> [ShowNameMatch] {
        guard let scope = try resolveScope(spec.scope), let fold = showNameFold(scope, spec: spec) else {
            return []
        }
        // The list's episodes as found without the fold, so only a show with episodes in this
        // list, by its settings, is named.
        var unfolded = spec
        unfolded.foldsShowNameMatches = false
        let terms = try episodeQueryTerms(scope, spec: unfolded, ranked: false)
        let sql = """
        SELECT s.id, s.title, s.author, s.artwork_url, COUNT(*)
        FROM episodes e
        INNER JOIN shows s ON s.id = e.show_id
        LEFT JOIN listen_states ls ON ls.episode_id = e.id
        LEFT JOIN hidden_episodes he ON he.episode_id = e.id
        LEFT JOIN episode_downloads ed ON ed.episode_id = e.id AND ed.original_audio_url = e.audio_url
        WHERE \(terms.whereSQL) AND e.show_id IN (\(fold.shows))
        GROUP BY s.id
        ORDER BY s.title COLLATE NOCASE
        LIMIT 20;
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        bindEpisodeScope(statement, scope)

        var matches: [ShowNameMatch] = []
        while try nextRow(statement) {
            matches.append(ShowNameMatch(
                showID: sqlite3_column_int64(statement, 0),
                title: string(from: statement, column: 1),
                author: optionalString(from: statement, column: 2),
                artworkURL: optionalString(from: statement, column: 3),
                episodeCount: Int(sqlite3_column_int64(statement, 4))
            ))
        }
        return matches
    }

    /// The ids of the episodes a query selects, with no order: for a list drawn on as a source,
    /// whose rows are never shown, so none are decoded.
    private func queryEpisodeIDs(_ scope: EpisodeScopeFilter, spec: EpisodeQuerySpec) throws -> Set<Int64> {
        let terms = try episodeQueryTerms(scope, spec: spec, ranked: false)
        let sql = """
        SELECT e.id
        FROM episodes e
        LEFT JOIN listen_states ls ON ls.episode_id = e.id
        LEFT JOIN hidden_episodes he ON he.episode_id = e.id
        LEFT JOIN episode_downloads ed ON ed.episode_id = e.id AND ed.original_audio_url = e.audio_url
        WHERE \(terms.whereSQL);
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        bindEpisodeScope(statement, scope)

        var ids = Set<Int64>()
        while try nextRow(statement) {
            ids.insert(sqlite3_column_int64(statement, 0))
        }
        return ids
    }

    /// Which of these episodes a list's settings let through, whatever its scope: whether one
    /// added to it by hand needs showing anyway. Hidden ones count as let through.
    func settingsAdmit(_ spec: EpisodeQuerySpec) throws -> Set<Int64> {
        guard let ids = spec.onlyEpisodeIDs, !ids.isEmpty else { return [] }
        var settings = spec.settings
        settings.showHidden = true
        if settings.sort == .random { settings.sort = .newestFirst }
        let only = EpisodeQuerySpec(
            scope: EpisodeQuerySpec.Scope(members: EpisodeQuerySpec.Membership(included: ids, isSnapshot: true)),
            settings: settings
        )
        guard let scope = try resolveScope(only.scope) else { return [] }
        return try queryEpisodeIDs(scope, spec: only)
    }

    /// The episode query itself, over a resolved scope. The settings and the search (through the
    /// full-text index) compose into the WHERE; the sort drives ORDER BY, after relevance when
    /// there's a find. Only a random order post-processes the result in Swift.
    private func queryEpisodes(_ scope: EpisodeScopeFilter, spec: EpisodeQuerySpec) throws -> [PodcastEpisode] {
        let settings = spec.settings
        let terms = try episodeQueryTerms(scope, spec: spec, ranked: spec.isFinding)
        let search = terms.search

        let orderClause: String = {
            if spec.isFinding, let relevance = search?.relevance {
                return "\(relevance), \(settings.sort.sqlOrderClause)"
            }
            // As Added: the list's hand-added members first, in the order they were added
            // (`position`), then whatever else the list holds. The id is one of the app's own
            // row ids, so it is written into the SQL as a number.
            if settings.sort == .asAdded, let listID = spec.scope.memberOrderListID {
                return """
                (SELECT m.position FROM episode_list_members m
                 WHERE m.list_id = \(listID) AND m.episode_id = e.id AND m.disposition != 'excluded') ASC NULLS LAST,
                \(settings.sort.sqlOrderClause)
                """
            }
            return settings.sort.sqlOrderClause
        }()
        // A page after a known episode, in a date order without a find's ranking, starts from it.
        let keyset: (comparison: String, afterID: Int64)? = {
            guard spec.isPageable, !spec.isFinding, let afterID = spec.page?.afterEpisodeID,
                  let comparison = settings.sort.keysetComparison else { return nil }
            return (comparison, afterID)
        }()
        let limitClause: String = {
            guard spec.isPageable, let page = spec.page else { return "" }
            if keyset != nil { return "\nLIMIT \(max(0, page.limit))" }
            return "\nLIMIT \(max(0, page.limit)) OFFSET \(max(0, page.offset))"
        }()
        // An id the app read from its own rows, so it's written into the SQL as a number.
        let keysetClause = keyset.map {
            " AND (e.published_at, e.guid, e.id) \($0.comparison) (SELECT published_at, guid, id FROM episodes WHERE id = \($0.afterID))"
        } ?? ""

        let sql = """
        \(search?.with.map { "WITH \($0)" } ?? "")
        SELECT
            e.id,
            e.show_id,
            e.guid,
            e.title,
            e.audio_url,
            e.published_at,
            e.duration,
            COALESCE(ls.position_seconds, 0),
            COALESCE(ls.is_played, 0),
            COALESCE(ls.play_count, 0),
            ls.last_played_at,
            CASE WHEN he.episode_id IS NULL THEN 0 ELSE 1 END,
            s.title,
            s.artwork_url,
            e.artwork_url,
            COALESCE(e.is_saved, 0),
            ed.local_filename,
            ed.downloaded_at,
            ed.byte_count,
            e.removed_from_feed_at,
            \(Self.hasTranscriptSQL),
            COALESCE(e.link_url, '') != '',
            \(Self.episodeTrailingColumnsSQL)
        FROM episodes e
        \(search?.join ?? "")
        LEFT JOIN listen_states ls ON ls.episode_id = e.id
        LEFT JOIN hidden_episodes he ON he.episode_id = e.id
        LEFT JOIN shows s ON s.id = e.show_id
        LEFT JOIN episode_downloads ed ON ed.episode_id = e.id AND ed.original_audio_url = e.audio_url
        WHERE \(terms.whereSQL)\(keysetClause)
        ORDER BY \(orderClause)\(limitClause);
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        bindEpisodeScope(statement, scope)

        var episodes: [PodcastEpisode] = []
        while try nextRow(statement) {
            episodes.append(decodeEpisodeListRow(from: statement))
        }

        if settings.sort == .random {
            return shuffledEpisodes(episodes, seed: settings.randomSeed ?? UInt64(Date().timeIntervalSince1970.bitPattern))
        }

        return episodes
    }

    /// The episodes a list's source lists hold: each source contributes exactly what its own
    /// screen shows (its shows, its own source lists and its membership overlay), so a chain of
    /// lists resolves all the way down. `visited` is the chain above, which stops a loop.
    func resolveEpisodeIDs(
        fromListSources listIDs: Set<Int64>,
        visited: Set<Int64> = []
    ) throws -> Set<Int64> {
        try resolveEpisodeIDs(fromListSources: listIDs, listsByID: nil, visited: visited)
    }

    private func resolveEpisodeIDs(
        fromListSources listIDs: Set<Int64>,
        listsByID: [Int64: EpisodeList]?,
        visited: Set<Int64>
    ) throws -> Set<Int64> {
        let pending = listIDs.subtracting(visited)
        guard !pending.isEmpty else { return [] }
        // Once, rather than per list down the recursion: each load brings every list's scopes,
        // sources and members with it.
        let listsByID = try listsByID ?? Dictionary(
            try loadEpisodeLists().map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var resolved = Set<Int64>()
        for listID in pending.sorted() {
            guard let list = listsByID[listID] else { continue }
            let spec = list.querySpec
            guard let scope = try resolveScope(
                spec.scope,
                listsByID: listsByID,
                visited: visited.union([listID])
            ) else { continue }
            resolved.formUnion(try queryEpisodeIDs(scope, spec: spec))
        }
        return resolved
    }

    /// Episode id → GUID for a set of ids (list backup export: GUIDs are stable across devices).
    public func episodeGUIDs(forIDs ids: Set<Int64>) throws -> [Int64: String] {
        guard !ids.isEmpty else { return [:] }
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ", ")
        let sql = "SELECT id, guid FROM episodes WHERE id IN (\(placeholders));"
        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }
        for (index, id) in ids.sorted().enumerated() {
            sqlite3_bind_int64(statement, Int32(index + 1), id)
        }
        var result: [Int64: String] = [:]
        while try nextRow(statement) {
            result[sqlite3_column_int64(statement, 0)] = string(from: statement, column: 1)
        }
        return result
    }

    /// Episode id → its show's feed address (list backup export: what tells apart a GUID two
    /// shows share).
    func episodeFeedURLs(forIDs ids: Set<Int64>) throws -> [Int64: String] {
        guard !ids.isEmpty else { return [:] }
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ", ")
        let sql = "SELECT e.id, s.feed_url FROM episodes e JOIN shows s ON s.id = e.show_id WHERE e.id IN (\(placeholders));"
        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }
        for (index, id) in ids.sorted().enumerated() {
            sqlite3_bind_int64(statement, Int32(index + 1), id)
        }
        var result: [Int64: String] = [:]
        while try nextRow(statement) {
            result[sqlite3_column_int64(statement, 0)] = string(from: statement, column: 1)
        }
        return result
    }

    /// GUID → episode id for a set of GUIDs (list backup import: resolve members to local rows).
    ///
    /// GUIDs are unique only within a show (`UNIQUE(show_id, guid)`), so the same string can name
    /// an episode in more than one show. When `preferringShowIDs` names one of the candidates,
    /// that one wins; otherwise an ambiguous GUID is left unresolved rather than attaching a
    /// member to the wrong show.
    public func episodeIDs(
        forGUIDs guids: [String],
        preferringShowIDs showIDs: Set<Int64>? = nil
    ) throws -> [String: Int64] {
        guard !guids.isEmpty else { return [:] }
        let placeholders = Array(repeating: "?", count: guids.count).joined(separator: ", ")
        let sql = "SELECT id, show_id, guid FROM episodes WHERE guid IN (\(placeholders));"
        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }
        for (index, guid) in guids.enumerated() {
            bind(text: guid, to: statement, at: Int32(index + 1))
        }

        var matchesByGUID: [String: [(id: Int64, showID: Int64)]] = [:]
        while try nextRow(statement) {
            let match = (
                id: sqlite3_column_int64(statement, 0),
                showID: sqlite3_column_int64(statement, 1)
            )
            matchesByGUID[string(from: statement, column: 2), default: []].append(match)
        }

        var result: [String: Int64] = [:]
        for (guid, matches) in matchesByGUID {
            let preferred = showIDs.map { ids in
                matches.filter { ids.contains($0.showID) }
            } ?? matches
            let candidates = preferred.isEmpty ? matches : preferred
            if candidates.count == 1 {
                result[guid] = candidates[0].id
            }
        }
        return result
    }

    private func episodeIDs(inShows showIDs: Set<Int64>) throws -> Set<Int64> {
        guard !showIDs.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: showIDs.count).joined(separator: ", ")
        let sql = "SELECT id FROM episodes WHERE show_id IN (\(placeholders));"
        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }
        for (index, showID) in showIDs.sorted().enumerated() {
            sqlite3_bind_int64(statement, Int32(index + 1), showID)
        }
        var ids = Set<Int64>()
        while try nextRow(statement) {
            ids.insert(sqlite3_column_int64(statement, 0))
        }
        return ids
    }

    /// Narrows a list's query to the given episodes, to ask whether they're in it now. Written as
    /// literals (ids are integers) so it sits anywhere without moving the scope's placeholders.
    nonisolated static func onlyEpisodesSQLPredicate(_ episodeIDs: Set<Int64>) -> String {
        guard !episodeIDs.isEmpty else {
            return "0 = 1"
        }
        return "e.id IN (\(episodeIDs.sorted().map(String.init).joined(separator: ", ")))"
    }

    /// Excludes episodes pulled from their feed with no download: nothing left to play. Needs the
    /// `e` (episodes) and `ed` (episode_downloads) aliases the episode queries all use.
    nonisolated static let playableEpisodeSQLPredicate =
        "(e.removed_from_feed_at IS NULL OR ed.local_filename IS NOT NULL)"

    public func loadRecentEpisodes(limit: Int, showHidden: Bool = false) throws -> [PodcastEpisode] {
        // Latest Episodes is what's new to listen to, so pulled episodes with nothing downloaded
        // don't belong in it.
        var whereClauses: [String] = [Self.playableEpisodeSQLPredicate, "e.show_id NOT IN (\(Self.unfollowedShowIDsSQL))"]
        if !showHidden {
            whereClauses.append("he.episode_id IS NULL")
        }

        let whereSQL = whereClauses.isEmpty ? "" : "WHERE \(whereClauses.joined(separator: " AND "))"

        let sql = """
        SELECT
            e.id,
            e.show_id,
            e.guid,
            e.title,
            e.audio_url,
            e.published_at,
            e.duration,
            COALESCE(ls.position_seconds, 0),
            COALESCE(ls.is_played, 0),
            COALESCE(ls.play_count, 0),
            ls.last_played_at,
            CASE WHEN he.episode_id IS NULL THEN 0 ELSE 1 END,
            s.title,
            s.artwork_url,
            e.artwork_url,
            COALESCE(e.is_saved, 0),
            ed.local_filename,
            ed.downloaded_at,
            ed.byte_count,
            e.removed_from_feed_at,
            \(Self.hasTranscriptSQL),
            COALESCE(e.link_url, '') != '',
            \(Self.episodeTrailingColumnsSQL)
        FROM episodes e
        LEFT JOIN listen_states ls ON ls.episode_id = e.id
        LEFT JOIN hidden_episodes he ON he.episode_id = e.id
        LEFT JOIN shows s ON s.id = e.show_id
        LEFT JOIN episode_downloads ed ON ed.episode_id = e.id AND ed.original_audio_url = e.audio_url
        \(whereSQL)
        ORDER BY e.published_at DESC
        LIMIT ?;
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int(statement, 1, Int32(max(limit, 0)))

        var episodes: [PodcastEpisode] = []
        while try nextRow(statement) {
            episodes.append(decodeEpisodeListRow(from: statement))
        }
        return episodes
    }

    func loadRecentlyPlayedEpisodes(limit: Int, showHidden: Bool = false) throws -> [PodcastEpisode] {
        var whereClauses: [String] = ["ls.last_played_at IS NOT NULL"]
        if !showHidden {
            whereClauses.append("he.episode_id IS NULL")
        }

        let whereSQL = "WHERE \(whereClauses.joined(separator: " AND "))"

        let sql = """
        SELECT
            e.id,
            e.show_id,
            e.guid,
            e.title,
            e.audio_url,
            e.published_at,
            e.duration,
            COALESCE(ls.position_seconds, 0),
            COALESCE(ls.is_played, 0),
            COALESCE(ls.play_count, 0),
            ls.last_played_at,
            CASE WHEN he.episode_id IS NULL THEN 0 ELSE 1 END,
            s.title,
            s.artwork_url,
            e.artwork_url,
            COALESCE(e.is_saved, 0),
            ed.local_filename,
            ed.downloaded_at,
            ed.byte_count,
            e.removed_from_feed_at,
            \(Self.hasTranscriptSQL),
            COALESCE(e.link_url, '') != '',
            \(Self.episodeTrailingColumnsSQL)
        FROM episodes e
        INNER JOIN listen_states ls ON ls.episode_id = e.id
        LEFT JOIN hidden_episodes he ON he.episode_id = e.id
        LEFT JOIN shows s ON s.id = e.show_id
        LEFT JOIN episode_downloads ed ON ed.episode_id = e.id AND ed.original_audio_url = e.audio_url
        \(whereSQL)
        ORDER BY ls.last_played_at DESC
        LIMIT ?;
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int(statement, 1, Int32(max(limit, 0)))

        var episodes: [PodcastEpisode] = []
        while try nextRow(statement) {
            episodes.append(decodeEpisodeListRow(from: statement))
        }
        return episodes
    }

    public func loadEpisode(episodeID: Int64) throws -> PodcastEpisode? {
        let sql = """
        SELECT
            e.id,
            e.show_id,
            e.guid,
            e.title,
            e.description,
            e.audio_url,
            e.published_at,
            e.duration,
            COALESCE(ls.position_seconds, 0),
            COALESCE(ls.is_played, 0),
            COALESCE(ls.play_count, 0),
            ls.last_played_at,
            CASE WHEN he.episode_id IS NULL THEN 0 ELSE 1 END,
            s.title,
            s.artwork_url,
            e.artwork_url,
            COALESCE(e.is_saved, 0),
            ed.local_filename,
            ed.downloaded_at,
            ed.byte_count,
            e.removed_from_feed_at,
            \(Self.hasTranscriptSQL),
            COALESCE(e.link_url, '') != '',
            \(Self.episodeTrailingColumnsSQL)
        FROM episodes e
        LEFT JOIN listen_states ls ON ls.episode_id = e.id
        LEFT JOIN hidden_episodes he ON he.episode_id = e.id
        LEFT JOIN shows s ON s.id = e.show_id
        LEFT JOIN episode_downloads ed ON ed.episode_id = e.id AND ed.original_audio_url = e.audio_url
        WHERE e.id = ?
        LIMIT 1;
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int64(statement, 1, episodeID)

        guard try nextRow(statement) else {
            return nil
        }

        return decodeEpisode(from: statement)
    }

    // Detail-shape row: includes e.description (column 4). Used by
    // loadEpisode and any caller that needs the full episode body.
    func decodeEpisode(from statement: OpaquePointer?) -> PodcastEpisode {
        PodcastEpisode(
            id: sqlite3_column_int64(statement, 0),
            showID: sqlite3_column_int64(statement, 1),
            guid: string(from: statement, column: 2),
            title: string(from: statement, column: 3),
            showTitle: optionalString(from: statement, column: 13),
            episodeDescription: optionalString(from: statement, column: 4) ?? "",
            audioURL: string(from: statement, column: 5),
            publishedAt: date(from: statement, column: 6),
            duration: optionalDouble(from: statement, column: 7),
            state: EpisodeListenState(
                positionSeconds: sqlite3_column_double(statement, 8),
                isPlayed: sqlite3_column_int(statement, 9) == 1,
                playCount: Int(sqlite3_column_int(statement, 10)),
                lastPlayedAt: optionalDate(from: statement, column: 11)
            ),
            episodeArtworkURL: optionalString(from: statement, column: 15),
            showArtworkURL: optionalString(from: statement, column: 14),
            isHidden: sqlite3_column_int(statement, 12) == 1,
            isSaved: sqlite3_column_int(statement, 16) == 1,
            download: decodeEpisodeDownload(from: statement),
            removedFromFeedAt: optionalDate(from: statement, column: 20),
            hasTranscript: sqlite3_column_int(statement, 21) == 1,
            hasPageLink: sqlite3_column_int(statement, 22) == 1,
            hasBookmarks: sqlite3_column_int(statement, 23) == 1,
            previewFeedURL: optionalString(from: statement, column: 24),
            numbering: decodeNumbering(from: statement, at: 25),
            feedDuration: .some(optionalDouble(from: statement, column: 29))
        )
    }

    // List-shape row: same columns as the detail row but with e.description
    // omitted from the SELECT (and from the column indices below). List
    // queries skip the description so we don't allocate it per row; search
    // and detail fetch descriptions on demand via loadEpisodeDescriptions.
    func decodeEpisodeListRow(from statement: OpaquePointer?) -> PodcastEpisode {
        PodcastEpisode(
            id: sqlite3_column_int64(statement, 0),
            showID: sqlite3_column_int64(statement, 1),
            guid: string(from: statement, column: 2),
            title: string(from: statement, column: 3),
            showTitle: optionalString(from: statement, column: 12),
            episodeDescription: "",
            audioURL: string(from: statement, column: 4),
            publishedAt: date(from: statement, column: 5),
            duration: optionalDouble(from: statement, column: 6),
            state: EpisodeListenState(
                positionSeconds: sqlite3_column_double(statement, 7),
                isPlayed: sqlite3_column_int(statement, 8) == 1,
                playCount: Int(sqlite3_column_int(statement, 9)),
                lastPlayedAt: optionalDate(from: statement, column: 10)
            ),
            episodeArtworkURL: optionalString(from: statement, column: 14),
            showArtworkURL: optionalString(from: statement, column: 13),
            isHidden: sqlite3_column_int(statement, 11) == 1,
            isSaved: sqlite3_column_int(statement, 15) == 1,
            download: decodeEpisodeListRowDownload(from: statement),
            removedFromFeedAt: optionalDate(from: statement, column: 19),
            hasTranscript: sqlite3_column_int(statement, 20) == 1,
            hasPageLink: sqlite3_column_int(statement, 21) == 1,
            hasBookmarks: sqlite3_column_int(statement, 22) == 1,
            previewFeedURL: optionalString(from: statement, column: 23),
            numbering: decodeNumbering(from: statement, at: 24),
            feedDuration: .some(optionalDouble(from: statement, column: 28))
        )
    }

    /// The four numbering columns of `episodeTrailingColumnsSQL`, from `column` on.
    func decodeNumbering(from statement: OpaquePointer?, at column: Int32) -> EpisodeNumbering {
        func int(_ index: Int32) -> Int? {
            sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(statement, index))
        }
        return EpisodeNumbering(
            season: int(column),
            seasonName: optionalString(from: statement, column: column + 1),
            episode: int(column + 2),
            kind: optionalString(from: statement, column: column + 3).flatMap(EpisodeNumbering.Kind.init(rawValue:))
        )
    }

    // Download fields for the list-shape SELECT (columns 16/17/18).
    private func decodeEpisodeListRowDownload(from statement: OpaquePointer?) -> EpisodeDownload? {
        guard let localFilename = optionalString(from: statement, column: 16),
              let localFileURL = EpisodeDownloadStorage.localFileURL(filename: localFilename)
        else {
            return nil
        }

        let byteCount: Int64? = sqlite3_column_type(statement, 18) == SQLITE_NULL
            ? nil
            : sqlite3_column_int64(statement, 18)

        return EpisodeDownload(
            localFileURL: localFileURL,
            downloadedAt: date(from: statement, column: 17),
            byteCount: byteCount
        )
    }

    // Batch description fetch for paths that intentionally loaded
    // description-less list rows. Returns only the ids found.
    public func loadEpisodeDescriptions(episodeIDs: [Int64]) throws -> [Int64: String] {
        guard !episodeIDs.isEmpty else { return [:] }

        var result: [Int64: String] = [:]
        result.reserveCapacity(episodeIDs.count)

        // In batches: find in All Episodes asks for the whole library, which can outgrow
        // SQLite's limit on bound parameters in one statement.
        let batchSize = 2_000
        for batchStart in stride(from: 0, to: episodeIDs.count, by: batchSize) {
            let batch = episodeIDs[batchStart..<min(batchStart + batchSize, episodeIDs.count)]
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ", ")
            let sql = "SELECT id, COALESCE(description, '') FROM episodes WHERE id IN (\(placeholders));"

            var statement: OpaquePointer?
            try prepare(sql: sql, into: &statement)
            defer { sqlite3_finalize(statement) }

            for (index, id) in batch.enumerated() {
                sqlite3_bind_int64(statement, Int32(index + 1), id)
            }

            while try nextRow(statement) {
                result[sqlite3_column_int64(statement, 0)] = string(from: statement, column: 1)
            }
        }
        return result
    }

    func decodeEpisodeDownload(from statement: OpaquePointer?) -> EpisodeDownload? {
        // The DB row is authoritative here; we deliberately skip a per-row
        // `fileExists` syscall because this decoder runs on every episode list
        // query. Stale rows (file deleted out-of-band) are pruned by
        // `reconcileEpisodeDownloads` at startup; playback also re-checks
        // before using the local URL and falls back to streaming.
        guard let localFilename = optionalString(from: statement, column: 17),
              let localFileURL = EpisodeDownloadStorage.localFileURL(filename: localFilename)
        else {
            return nil
        }

        let byteCount: Int64? = sqlite3_column_type(statement, 19) == SQLITE_NULL
            ? nil
            : sqlite3_column_int64(statement, 19)

        return EpisodeDownload(
            localFileURL: localFileURL,
            downloadedAt: date(from: statement, column: 18),
            byteCount: byteCount
        )
    }

    struct EpisodeDownloadRecord: Sendable {
        let episodeID: Int64
        let originalAudioURL: String
        let localFilename: String
        let downloadedAt: Date
        let byteCount: Int64?

        init(
            episodeID: Int64,
            originalAudioURL: String,
            localFilename: String,
            downloadedAt: Date,
            byteCount: Int64?
        ) {
            self.episodeID = episodeID
            self.originalAudioURL = originalAudioURL
            self.localFilename = localFilename
            self.downloadedAt = downloadedAt
            self.byteCount = byteCount
        }
    }

    func episodeDownloadRecord(episodeID: Int64) throws -> EpisodeDownloadRecord? {
        let sql = """
        SELECT episode_id, original_audio_url, local_filename, downloaded_at, byte_count
        FROM episode_downloads
        WHERE episode_id = ?
        LIMIT 1;
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int64(statement, 1, episodeID)

        guard try nextRow(statement) else {
            return nil
        }

        return decodeEpisodeDownloadRecord(from: statement)
    }

    func loadAllEpisodeDownloadRecords() throws -> [(episodeID: Int64, localFilename: String)] {
        let sql = "SELECT episode_id, local_filename FROM episode_downloads;"

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        var records: [(episodeID: Int64, localFilename: String)] = []
        while try nextRow(statement) {
            records.append((
                episodeID: sqlite3_column_int64(statement, 0),
                localFilename: string(from: statement, column: 1)
            ))
        }
        return records
    }

    /// A show's downloads with what each is by, for keeping one past an unfollow.
    func showDownloads(showID: Int64) throws -> [ShowDownload] {
        try syncRows(
            """
            SELECT e.guid, d.original_audio_url, d.local_filename, d.downloaded_at, d.byte_count,
                   COALESCE(m.skipped = 0, 0)
            FROM episode_downloads d
            INNER JOIN episodes e ON e.id = d.episode_id
            LEFT JOIN auto_download_marks m ON m.episode_id = d.episode_id
            WHERE e.show_id = ?;
            """,
            [.int(showID)]
        ) { statement in
            ShowDownload(
                guid: string(from: statement, column: 0),
                originalAudioURL: string(from: statement, column: 1),
                localFilename: string(from: statement, column: 2),
                downloadedAt: date(from: statement, column: 3),
                byteCount: sqlite3_column_type(statement, 4) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 4),
                isAutomatic: sqlite3_column_int64(statement, 5) != 0
            )
        }
    }

    struct ShowDownload: Sendable {
        let guid: String
        let originalAudioURL: String
        let localFilename: String
        let downloadedAt: Date
        let byteCount: Int64?
        let isAutomatic: Bool
    }

    func loadEpisodeDownloadFilenames(showID: Int64) throws -> [String] {
        let sql = """
        SELECT ed.local_filename
        FROM episode_downloads ed
        INNER JOIN episodes e ON e.id = ed.episode_id
        WHERE e.show_id = ?;
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int64(statement, 1, showID)

        var filenames: [String] = []
        while try nextRow(statement) {
            filenames.append(string(from: statement, column: 0))
        }
        return filenames
    }

    func saveEpisodeDownload(
        episodeID: Int64,
        originalAudioURL: String,
        localFilename: String,
        downloadedAt: Date,
        byteCount: Int64?
    ) throws {
        let sql = """
        INSERT INTO episode_downloads (
            episode_id,
            original_audio_url,
            local_filename,
            downloaded_at,
            byte_count
        )
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(episode_id)
        DO UPDATE SET
            original_audio_url = excluded.original_audio_url,
            local_filename = excluded.local_filename,
            downloaded_at = excluded.downloaded_at,
            byte_count = excluded.byte_count;
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int64(statement, 1, episodeID)
        bind(text: originalAudioURL, to: statement, at: 2)
        bind(text: localFilename, to: statement, at: 3)
        sqlite3_bind_double(statement, 4, downloadedAt.timeIntervalSince1970)
        if let byteCount {
            sqlite3_bind_int64(statement, 5, byteCount)
        } else {
            sqlite3_bind_null(statement, 5)
        }

        try stepDone(statement)
    }

    func deleteEpisodeDownload(episodeID: Int64) throws {
        let sql = "DELETE FROM episode_downloads WHERE episode_id = ?;"

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_int64(statement, 1, episodeID)
        try stepDone(statement)
    }

    private func decodeEpisodeDownloadRecord(from statement: OpaquePointer?) -> EpisodeDownloadRecord {
        let byteCount: Int64? = sqlite3_column_type(statement, 4) == SQLITE_NULL
            ? nil
            : sqlite3_column_int64(statement, 4)

        return EpisodeDownloadRecord(
            episodeID: sqlite3_column_int64(statement, 0),
            originalAudioURL: string(from: statement, column: 1),
            localFilename: string(from: statement, column: 2),
            downloadedAt: date(from: statement, column: 3),
            byteCount: byteCount
        )
    }

    /// Writes asset duration when the feed omitted `itunes:duration`; does not overwrite a positive RSS value.
    func setEpisodeDurationFromPlaybackIfMissing(episodeID: Int64, durationSeconds: TimeInterval) throws {
        guard durationSeconds.isFinite, durationSeconds > 0 else {
            return
        }

        let sql = """
        UPDATE episodes
        SET duration = ?
        WHERE id = ?
          AND (duration IS NULL OR duration <= 0);
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_double(statement, 1, durationSeconds)
        sqlite3_bind_int64(statement, 2, episodeID)

        try stepDone(statement)
    }

    /// Replaces the stored duration with the length the player measured, and keeps it through
    /// later refreshes. The feed's `itunes:duration` is often the edit before ads were inserted,
    /// which left the header promising 29m while playback said 32m left.
    func setEpisodeDurationFromPlayback(episodeID: Int64, durationSeconds: TimeInterval) throws {
        guard durationSeconds.isFinite, durationSeconds > 0 else {
            return
        }

        let sql = """
        UPDATE episodes
        SET duration = ?, duration_measured = 1
        WHERE id = ?
          AND (duration IS NULL OR duration_measured = 0 OR abs(duration - ?) >= 1);
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_double(statement, 1, durationSeconds)
        sqlite3_bind_int64(statement, 2, episodeID)
        sqlite3_bind_double(statement, 3, durationSeconds)

        try stepDone(statement)
    }

    func shuffledEpisodes(_ episodes: [PodcastEpisode], seed: UInt64) -> [PodcastEpisode] {
        var generator = LCG(seed: seed == 0 ? 0x9e3779b97f4a7c15 : seed)
        var values = episodes

        guard values.count > 1 else {
            return values
        }

        for index in stride(from: values.count - 1, through: 1, by: -1) {
            let swapIndex = Int(generator.next() % UInt64(index + 1))
            if swapIndex != index {
                values.swapAt(index, swapIndex)
            }
        }

        return values
    }

    private struct LCG {
        private var state: UInt64

        init(seed: UInt64) {
            state = seed
        }

        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }
    }
}

public enum EpisodeDownloadStorage: Sendable {
    private static let directoryName = "EpisodeDownloads"

    // Application Support is process-stable; memoize so episode list decoding
    // doesn't pay a `FileManager.urls(for:in:)` lookup per row.
    private static let cachedDefaultDirectoryURL: URL? = {
        guard let supportURL = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            return nil
        }
        return supportURL.appendingPathComponent(directoryName, isDirectory: true)
    }()

    static func downloadsDirectoryURL(fileManager: FileManager = .default) throws -> URL {
        if fileManager === FileManager.default, let cached = cachedDefaultDirectoryURL {
            return cached
        }

        guard let supportURL = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw PodcastDatabaseError.databasePath
        }

        return supportURL.appendingPathComponent(directoryName, isDirectory: true)
    }

    static func localFileURL(filename: String, fileManager: FileManager = .default) -> URL? {
        if fileManager === FileManager.default, let cached = cachedDefaultDirectoryURL {
            return cached.appendingPathComponent(filename, isDirectory: false)
        }

        guard let directoryURL = try? downloadsDirectoryURL(fileManager: fileManager) else {
            return nil
        }

        return directoryURL.appendingPathComponent(filename, isDirectory: false)
    }

    public static func makeFilename(episodeID: Int64, sourceURL: URL, id: UUID = UUID()) -> String {
        let pathExtension = sanitizedPathExtension(from: sourceURL)
        // An episode of a show that isn't followed has a negative id, which the name below
        // would read back as another episode's: named apart, and never adopted by its name.
        if EphemeralPreviewEpisode.isEphemeral(episodeID) {
            return "outside-\(episodeID.magnitude)-\(id.uuidString).\(pathExtension)"
        }
        return "episode-\(episodeID)-\(id.uuidString).\(pathExtension)"
    }

    /// The episode a `makeFilename` name belongs to.
    public static func episodeID(fromFilename filename: String) -> Int64? {
        let parts = filename.split(separator: "-", maxSplits: 2)
        guard parts.count == 3, parts[0] == "episode" else {
            return nil
        }
        return Int64(parts[1])
    }

    private static func sanitizedPathExtension(from sourceURL: URL) -> String {
        let rawExtension = sourceURL.pathExtension.lowercased()
        let allowed = CharacterSet.alphanumerics

        if !rawExtension.isEmpty,
           rawExtension.count <= 8,
           rawExtension.unicodeScalars.allSatisfy({ allowed.contains($0) })
        {
            return rawExtension
        }

        return "mp3"
    }
}
