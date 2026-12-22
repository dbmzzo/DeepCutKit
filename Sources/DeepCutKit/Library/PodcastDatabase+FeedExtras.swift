// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// Podcasting 2.0's tags beyond seasons, chapters and transcripts, as the last refresh of each
/// feed stored them (`shows.feed_extras`, `episodes.feed_extras`). Facts of the feed.
extension PodcastDatabase {
    /// A show's people, funding, update frequency and podroll.
    public func showFeedExtras(showID: Int64) throws -> ShowFeedExtras {
        try syncRows("SELECT feed_extras FROM shows WHERE id = ?;", [.int(showID)]) {
            FeedExtrasCoding.decode(ShowFeedExtras.self, from: optionalString(from: $0, column: 0))
        }.first.flatMap { $0 } ?? ShowFeedExtras()
    }

    /// What an episode's page shows of it: its own people (its show's where it names none) and
    /// its own funding.
    public func episodeExtras(episodeID: Int64) throws -> EpisodeExtras {
        let row = try syncRows(
            "SELECT e.feed_extras, s.feed_extras FROM episodes e JOIN shows s ON s.id = e.show_id WHERE e.id = ?;",
            [.int(episodeID)]
        ) { statement in
            (
                FeedExtrasCoding.decode(EpisodeFeedExtras.self, from: optionalString(from: statement, column: 0)) ?? EpisodeFeedExtras(),
                FeedExtrasCoding.decode(ShowFeedExtras.self, from: optionalString(from: statement, column: 1)) ?? ShowFeedExtras()
            )
        }.first
        guard let row else { return .none }
        return EpisodeExtras(episode: row.0, show: row.1)
    }

    /// The names of the people each show's feed puts on the show itself, a show's on one line,
    /// for finding a show by its hosts as by its name. Shows naming nobody are left out.
    func showPeopleNames() throws -> [Int64: String] {
        var names: [Int64: String] = [:]
        for (id, text) in try syncRows("SELECT id, feed_extras FROM shows WHERE feed_extras IS NOT NULL;", row: {
            (sqlite3_column_int64($0, 0), optionalString(from: $0, column: 1))
        }) {
            guard let people = FeedExtrasCoding.decode(ShowFeedExtras.self, from: text)?.people, !people.isEmpty else { continue }
            names[id] = people.map(\.name).joined(separator: " ")
        }
        return names
    }

    // MARK: Feed moves

    /// Where each show's feed is fetched from, where that isn't its own address: the new
    /// address its feed said it moved to (`<itunes:new-feed-url>`), once taken. The show's
    /// identity (`feed_url`, its sync records) never moves.
    func movedFeedURLs() throws -> [Int64: String] {
        var moved: [Int64: String] = [:]
        for (id, url) in try syncRows("SELECT id, moved_to_url FROM shows WHERE moved_to_url IS NOT NULL;", row: {
            (sqlite3_column_int64($0, 0), string(from: $0, column: 1))
        }) where !url.isEmpty {
            moved[id] = url
        }
        return moved
    }

    /// Takes a feed's move: the show is fetched from `url` from now on. Nil, or the show's own
    /// address, takes it back.
    func setMovedFeedURL(showID: Int64, to url: String?) throws {
        var statement: OpaquePointer?
        try prepare(sql: """
        UPDATE shows SET moved_to_url = CASE WHEN ?1 IS NULL OR ?1 = feed_url THEN NULL ELSE ?1 END WHERE id = ?2;
        """, into: &statement)
        defer { sqlite3_finalize(statement) }
        bind(text: url, to: statement, at: 1)
        sqlite3_bind_int64(statement, 2, showID)
        try stepDone(statement)
    }

    /// What tells each followed show apart under another address, for a directory's answer to
    /// list it once and as followed (`PodcastDirectory.grouped`).
    public func followedShowIdentities() throws -> [FollowedShowIdentity] {
        try syncRows(
            "SELECT feed_url, moved_to_url, podcast_guid, title, author FROM shows WHERE is_subscribed = 1;"
        ) { statement in
            FollowedShowIdentity(
                feedURL: string(from: statement, column: 0), movedToURL: optionalString(from: statement, column: 1),
                podcastGUID: optionalString(from: statement, column: 2), title: string(from: statement, column: 3),
                author: optionalString(from: statement, column: 4)
            )
        }
    }

    /// A followed show that is the feed at `feedURL` under another address: a feed it was
    /// fetched from since its move, or the same `<podcast:guid>` under the same title (case and
    /// the spaces round it aside). A guid alone is a claim any feed can make of any show, and
    /// would let one stop another being followed; the title with it is what a second address
    /// of one show has. Nil where there is none, or where `feedURL` is the show's own address
    /// (following again refreshes it).
    func followedShow(sameAs feedURL: String, podcastGUID: String?, title: String?) throws -> (id: Int64, title: String)? {
        func folded(_ text: String?) -> String {
            text?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        }
        let key = FeedIdentity.key(for: feedURL)
        let guid = folded(podcastGUID)
        let name = folded(title)
        let rows = try syncRows(
            "SELECT id, title, feed_url, moved_to_url, podcast_guid FROM shows WHERE is_subscribed = 1;"
        ) { statement in
            (id: sqlite3_column_int64(statement, 0), title: string(from: statement, column: 1),
             feedURL: string(from: statement, column: 2), moved: optionalString(from: statement, column: 3),
             guid: optionalString(from: statement, column: 4))
        }
        // Its own address is that show, followed again.
        if rows.contains(where: { FeedIdentity.key(for: $0.feedURL) == key }) { return nil }
        let match = rows.first { row in
            if let moved = row.moved, FeedIdentity.key(for: moved) == key { return true }
            if !guid.isEmpty, !name.isEmpty, folded(row.guid) == guid, folded(row.title) == name { return true }
            return false
        }
        return match.map { ($0.id, $0.title) }
    }

    /// The channel's `<podcast:guid>` as the last refresh stored it.
    public func podcastGUID(showID: Int64) throws -> String? {
        try syncRows("SELECT podcast_guid FROM shows WHERE id = ?;", [.int(showID)]) {
            optionalString(from: $0, column: 0)
        }.first.flatMap { $0 }
    }
}
