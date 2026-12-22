// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SQLite3
import XCTest
@testable import DeepCutKit

/// What unfollowing and following write to a list's fields on the device where the reader
/// acts (`Docs/SyncModel.md`, "Writes"): a list limited to shows that had the show picks it
/// under Unfollowed Shows, and a follow spends a pick and, as the reader chose, adds the
/// show to a list limited to shows or the episodes kept of it. Each case is the field diff
/// around the act, list by list, which is what the executable model writes for it.
final class SyncListPickTests: XCTestCase {
    private let feedA = "https://a.example/feed.rss"
    private let feedB = "https://b.example/feed.rss"
    private var keyA: String { FeedIdentity.key(for: feedA) }
    private var keyB: String { FeedIdentity.key(for: feedB) }

    private func feed(_ title: String, _ guids: [String]) -> ParsedFeed {
        ParsedFeed(title: title, author: nil, summary: nil, artworkURL: nil, episodes: guids.map {
            ParsedEpisode(guid: $0, title: $0, description: "", audioURL: "https://example.com/\(title)/\($0).mp3",
                          publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 100, artworkURL: nil)
        })
    }

    private struct Library {
        var db: PodcastDatabase
        var showA: Int64
        var showB: Int64
        /// Each list's sync id, by title.
        var lists: [String: String]
    }

    /// Five lists, each a case:
    /// - Limited: limited to A and B.
    /// - TakesAll: limited to A, and takes every unfollowed show.
    /// - Picked: limited to A, with A already picked under Unfollowed Shows.
    /// - Hand: limited to B, holding A's a1 by hand.
    /// - Everything: every show, with A picked.
    private func library() async throws -> Library {
        let db = try PodcastDatabase(preview: ())
        let showA = try await db.upsertFeed(feedURL: feedA, feed: feed("A", ["a1", "a2"]))
        let showB = try await db.upsertFeed(feedURL: feedB, feed: feed("B", ["b1"]))
        var lists: [String: String] = [:]
        func make(_ title: String, shows: Set<Int64>?) async throws -> Int64 {
            let id = try await db.saveEpisodeList(title: title, showID: nil, selectedShowIDs: shows, sort: .newestFirst, filter: .all,
                                                  downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil)
            lists[title] = try await db.syncRows("SELECT sync_id FROM episode_lists WHERE id = ?;", [.int(id)]) {
                String(cString: sqlite3_column_text($0, 0))
            }.first
            return id
        }
        _ = try await make("Limited", shows: [showA, showB])
        let takesAll = try await make("TakesAll", shows: [showA])
        try await db.updateEpisodeListIncludesUnfollowed(id: takesAll, includes: true)
        let picked = try await make("Picked", shows: [showA])
        try await db.updateEpisodeListUnfollowedShows(id: picked, keys: [keyA])
        let hand = try await make("Hand", shows: [showB])
        let a1 = try await db.episodeID(feedURL: feedA, episodeGUID: "a1")
        try await db.addEpisodesToList(listID: hand, episodeIDs: [XCTUnwrap(a1)])
        let everything = try await make("Everything", shows: nil)
        try await db.updateEpisodeListUnfollowedShows(id: everything, keys: [keyA])
        return Library(db: db, showA: showA, showB: showB, lists: lists)
    }

    /// The fields an act wrote, as "record field=value", with the stamps they were written
    /// under (by record), for lists named by title.
    private func written(_ library: Library, around act: () async throws -> Void) async throws -> (lines: [String: Set<String>], stamps: [String: Set<SyncStamp>]) {
        let before = try await library.db.allSyncFields()
        try await act()
        let after = try await library.db.allSyncFields()
        let titles = Dictionary(library.lists.map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        var lines: [String: Set<String>] = [:]
        var stamps: [String: Set<SyncStamp>] = [:]
        for (record, fields) in after {
            for (name, field) in fields where before[record]?[name] != field {
                let label: String
                switch record.kind {
                case "list": label = titles[record.parts[0]] ?? record.parts[0]
                case "show": label = record.parts[0] == keyA ? "show A" : "show B"
                default: label = record.kind
                }
                let shown = name.replacingOccurrences(of: keyA, with: "A").replacingOccurrences(of: keyB, with: "B")
                    .replacingOccurrences(of: String(SyncRecordKey.separator), with: "/")
                lines[label, default: []].insert("\(shown)=\(field.value.canonical)")
                stamps[label, default: []].insert(field.stamp)
            }
        }
        return (lines, stamps)
    }

    private func unfollowed() async throws -> Library {
        let library = try await library()
        try await library.db.deleteShow(showID: library.showA)
        return library
    }

    func testAnUnfollowPicksTheShowForAListLimitedToItAndNothingElse() async throws {
        let library = try await library()
        let (lines, stamps) = try await written(library) { try await library.db.deleteShow(showID: library.showA) }
        // The cut, then one write a list, each its own stamp after the cut.
        XCTAssertEqual(lines["Limited"], ["live=true", "ushow.A=true"])
        XCTAssertNil(lines["TakesAll"], "a list taking every unfollowed show has it anyway")
        XCTAssertNil(lines["Picked"], "already picked")
        XCTAssertNil(lines["Hand"], "its hand-added episode is held, with nothing to write but its snap")
        XCTAssertNil(lines["Everything"], "not limited to shows")
        XCTAssertEqual(lines["show A"].map { $0.filter { $0.hasPrefix("sub=") } }, ["sub=false"])
        XCTAssertNil(lines["ep"], "the held episode's snap was written when the list first held it")
        let cut = try XCTUnwrap(stamps["show A"]?.first)
        XCTAssertEqual(stamps["Limited"]?.count, 1)
        XCTAssertLessThan(cut, try XCTUnwrap(stamps["Limited"]?.first))
    }

    func testFollowingAnUnfollowWritesNoPick() async throws {
        let library = try await library()
        let (lines, _) = try await written(library) {
            try await library.db.syncUnfollow(feedKey: self.keyA)
            try await library.db.deleteShow(showID: library.showA, followingSync: true)
        }
        XCTAssertEqual(Set(lines.keys), ["show A"], "only the follow's own unfollow, which a fetched record would carry")
    }

    func testFollowingForOnlyTheKeptEpisodesSpendsEachPickAndAddsThemByHand() async throws {
        let library = try await unfollowed()
        let (lines, stamps) = try await written(library) {
            _ = try await library.db.upsertFeed(feedURL: feedA, feed: feed("A", ["a1", "a2"]))
            try await library.db.settleListsAfterFollow(feedURL: feedA, carrying: .keptEpisodes)
        }
        // a1 is what is kept of A (held by Hand); each list limited to shows that took A
        // holds it now by hand, after what it held, and a pick is spent.
        let addA1: Set<String> = ["mem.A/a1=\"in\""]
        XCTAssertEqual(lines["Limited"].map { $0.filter { !$0.hasPrefix("ord.") } }, Set(["live=true", "ushow.A=false"]).union(addA1))
        XCTAssertEqual(lines["TakesAll"].map { $0.filter { !$0.hasPrefix("ord.") } }, Set(["live=true"]).union(addA1),
                       "every unfollowed show stays every one")
        XCTAssertEqual(lines["Picked"].map { $0.filter { !$0.hasPrefix("ord.") } }, Set(["live=true", "ushow.A=false"]).union(addA1))
        XCTAssertNil(lines["Hand"], "its held episode becomes its library member as it was")
        XCTAssertEqual(lines["Everything"], ["live=true", "ushow.A=false"], "a list of every show has A anyway")
        for title in ["Limited", "TakesAll", "Picked"] {
            XCTAssertEqual(lines[title]?.filter { $0.hasPrefix("ord.A/a1=") }.count, 1, "\(title) places a1")
        }
        let sub = try XCTUnwrap(stamps["show A"]?.first)
        for title in ["Limited", "TakesAll", "Picked", "Everything"] {
            XCTAssertEqual(stamps[title]?.count, 1)
            XCTAssertLessThan(sub, try XCTUnwrap(stamps[title]?.first), title)
        }
    }

    func testFollowingForTheWholeShowAddsItToEachListLimitedToShowsThatTookIt() async throws {
        let library = try await unfollowed()
        let (lines, _) = try await written(library) {
            _ = try await library.db.upsertFeed(feedURL: feedA, feed: feed("A", ["a1", "a2"]))
            try await library.db.settleListsAfterFollow(feedURL: feedA, carrying: .wholeShow)
        }
        // The chosen shows are one choice: the limit and every show it holds, stamped whole.
        XCTAssertEqual(lines["Limited"], ["live=true", "has_show_scope=1", "show.A=true", "show.B=true", "ushow.A=false"])
        XCTAssertEqual(lines["TakesAll"], ["live=true", "has_show_scope=1", "show.A=true"])
        XCTAssertEqual(lines["Picked"], ["live=true", "has_show_scope=1", "show.A=true", "ushow.A=false"])
        XCTAssertNil(lines["Hand"])
        XCTAssertEqual(lines["Everything"], ["live=true", "ushow.A=false"])
    }

    func testFollowingAFollowWritesNoPick() async throws {
        let library = try await unfollowed()
        let (lines, _) = try await written(library) {
            _ = try await library.db.upsertFeed(feedURL: feedA, feed: feed("A", ["a1", "a2"]))
            try await library.db.settleListsAfterFollow(feedURL: feedA, carryingPick: false)
        }
        XCTAssertEqual(Set(lines.keys), ["show A"], "only the follow itself")
    }

    /// An episode taken out of a list by hand stays out when what was kept of its show comes
    /// back by a follow: the list's field keeps `out` while the show is away, though no
    /// table row can show it.
    func testAnEpisodeTakenOutOfAListStaysOutWhenItsShowComesBack() async throws {
        let library = try await library()
        let limited = try await library.db.syncListID(syncID: XCTUnwrap(library.lists["Limited"]))
        let a1 = try await library.db.episodeID(feedURL: feedA, episodeGUID: "a1")
        try await library.db.removeEpisodeFromList(listID: XCTUnwrap(limited), episodeID: XCTUnwrap(a1))
        try await library.db.deleteShow(showID: library.showA)
        let (lines, _) = try await written(library) {
            _ = try await library.db.upsertFeed(feedURL: feedA, feed: feed("A", ["a1", "a2"]))
            try await library.db.settleListsAfterFollow(feedURL: feedA, carrying: .keptEpisodes)
        }
        XCTAssertEqual(lines["Limited"], ["live=true", "ushow.A=false"])
        let element = PodcastDatabase.syncListElement(feedKey: keyA, guid: "a1")
        let field = try await library.db.syncField(.list(syncID: XCTUnwrap(library.lists["Limited"])), "mem." + element)
        XCTAssertEqual(field?.value, .string("out"))
        let mismatches = try await library.db.syncListProjectionMismatches()
        XCTAssertEqual(mismatches, [])
    }

    /// A follow asks only about a list whose answer changes something: one that had the show
    /// among its own when it was unfollowed gets the whole show back either way, and is not
    /// named; one that picked the show by hand is.
    func testAFollowAsksNothingOfAListThatHadTheShowBeforeItWasUnfollowed() async throws {
        let library = try await library()
        try await library.db.deleteShow(showID: library.showA)
        let fromUnfollow = try await library.db.listsTakingUnfollowedShow(feedURL: feedA)
        XCTAssertEqual(fromUnfollow, [], "every list taking A had it among its shows")

        let byHand = try await library.db.saveEpisodeList(title: "ByHand", showID: nil, selectedShowIDs: [library.showB], sort: .newestFirst,
                                                          filter: .all, downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil)
        try await library.db.updateEpisodeListUnfollowedShows(id: byHand, keys: [keyA])
        let asked = try await library.db.listsTakingUnfollowedShow(feedURL: feedA)
        XCTAssertEqual(asked, ["ByHand"])
    }
}
