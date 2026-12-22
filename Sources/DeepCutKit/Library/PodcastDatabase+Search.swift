// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// Episode search, kept in SQLite's full-text index (FTS5) so it scales with the library: every
/// list's find, a saved list's "contains text", and the Recent screens all match against
/// `episode_search` here rather than holding the library's text in memory.
///
/// The index holds each episode's title, show name, notes, (once fetched) its transcript and the notes of the bookmarks kept in it as plain text, keyed by episode id
/// (`rowid`), by the words in them. A second, `episode_search_infix`, holds titles alone by every
/// three letters (trigrams), so a word can be found partway into another ("cast" in "Podcast").
/// Both are contentless (`content=''`): the words are indexed, the text itself isn't kept a second
/// time. `episodes.search_index_version` marks what's current; anything behind
/// `searchIndexVersion` — new episodes, edited ones, ones whose show was renamed — is indexed
/// again by `indexEpisodesForSearch`, which feed refreshes call as they save and a background pass
/// runs at launch. A trigger removes an episode's entries when the episode goes.
extension PodcastDatabase {
    /// Bump to rebuild every entry, after a change to what's indexed or how.
    nonisolated static let searchIndexVersion = 8

    /// Title over show name over notes over the transcript, as `bm25` weights; a bookmark's
    /// note, the reader's own words about the episode, under its title alone; the people the
    /// feed names on it (`<podcast:person>`) a little under that.
    private nonisolated static let searchColumnWeights = "10.0, 4.0, 1.0, 0.5, 6.0, 5.0"

    nonisolated static let searchSchemaStatements = [
        """
        CREATE VIRTUAL TABLE IF NOT EXISTS episode_search USING fts5(
            title, show_title, notes, transcript, bookmarks, people,
            content = '', contentless_delete = 1,
            tokenize = 'unicode61 remove_diacritics 2',
            prefix = '2 3'
        );
        """,
        """
        CREATE VIRTUAL TABLE IF NOT EXISTS episode_search_infix USING fts5(
            title,
            content = '', contentless_delete = 1,
            tokenize = 'trigram remove_diacritics 1'
        );
        """,
        "DROP TRIGGER IF EXISTS episodes_search_cleanup;",
        """
        CREATE TRIGGER episodes_search_cleanup AFTER DELETE ON episodes
        BEGIN
            DELETE FROM episode_search WHERE rowid = old.id;
            DELETE FROM episode_search_infix WHERE rowid = old.id;
        END;
        """
    ]

    struct SearchIndexSource: Sendable {
        let id: Int64
        let title: String
        let showTitle: String
        let rawDescription: String
        /// The fetched transcript's lines, as stored (JSON), or empty.
        var transcriptCues: String = ""
        /// The notes of the bookmarks kept in it, a line each, or empty.
        var bookmarkNotes: String = ""
        /// Its `EpisodeFeedExtras` as stored, or empty.
        var feedExtras: String = ""

        init(
            id: Int64,
            title: String,
            showTitle: String,
            rawDescription: String,
            transcriptCues: String = "",
            bookmarkNotes: String = "",
            feedExtras: String = ""
        ) {
            self.feedExtras = feedExtras
            self.id = id
            self.title = title
            self.showTitle = showTitle
            self.rawDescription = rawDescription
            self.transcriptCues = transcriptCues
            self.bookmarkNotes = bookmarkNotes
        }
    }

    struct SearchIndexEntry: Sendable {
        let id: Int64
        let title: String
        let showTitle: String
        let notes: String
        let transcript: String
        let bookmarks: String
        /// The names of the people the feed puts on this episode itself, a line each: the
        /// show's own hosts are on every episode, and are found by the show instead.
        let people: String

        /// The notes as words, not markup: tag names and attributes would otherwise be searchable.
        init(_ source: SearchIndexSource) {
            id = source.id
            title = source.title
            showTitle = source.showTitle
            notes = EpisodeDescriptionFormatter.plainText(source.rawDescription) ?? ""
            transcript = source.transcriptCues.isEmpty
                ? ""
                : ((try? JSONDecoder().decode([TranscriptCue].self, from: Data(source.transcriptCues.utf8))) ?? [])
                    .map(\.text).joined(separator: "\n")
            bookmarks = source.bookmarkNotes
            let extras = FeedExtrasCoding.decode(EpisodeFeedExtras.self, from: source.feedExtras) ?? EpisodeFeedExtras()
            people = extras.people.map(\.name).joined(separator: "\n")
        }
    }

    /// Episodes whose index entry is missing or out of date, oldest id first; one show's only, or
    /// the whole library's.
    ///
    /// Read through the backlog's partial index (`searchBacklogIndexName`), so the pass at launch
    /// over a library that is all current reads no episode, and a refresh's own show or episode
    /// is found by its key. The statement names only the narrowing asked for: a `? IS NULL OR …`
    /// clause keeps SQLite from using any index for it.
    func episodesNeedingSearchIndex(showID: Int64? = nil, episodeID: Int64? = nil, limit: Int) throws -> [SearchIndexSource] {
        let sql = Self.searchIndexBacklogSQL(byShow: showID != nil, byEpisode: episodeID != nil)

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }

        var index: Int32 = 1
        if let showID {
            sqlite3_bind_int64(statement, index, showID)
            index += 1
        }
        if let episodeID {
            sqlite3_bind_int64(statement, index, episodeID)
            index += 1
        }
        sqlite3_bind_int(statement, index, Int32(max(limit, 1)))

        var sources: [SearchIndexSource] = []
        while try nextRow(statement) {
            sources.append(
                SearchIndexSource(
                    id: sqlite3_column_int64(statement, 0),
                    title: string(from: statement, column: 1),
                    showTitle: string(from: statement, column: 2),
                    rawDescription: string(from: statement, column: 3),
                    transcriptCues: string(from: statement, column: 4),
                    bookmarkNotes: string(from: statement, column: 5),
                    feedExtras: string(from: statement, column: 6)
                )
            )
        }
        return sources
    }

    /// The backlog's statement, from fixed pieces only: which narrowing it has, never a value.
    /// The version is written in, not bound: SQLite uses a partial index only for a term it can
    /// see implies the index's own.
    nonisolated static func searchIndexBacklogSQL(byShow: Bool, byEpisode: Bool) -> String {
        """
        SELECT e.id, e.title, COALESCE(s.title, ''), COALESCE(e.description, ''), COALESCE(t.cues, ''),
            COALESCE((SELECT group_concat(pn.note, char(10)) FROM episode_bookmarks pn WHERE pn.episode_id = e.id AND pn.note != ''), ''),
            COALESCE(e.feed_extras, '')
        FROM episodes e
        LEFT JOIN shows s ON s.id = e.show_id
        LEFT JOIN episode_transcripts t ON t.episode_id = e.id
        WHERE e.search_index_version < \(searchIndexVersion)\(byShow ? " AND e.show_id = ?" : "")\(byEpisode ? " AND e.id = ?" : "")
        ORDER BY e.id
        LIMIT ?;
        """
    }

    /// The backlog's index: the episodes behind this build's index, in id order, which is the
    /// order the backlog is read in. Named for the version, as its condition holds it.
    nonisolated static let searchBacklogIndexName = "idx_episodes_search_backlog_v\(searchIndexVersion)"
    private nonisolated static let searchBacklogIndexPrefix = "idx_episodes_search_backlog_v"

    /// Makes the backlog's index for this version and drops one an earlier version left, whose
    /// condition would hold every episode once the version went up.
    nonisolated static func installSearchBacklogIndex(on db: OpaquePointer) throws {
        var stale: [String] = []
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(
            db,
            "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'episodes' AND substr(name, 1, \(searchBacklogIndexPrefix.utf8.count)) = '\(searchBacklogIndexPrefix)';",
            -1, &statement, nil
        ) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW {
                if let name = sqlite3_column_text(statement, 0).map({ String(cString: $0) }), name != searchBacklogIndexName {
                    stale.append(name)
                }
            }
        }
        sqlite3_finalize(statement)
        for name in stale {
            try execute(sql: "DROP INDEX IF EXISTS \"\(name)\";", on: db)
        }
        try execute(
            sql: "CREATE INDEX IF NOT EXISTS \(searchBacklogIndexName) ON episodes(id) WHERE search_index_version < \(searchIndexVersion);",
            on: db
        )
    }

    /// Replaces these episodes' entries and marks them current, in one transaction.
    func writeSearchIndex(_ entries: [SearchIndexEntry]) throws {
        guard !entries.isEmpty else { return }

        try inTransaction {
            var delete: OpaquePointer?
            var insert: OpaquePointer?
            var deleteTitle: OpaquePointer?
            var insertTitle: OpaquePointer?
            var mark: OpaquePointer?
            try prepare(sql: "DELETE FROM episode_search WHERE rowid = ?;", into: &delete)
            defer { sqlite3_finalize(delete) }
            try prepare(sql: "INSERT INTO episode_search (rowid, title, show_title, notes, transcript, bookmarks, people) VALUES (?, ?, ?, ?, ?, ?, ?);", into: &insert)
            defer { sqlite3_finalize(insert) }
            try prepare(sql: "DELETE FROM episode_search_infix WHERE rowid = ?;", into: &deleteTitle)
            defer { sqlite3_finalize(deleteTitle) }
            try prepare(sql: "INSERT INTO episode_search_infix (rowid, title) VALUES (?, ?);", into: &insertTitle)
            defer { sqlite3_finalize(insertTitle) }
            try prepare(sql: "UPDATE episodes SET search_index_version = ? WHERE id = ?;", into: &mark)
            defer { sqlite3_finalize(mark) }

            for entry in entries {
                sqlite3_bind_int64(delete, 1, entry.id)
                try stepDone(delete)
                sqlite3_reset(delete)

                sqlite3_bind_int64(insert, 1, entry.id)
                bind(text: entry.title, to: insert, at: 2)
                bind(text: entry.showTitle, to: insert, at: 3)
                bind(text: entry.notes, to: insert, at: 4)
                bind(text: entry.transcript, to: insert, at: 5)
                bind(text: entry.bookmarks, to: insert, at: 6)
                bind(text: entry.people, to: insert, at: 7)
                try stepDone(insert)
                sqlite3_reset(insert)

                sqlite3_bind_int64(deleteTitle, 1, entry.id)
                try stepDone(deleteTitle)
                sqlite3_reset(deleteTitle)

                sqlite3_bind_int64(insertTitle, 1, entry.id)
                bind(text: entry.title, to: insertTitle, at: 2)
                try stepDone(insertTitle)
                sqlite3_reset(insertTitle)

                sqlite3_bind_int(mark, 1, Int32(Self.searchIndexVersion))
                sqlite3_bind_int64(mark, 2, entry.id)
                try stepDone(mark)
                sqlite3_reset(mark)
            }
        }
    }

    /// Indexes up to `limit` of a show's (or the library's) episodes that need it, here on the
    /// database's own executor; returns how many it did. For the handful a feed refresh brings; a
    /// pass over a whole library formats the notes off this actor instead
    /// (`PodcastRepository.buildSearchIndex`).
    @discardableResult
    func indexEpisodesForSearch(showID: Int64? = nil, episodeID: Int64? = nil, limit: Int = 200) throws -> Int {
        let sources = try episodesNeedingSearchIndex(showID: showID, episodeID: episodeID, limit: limit)
        try writeSearchIndex(sources.map(SearchIndexEntry.init))
        return sources.count
    }

    /// Everything still to index, at once; for tests and previews, which can't wait on the pass.
    public func indexAllEpisodesForSearch() throws {
        while try indexEpisodesForSearch(limit: 500) > 0 {}
    }

    /// Marks a show's episodes for re-indexing when its name changes, since each entry carries it.
    func invalidateSearchIndexIfShowRenamed(showID: Int64, newTitle: String) throws {
        let sql = """
        UPDATE episodes SET search_index_version = 0
        WHERE show_id = ?
          AND EXISTS (SELECT 1 FROM shows WHERE id = ? AND title IS NOT ?);
        """
        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, showID)
        sqlite3_bind_int64(statement, 2, showID)
        bind(text: newTitle, to: statement, at: 3)
        try stepDone(statement)
    }

    // MARK: - Matching

    /// A search as SQL against the indexes: a clause per term for what it keeps, one for what it
    /// leaves out, and — when asked to rank — a `WITH` and join that score each episode. Match
    /// expressions are written into the SQL as literals, so the clauses can sit anywhere in a
    /// statement without disturbing its placeholders.
    struct SearchSQL: Sendable {
        /// Goes after `WITH`, ahead of the statement; nil unless ranking.
        let with: String?
        /// Join onto `episodes e`; nil unless ranking.
        let join: String?
        let clauses: [String]
        /// `ORDER BY` this for best match first; nil unless ranking.
        let relevance: String?

        init(with: String?, join: String?, clauses: [String], relevance: String?) {
            self.with = with
            self.join = join
            self.clauses = clauses
            self.relevance = relevance
        }
    }

    func searchSQL(for searchText: String?, includingShowTitles: Bool, ranked: Bool = false) throws -> SearchSQL? {
        let query = EpisodeSearchQuery.parse(searchText ?? "")
        guard !query.isEmpty else {
            return query.matchesNothing
                ? SearchSQL(with: nil, join: nil, clauses: ["0 = 1"], relevance: nil)
                : nil
        }
        let match = query.fullTextMatch(includingShowTitles: includingShowTitles)

        func literal(_ expression: String) -> String {
            "'" + expression.replacingOccurrences(of: "'", with: "''") + "'"
        }
        func matching(_ clause: EpisodeSearchQuery.FullTextMatch.Clause) -> String {
            var select = "SELECT rowid FROM episode_search WHERE episode_search MATCH \(literal(clause.wordStart))"
            if let midWord = clause.midWord {
                select += " UNION SELECT rowid FROM episode_search_infix WHERE episode_search_infix MATCH \(literal(midWord))"
            }
            return select
        }

        var clauses = match.included.map { "e.id IN (\(matching($0)))" }
        if !match.excluded.isEmpty {
            // Everything left out as one match per index, not a SELECT per word joined by UNION:
            // SQLite caps a compound SELECT at 500 terms, so about 250 exclusions surfaced a raw
            // "too many terms in compound SELECT" error.
            func either(_ expressions: [String]) -> String {
                expressions.map { "(\($0))" }.joined(separator: " OR ")
            }
            var select = "SELECT rowid FROM episode_search WHERE episode_search MATCH \(literal(either(match.excluded.map(\.wordStart))))"
            let midWords = match.excluded.compactMap(\.midWord)
            if !midWords.isEmpty {
                select += " UNION SELECT rowid FROM episode_search_infix WHERE episode_search_infix MATCH \(literal(either(midWords)))"
            }
            clauses.append("e.id NOT IN (\(select))")
        }

        // Materialized so the full-text query runs once, not once per episode it's joined to.
        // Episodes found only partway into a title word aren't in it, and rank after.
        guard ranked, let ranking = match.ranking else {
            return SearchSQL(with: nil, join: nil, clauses: clauses, relevance: nil)
        }
        let rankWith = """
        search_rank AS MATERIALIZED (
            SELECT rowid AS id, bm25(episode_search, \(Self.searchColumnWeights)) AS rank
            FROM episode_search WHERE episode_search MATCH \(literal(ranking))
        )
        """
        guard let together = match.together else {
            return SearchSQL(
                with: rankWith,
                join: "LEFT JOIN search_rank ON search_rank.id = e.id",
                clauses: clauses,
                relevance: "COALESCE(search_rank.rank, 0)"
            )
        }
        // Where the words stand together, first: every episode with all of
        // them still matches, but a name read as one comes before the same words spread out.
        // bm25 is lower-is-better and small, so a fixed step puts these ahead of the rest.
        return SearchSQL(
            with: rankWith + """
            ,
            search_together AS MATERIALIZED (
                SELECT rowid AS id FROM episode_search WHERE episode_search MATCH \(literal(together))
            )
            """,
            join: """
            LEFT JOIN search_rank ON search_rank.id = e.id
            LEFT JOIN search_together ON search_together.id = e.id
            """,
            clauses: clauses,
            relevance: "(COALESCE(search_rank.rank, 0) - CASE WHEN search_together.id IS NULL THEN 0 ELSE 1000000 END)"
        )
    }

    /// For `EpisodeQuerySpec.foldsShowNameMatches`: `shows` selects the ids of the shows whose
    /// names hold every word of the text, and `ownMatch` holds for an episode (`e`) whose own
    /// title, notes or transcript does. Nil when the text has no words to find.
    func showNameFoldSQL(for searchText: String?) -> (shows: String, ownMatch: String)? {
        let query = EpisodeSearchQuery.parse(searchText ?? "")
        guard !query.isEmpty, let showTitleMatch = query.showTitleMatch else { return nil }
        func literal(_ expression: String) -> String {
            "'" + expression.replacingOccurrences(of: "'", with: "''") + "'"
        }
        let own = query.fullTextMatch(includingShowTitles: false).included.map { clause -> String in
            var select = "SELECT rowid FROM episode_search WHERE episode_search MATCH \(literal(clause.wordStart))"
            if let midWord = clause.midWord {
                select += " UNION SELECT rowid FROM episode_search_infix WHERE episode_search_infix MATCH \(literal(midWord))"
            }
            return "e.id IN (\(select))"
        }
        return (
            shows: """
            SELECT DISTINCT show_id FROM episodes
            WHERE id IN (SELECT rowid FROM episode_search WHERE episode_search MATCH \(literal(showTitleMatch)))
            """,
            ownMatch: own.joined(separator: " AND ")
        )
    }

    /// Ids of the episodes a search matches, best first, optionally among `episodeIDs` only — for
    /// lists that are already in memory (the Recent screens, the add-episodes picker).
    public func matchingEpisodeIDs(
        searchText: String,
        includingShowTitles: Bool = true,
        among episodeIDs: [Int64]? = nil
    ) throws -> [Int64] {
        guard let search = try searchSQL(for: searchText, includingShowTitles: includingShowTitles, ranked: true) else {
            return episodeIDs ?? []
        }
        if let episodeIDs, episodeIDs.isEmpty { return [] }

        var ranked: [(id: Int64, rank: Double)] = []
        let batches: [ArraySlice<Int64>?] = episodeIDs.map { ids in
            stride(from: 0, to: ids.count, by: 2_000).map { ids[$0..<min($0 + 2_000, ids.count)] }
        } ?? [nil]

        for batch in batches {
            var clauses = search.clauses
            if let batch {
                clauses.insert("e.id IN (\(Array(repeating: "?", count: batch.count).joined(separator: ", ")))", at: 0)
            }
            let rank = search.relevance ?? "0"
            let sql = """
            \(search.with.map { "WITH \($0)" } ?? "")
            SELECT e.id, \(rank)
            FROM episodes e
            \(search.join ?? "")
            WHERE \(clauses.isEmpty ? "1 = 1" : clauses.joined(separator: " AND "));
            """

            var statement: OpaquePointer?
            try prepare(sql: sql, into: &statement)
            defer { sqlite3_finalize(statement) }

            var index: Int32 = 1
            for id in batch ?? [] {
                sqlite3_bind_int64(statement, index, id)
                index += 1
            }
            while try nextRow(statement) {
                ranked.append((sqlite3_column_int64(statement, 0), sqlite3_column_double(statement, 1)))
            }
        }

        // bm25 is lower-is-better (and 0 for title-only, partway-into-a-word matches). Ties keep the caller's order, or id order without one.
        let position = Dictionary(uniqueKeysWithValues: (episodeIDs ?? []).enumerated().map { ($1, $0) })
        return ranked
            .sorted { lhs, rhs in
                if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
                return (position[lhs.id] ?? Int(lhs.id)) < (position[rhs.id] ?? Int(rhs.id))
            }
            .map(\.id)
    }

    /// The library's search, a show at a time: for each show with episodes whose own title,
    /// notes or transcript match, its best `perShow` (best match first, then newest) and how
    /// many matched in all. Shows are in the order of their best match. Hidden episodes are
    /// left out, as a list leaves them out. A show's name isn't searched here: every episode
    /// of it would match.
    ///
    /// `order` is which of a show's matches are kept and how the shows stand: by the best match, or by date, the shows then by their most recent or
    /// their earliest match. The count is the same in every order.
    func searchByShow(
        text: String, perShow: Int = 3, order: LibrarySearchOrder = .bestMatch
    ) throws -> [ShowSearchHits] {
        try searchByShowUnchecked(text: text, perShow: perShow, order: order)
    }

    /// What My Library's search finds: a followed show's episodes, and of a show that isn't
    /// followed the ones the reader kept (`keptEpisodeSQL`). One only started, whose row is
    /// let go of in time, isn't found.
    nonisolated static let searchableEpisodeSQL =
        "(e.show_id NOT IN (\(unfollowedShowIDsSQL)) OR \(keptEpisodeSQL))"

    private func searchByShowUnchecked(
        text: String, perShow: Int, order: LibrarySearchOrder
    ) throws -> [ShowSearchHits] {
        guard let search = try searchSQL(for: text, includingShowTitles: false, ranked: true) else {
            return []
        }
        let clauses = search.clauses + ["he.episode_id IS NULL", Self.searchableEpisodeSQL]
        let sql = """
        WITH \(search.with.map { $0 + "," } ?? "")
        matched AS (
            SELECT e.id AS id, e.show_id AS show_id, e.published_at AS published_at,
                   \(search.relevance ?? "0") AS rank
            FROM episodes e
            \(search.join ?? "")
            LEFT JOIN hidden_episodes he ON he.episode_id = e.id
            WHERE \(clauses.joined(separator: " AND "))
        ),
        placed AS (
            SELECT id, show_id,
                   ROW_NUMBER() OVER (PARTITION BY show_id ORDER BY \(order.withinShowSQL)) AS place,
                   COUNT(*) OVER (PARTITION BY show_id) AS total,
                   \(order.showKeySQL) OVER (PARTITION BY show_id) AS best
            FROM matched
        )
        SELECT id, show_id, total FROM placed WHERE place <= ?
        ORDER BY best \(order.showKeyDescends ? "DESC" : "ASC"), show_id, place;
        """

        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(max(perShow, 1)))

        var hits: [ShowSearchHits] = []
        while try nextRow(statement) {
            let episodeID = sqlite3_column_int64(statement, 0)
            let showID = sqlite3_column_int64(statement, 1)
            if let last = hits.indices.last, hits[last].showID == showID {
                hits[last].episodeIDs.append(episodeID)
            } else {
                hits.append(ShowSearchHits(
                    showID: showID,
                    episodeIDs: [episodeID],
                    matchCount: Int(sqlite3_column_int64(statement, 2))
                ))
            }
        }
        return hits
    }

    /// How many episodes the words match in all and across how many shows, by `searchByShow`'s
    /// rules: what Search says over its results, which list 50 shows at
    /// most and so can't be added up.
    func searchTally(text: String) throws -> (episodes: Int, shows: Int) {
        // Ranked as `searchByShow` is, so the same rows match; the rank itself isn't read.
        guard let search = try searchSQL(for: text, includingShowTitles: false, ranked: true) else {
            return (0, 0)
        }
        let clauses = search.clauses + ["he.episode_id IS NULL", Self.searchableEpisodeSQL]
        let sql = """
        \(search.with.map { "WITH " + $0 } ?? "")
        SELECT COUNT(*), COUNT(DISTINCT e.show_id)
        FROM episodes e
        \(search.join ?? "")
        LEFT JOIN hidden_episodes he ON he.episode_id = e.id
        WHERE \(clauses.joined(separator: " AND "));
        """
        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }
        guard try nextRow(statement) else { return (0, 0) }
        return (Int(sqlite3_column_int64(statement, 0)), Int(sqlite3_column_int64(statement, 1)))
    }

    /// What Search searched of transcripts: of the episodes it reads (hidden ones out, an
    /// unfollowed show's kept ones in), how many have a transcript to search (the feed's or one
    /// kept here), and how many of those are kept here.
    func searchTranscriptCoverage() throws -> TranscriptCoverage {
        let sql = """
        SELECT COALESCE(SUM(COALESCE(e.transcript_url, '') != '' OR EXISTS (SELECT 1 FROM episode_transcripts kt WHERE kt.episode_id = e.id)), 0),
               COALESCE(SUM(EXISTS (SELECT 1 FROM episode_transcripts kt WHERE kt.episode_id = e.id)), 0)
        FROM episodes e
        LEFT JOIN hidden_episodes he ON he.episode_id = e.id
        WHERE he.episode_id IS NULL AND \(Self.searchableEpisodeSQL);
        """
        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }
        guard try nextRow(statement) else { return TranscriptCoverage(searched: 0, of: 0) }
        return TranscriptCoverage(searched: Int(sqlite3_column_int64(statement, 1)), of: Int(sqlite3_column_int64(statement, 0)))
    }

    /// Every episode of one show the words match, by `searchByShow`'s rules (hidden ones
    /// out, the show's name not searched) and in its order within a show, newest first
    /// unless another is asked for: the ones a show's count in Search stands for, for
    /// selecting them all and for listing more of them under the show. `offset` passes over
    /// the first so many, so a caller can read on past `limit` a page at a time.
    func searchEpisodeIDs(
        text: String, showID: Int64, order: LibrarySearchOrder = .newest, limit: Int? = 500, offset: Int = 0
    ) throws -> [Int64] {
        guard let search = try searchSQL(for: text, includingShowTitles: false, ranked: true) else {
            return []
        }
        let clauses = search.clauses + ["he.episode_id IS NULL", Self.searchableEpisodeSQL, "e.show_id = ?"]
        let sql = """
        WITH \(search.with.map { $0 + "," } ?? "")
        matched AS (
            SELECT e.id AS id, e.published_at AS published_at, \(search.relevance ?? "0") AS rank
            FROM episodes e
            \(search.join ?? "")
            LEFT JOIN hidden_episodes he ON he.episode_id = e.id
            WHERE \(clauses.joined(separator: " AND "))
        )
        SELECT id FROM matched ORDER BY \(order.withinShowSQL) LIMIT ? OFFSET ?;
        """
        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, showID)
        // SQLite reads a negative limit as none.
        sqlite3_bind_int64(statement, 2, limit.map { Int64(max($0, 1)) } ?? -1)
        sqlite3_bind_int64(statement, 3, Int64(max(offset, 0)))
        var ids: [Int64] = []
        while try nextRow(statement) {
            ids.append(sqlite3_column_int64(statement, 0))
        }
        return ids
    }

    /// How many episodes of one show the words match, by the same rules: all of them, however
    /// many `searchEpisodeIDs` reads at a time.
    func searchEpisodeCount(text: String, showID: Int64) throws -> Int {
        guard let search = try searchSQL(for: text, includingShowTitles: false) else { return 0 }
        let clauses = search.clauses + ["he.episode_id IS NULL", Self.searchableEpisodeSQL, "e.show_id = ?"]
        let sql = """
        SELECT COUNT(*) FROM episodes e
        LEFT JOIN hidden_episodes he ON he.episode_id = e.id
        WHERE \(clauses.joined(separator: " AND "));
        """
        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, showID)
        guard try nextRow(statement) else { return 0 }
        return Int(sqlite3_column_int64(statement, 0))
    }
}

/// How the library's search is ordered: by how well each episode matches, or by date. It
/// orders both a show's episodes and the shows, which stay groups in every order.
public enum LibrarySearchOrder: String, CaseIterable, Identifiable, Hashable, Sendable {
    case bestMatch
    case newest
    case oldest

    public var id: Self { self }

    // Fixed text, chosen by the case: nothing of the reader's reaches the statement here.
    /// A show's matches, first to last.
    var withinShowSQL: String {
        switch self {
        case .bestMatch: "rank, published_at DESC, id DESC"
        case .newest: "published_at DESC, id DESC"
        case .oldest: "published_at ASC, id ASC"
        }
    }

    /// What a show is placed by: its best match, its most recent, or its earliest.
    var showKeySQL: String {
        switch self {
        case .bestMatch: "MIN(rank)"
        case .newest: "MAX(published_at)"
        case .oldest: "MIN(published_at)"
        }
    }

    var showKeyDescends: Bool { self == .newest }
}

/// One show's episodes in a library search: its first matches' ids in the order asked for
/// (best first, unless by date), and how many of its episodes matched in all.
struct ShowSearchHits: Equatable, Sendable {
    let showID: Int64
    var episodeIDs: [Int64]
    let matchCount: Int

    init(showID: Int64, episodeIDs: [Int64], matchCount: Int) {
        self.showID = showID
        self.episodeIDs = episodeIDs
        self.matchCount = matchCount
    }
}

/// A show in the library's search with its matching episodes under it. A show found by its
/// name or author alone has none.
public struct LibrarySearchGroup: Identifiable, Equatable, Sendable {
    public let show: PodcastShow
    /// False for a show that isn't followed, found by an episode the reader kept of it: its
    /// page is its feed's, not the library's.
    public var isFollowed = true
    public var episodes: [PodcastEpisode]
    /// How many of the show's episodes matched; `episodes` holds the best few.
    public let matchCount: Int
    /// For an episode whose title doesn't hold the words: the piece of its notes that does,
    /// by episode id, so its row can say why it is there.
    public var matchLines: [Int64: String] = [:]
    /// For an episode whose title does hold them: where, so a row that cuts its title short
    /// can show the stretch that matched.
    public var titleStretches: [Int64: EpisodeSearchQuery.TitleStretch] = [:]

    public var id: Int64 { show.id }

    public init(
        show: PodcastShow,
        episodes: [PodcastEpisode],
        matchCount: Int,
        matchLines: [Int64: String] = [:],
        titleStretches: [Int64: EpisodeSearchQuery.TitleStretch] = [:]
    ) {
        self.show = show
        self.episodes = episodes
        self.matchCount = matchCount
        self.matchLines = matchLines
        self.titleStretches = titleStretches
    }
}

/// One of the reader's lists found in the library's search by its name, with how many
/// episodes it holds as the root counts them.
public struct LibrarySearchList: Identifiable, Equatable, Sendable {
    public let list: EpisodeList
    public let episodeCount: Int

    public var id: Int64 { list.id }

    public init(list: EpisodeList, episodeCount: Int) {
        self.list = list
        self.episodeCount = episodeCount
    }
}

/// How many episodes a find searched the transcripts of (`searched`: those with one kept on
/// this device) out of how many it read (`of`).
public struct TranscriptCoverage: Hashable, Sendable {
    public var searched: Int
    public var of: Int

    public init(searched: Int, of: Int) {
        self.searched = searched
        self.of = of
    }

    /// Whether it's worth saying: some episodes have a transcript and some don't. With none,
    /// a find never searched any, and with all, it searched them all; neither needs a word.
    public var isPartial: Bool { searched > 0 && searched < of }
}
