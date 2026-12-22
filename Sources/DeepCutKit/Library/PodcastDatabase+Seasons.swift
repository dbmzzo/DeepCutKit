// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// One season of a show, as its feed numbers it.
public struct ShowSeason: Identifiable, Hashable, Sendable {
    public let number: Int
    /// The publisher's name for it (`<podcast:season name>`), where it gives one.
    public var name: String?
    public var episodeCount: Int

    public var id: Int { number }

    public init(number: Int, name: String? = nil, episodeCount: Int) {
        self.number = number
        self.name = name
        self.episodeCount = episodeCount
    }
}

/// How a show's feed numbers its episodes: what its page offers of seasons and Episode Order.
public struct ShowNumbering: Equatable, Sendable {
    /// Its seasons, first first.
    public var seasons: [ShowSeason]
    /// Whether any episode has a season or a number, which is when Episode Order means anything.
    public var isNumbered: Bool

    public init(seasons: [ShowSeason] = [], isNumbered: Bool = false) {
        self.seasons = seasons
        self.isNumbered = isNumbered
    }

    public static let none = ShowNumbering()

    /// A picker is offered only for more than one season: with one, it narrows nothing.
    public var offersSeasonPicker: Bool { seasons.count > 1 }

    /// The same from episodes in hand: a show's page read from its feed.
    public static func of(_ episodes: [PodcastEpisode], showHidden: Bool = true) -> ShowNumbering {
        var counts: [Int: Int] = [:]
        var names: [Int: String] = [:]
        var isNumbered = false
        for episode in episodes where showHidden || !episode.isHidden {
            if episode.numbering.season != nil || episode.numbering.episode != nil { isNumbered = true }
            guard let season = episode.numbering.season else { continue }
            counts[season, default: 0] += 1
            if names[season] == nil, let name = episode.numbering.seasonName { names[season] = name }
        }
        let seasons = counts.keys.sorted().map { ShowSeason(number: $0, name: names[$0], episodeCount: counts[$0] ?? 0) }
        return ShowNumbering(seasons: seasons, isNumbered: isNumbered)
    }
}

/// Where a full episode with neither a season nor a number stands among its show's numbered
/// ones: by its date (otherwise a show's untagged first episode went last in Episode Order,
/// after Season 2, and Season 1 left it out). It takes the season of the first episode with
/// one published at or after it, and stands just before the first numbered one at or after it.
/// One after them all keeps no season, and goes last as before. Only in a show that has a
/// season (an index lookup first), so a show without one pays nothing.
enum EffectiveNumberingSQL {
    private static let isLoose = """
        (e.season IS NULL AND e.episode_number IS NULL AND COALESCE(e.episode_type, 'full') = 'full' \
        AND EXISTS (SELECT 1 FROM episodes s WHERE s.show_id = e.show_id AND s.season IS NOT NULL))
        """

    /// The season an episode is counted in.
    static let season = """
        COALESCE(e.season, CASE WHEN \(isLoose) THEN (SELECT n.season FROM episodes n \
        WHERE n.show_id = e.show_id AND n.season IS NOT NULL AND n.published_at >= e.published_at \
        ORDER BY n.published_at ASC, n.id ASC LIMIT 1) END)
        """

    /// The number it is ordered by within that season: half a step before its next numbered
    /// neighbour.
    static let number = """
        COALESCE(e.episode_number, CASE WHEN \(isLoose) THEN (SELECT n.episode_number - 0.5 FROM episodes n \
        WHERE n.show_id = e.show_id AND n.episode_number IS NOT NULL AND n.published_at >= e.published_at \
        ORDER BY n.published_at ASC, n.id ASC LIMIT 1) END)
        """
}

extension EpisodeSortOption {
    /// Episode Order over episodes in hand, as `sqlOrderClause` has it: for a page read from a
    /// feed.
    public static func episodeOrderPrecedes(_ lhs: PodcastEpisode, _ rhs: PodcastEpisode, ascending: Bool) -> Bool {
        /// Nil last whichever way, then the value in the order's direction; equal is nil.
        func compare(_ left: Int?, _ right: Int?) -> Bool? {
            switch (left, right) {
            case let (left?, right?) where left != right: return ascending ? left < right : left > right
            case (_?, nil): return true
            case (nil, _?): return false
            default: return nil
            }
        }
        if let decided = compare(lhs.numbering.season, rhs.numbering.season) { return decided }
        if let decided = compare(lhs.numbering.episode, rhs.numbering.episode) { return decided }
        if lhs.publishedAt != rhs.publishedAt {
            return ascending ? lhs.publishedAt < rhs.publishedAt : lhs.publishedAt > rhs.publishedAt
        }
        if lhs.guid != rhs.guid {
            return Array(lhs.guid.utf8).lexicographicallyPrecedes(rhs.guid.utf8) == ascending
        }
        return ascending ? lhs.id < rhs.id : lhs.id > rhs.id
    }
}

extension PodcastDatabase {
    /// How the show's feed numbers its episodes. Hidden episodes are counted only with
    /// `showHidden`, as the page shows them.
    public func showNumbering(showID: Int64, showHidden: Bool = false) throws -> ShowNumbering {
        let hidden = showHidden ? "" : " AND NOT EXISTS (SELECT 1 FROM hidden_episodes he WHERE he.episode_id = e.id)"
        let seasons = try syncRows(
            """
            SELECT season, MAX(season_name), COUNT(*) FROM (
                SELECT \(EffectiveNumberingSQL.season) AS season, e.season_name AS season_name FROM episodes e
                WHERE e.show_id = ?\(hidden)
            ) WHERE season IS NOT NULL
            GROUP BY season ORDER BY season;
            """,
            [.int(showID)]
        ) { statement in
            ShowSeason(
                number: Int(sqlite3_column_int64(statement, 0)),
                name: optionalString(from: statement, column: 1),
                episodeCount: Int(sqlite3_column_int64(statement, 2))
            )
        }
        let isNumbered = try !seasons.isEmpty || syncRows(
            "SELECT 1 FROM episodes e WHERE e.show_id = ? AND e.episode_number IS NOT NULL\(hidden) LIMIT 1;",
            [.int(showID)]
        ) { _ in true }.first == true
        return ShowNumbering(seasons: seasons, isNumbered: isNumbered)
    }

    /// The seasons of several shows together, by number: what a list limited to them can be
    /// narrowed to. Season 2 counts every show's season 2; a name is kept only where the shows
    /// that have the season agree on it.
    public func seasons(showIDs: Set<Int64>) throws -> [ShowSeason] {
        guard !showIDs.isEmpty else { return [] }
        let ids = showIDs.sorted().map(String.init).joined(separator: ", ")
        return try syncRows(
            """
            SELECT season,
                   CASE WHEN COUNT(DISTINCT COALESCE(season_name, '')) = 1 THEN MAX(season_name) END,
                   COUNT(*)
            FROM (
                SELECT \(EffectiveNumberingSQL.season) AS season, e.season_name AS season_name FROM episodes e
                WHERE e.show_id IN (\(ids))
            ) WHERE season IS NOT NULL
            GROUP BY season ORDER BY season;
            """
        ) { statement in
            ShowSeason(
                number: Int(sqlite3_column_int64(statement, 0)),
                name: optionalString(from: statement, column: 1),
                episodeCount: Int(sqlite3_column_int64(statement, 2))
            )
        }
    }
}
