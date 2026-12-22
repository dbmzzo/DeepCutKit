// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// What a row of `episodes` holds that an episode as drawn doesn't: when this library first
/// saw it, and the page the feed gives it.
public struct EpisodeRecordDetails: Equatable, Sendable {
    /// Nil only for a row that was never given one (none should be).
    public var addedAt: Date?
    /// The episode's web page, where the feed names one with a web address.
    public var pageURL: URL?

    public init(addedAt: Date?, pageURL: URL?) {
        self.addedAt = addedAt
        self.pageURL = pageURL
    }
}

/// How a show's feed has been doing: when it last answered a refresh, and since when it has
/// failed for a reason of its own.
public struct ShowFeedStatus: Equatable, Sendable {
    public var lastRefreshed: Date?
    public var failingSince: Date?

    public init(lastRefreshed: Date?, failingSince: Date?) {
        self.lastRefreshed = lastRefreshed
        self.failingSince = failingSince
    }
}

extension PodcastDatabase {
    /// The feed answered a refresh (or a follow), whether or not it had changed.
    func noteFeedRefreshed(showID: Int64, at date: Date = Date()) throws {
        var statement: OpaquePointer?
        try prepare(sql: "UPDATE shows SET last_refreshed_at = ? WHERE id = ?;", into: &statement)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, date.timeIntervalSince1970)
        sqlite3_bind_int64(statement, 2, showID)
        try stepDone(statement)
    }

    /// Every show's feed status, by show id.
    public func showFeedStatuses() throws -> [Int64: ShowFeedStatus] {
        var statement: OpaquePointer?
        try prepare(sql: "SELECT id, last_refreshed_at, feed_failed_since FROM shows WHERE is_subscribed = 1;", into: &statement)
        defer { sqlite3_finalize(statement) }
        var statuses: [Int64: ShowFeedStatus] = [:]
        while try nextRow(statement) {
            statuses[sqlite3_column_int64(statement, 0)] = ShowFeedStatus(
                lastRefreshed: optionalDate(from: statement, column: 1),
                failingSince: optionalDate(from: statement, column: 2)
            )
        }
        return statuses
    }

    /// The added date and page of each of these library episodes. An id with no row (an
    /// episode of a show that isn't followed) is left out.
    public func episodeRecordDetails(episodeIDs: [Int64]) throws -> [Int64: EpisodeRecordDetails] {
        let ids = episodeIDs.filter { $0 > 0 }
        guard !ids.isEmpty else { return [:] }
        var details: [Int64: EpisodeRecordDetails] = [:]
        // In pieces, under SQLite's limit on bound values.
        for start in stride(from: 0, to: ids.count, by: 500) {
            let chunk = ids[start ..< min(start + 500, ids.count)]
            let marks = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
            var statement: OpaquePointer?
            try prepare(sql: "SELECT id, added_at, link_url FROM episodes WHERE id IN (\(marks));", into: &statement)
            defer { sqlite3_finalize(statement) }
            for (index, id) in chunk.enumerated() {
                sqlite3_bind_int64(statement, Int32(index + 1), id)
            }
            while try nextRow(statement) {
                let page = optionalString(from: statement, column: 2)
                    .flatMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    .flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil }
                details[sqlite3_column_int64(statement, 0)] = EpisodeRecordDetails(
                    addedAt: optionalDate(from: statement, column: 1), pageURL: page
                )
            }
        }
        return details
    }

    /// The library episodes first seen at `date` or later, newest published first, hidden ones
    /// left out: what refreshes (and follows) since then brought in.
    public func episodeIDs(addedSince date: Date, showID: Int64? = nil, limit: Int = 10_000) throws -> [Int64] {
        let sql = """
        SELECT e.id FROM episodes e
        LEFT JOIN hidden_episodes he ON he.episode_id = e.id
        WHERE e.added_at >= ?1 AND he.episode_id IS NULL AND (?2 IS NULL OR e.show_id = ?2)
        ORDER BY e.published_at DESC, e.id DESC
        LIMIT ?3;
        """
        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, date.timeIntervalSince1970)
        if let showID { sqlite3_bind_int64(statement, 2, showID) } else { sqlite3_bind_null(statement, 2) }
        sqlite3_bind_int64(statement, 3, Int64(max(limit, 1)))
        var ids: [Int64] = []
        while try nextRow(statement) {
            ids.append(sqlite3_column_int64(statement, 0))
        }
        return ids
    }

    /// The library episodes whose title is exactly this, letter case aside (ASCII letters'
    /// case, as SQLite folds it), newest first.
    public func episodeIDs(titled title: String) throws -> [Int64] {
        let sql = "SELECT id FROM episodes WHERE title = ? COLLATE NOCASE ORDER BY published_at DESC, id DESC LIMIT 50;"
        var statement: OpaquePointer?
        try prepare(sql: sql, into: &statement)
        defer { sqlite3_finalize(statement) }
        bind(text: title.trimmingCharacters(in: .whitespacesAndNewlines), to: statement, at: 1)
        var ids: [Int64] = []
        while try nextRow(statement) {
            ids.append(sqlite3_column_int64(statement, 0))
        }
        return ids
    }
}
