// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

@testable import DeepCutKit
import XCTest

final class ListAddTests: XCTestCase {
    /// Adding what a list already holds adds nothing, and says so. The same
    /// three directory episodes added twice gave "Added 3" both times.
    func testAddingWhatAListHoldsCountsNothing() async throws {
        let database = try PodcastDatabase(preview: ())
        _ = try await database.upsertFeed(
            feedURL: "https://example.com/a.xml",
            feed: ParsedFeed(title: "A", author: nil, summary: nil, artworkURL: nil, episodes: (1 ... 3).map {
                ParsedEpisode(
                    guid: "a\($0)", title: "a\($0)", description: "", audioURL: "https://example.com/a\($0).mp3",
                    publishedAt: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + $0 * 86_400)),
                    duration: 600, artworkURL: nil
                )
            })
        )
        let repository = PodcastRepository(database: database)
        let ids = try await database.loadEpisodes(EpisodeQuerySpec()).map(\.id)
        let listID = try await repository.saveEpisodeList(
            title: "Picked", showID: nil, selectedShowIDs: [], sort: .asAdded,
            filter: .all, downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil
        )

        var added = try await repository.addEpisodesToList(listID: listID, episodeIDs: Array(ids.prefix(2)))
        XCTAssertEqual(added, 2)
        added = try await repository.addEpisodesToList(listID: listID, episodeIDs: ids)
        XCTAssertEqual(added, 1, "Only the one it didn't hold")
        added = try await repository.addEpisodesToList(listID: listID, episodeIDs: ids)
        XCTAssertEqual(added, 0)

        // One taken out by hand and added again is added.
        try await repository.removeEpisodeFromList(listID: listID, episodeID: ids[0])
        added = try await repository.addEpisodesToList(listID: listID, episodeIDs: [ids[0]])
        XCTAssertEqual(added, 1)

        // An episode of a show that isn't followed, kept with the list.
        let outside = EphemeralPreviewEpisode.make(
            feedURL: "https://example.com/b.xml", guid: "b1", title: "b1", showTitle: "B",
            episodeDescription: "", audioURL: "https://example.com/b1.mp3",
            publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 600,
            episodeArtworkURL: nil, showArtworkURL: nil, resumePosition: 0
        )
        var isNew = try await repository.addHeldEpisode(outside, toListID: listID, shown: false)
        XCTAssertTrue(isNew)
        isNew = try await repository.addHeldEpisode(outside, toListID: listID, shown: false)
        XCTAssertFalse(isNew, "Already held")
    }

    /// Remove from This List on several picked together: the library's and a held one go in
    /// one write, and putting them back brings each back as it was, shown anyway where it was.
    func testSeveralAreTakenOutOfAListAndPutBackTogether() async throws {
        let database = try PodcastDatabase(preview: ())
        _ = try await database.upsertFeed(
            feedURL: "https://example.com/a.xml",
            feed: ParsedFeed(title: "A", author: nil, summary: nil, artworkURL: nil, episodes: (1 ... 3).map {
                ParsedEpisode(
                    guid: "a\($0)", title: "a\($0)", description: "", audioURL: "https://example.com/a\($0).mp3",
                    publishedAt: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + $0 * 86_400)),
                    duration: 600, artworkURL: nil
                )
            })
        )
        let repository = PodcastRepository(database: database)
        let ids = try await database.loadEpisodes(EpisodeQuerySpec()).map(\.id)
        let listID = try await repository.saveEpisodeList(
            title: "Picked", showID: nil, selectedShowIDs: [], sort: .asAdded,
            filter: .all, downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil
        )
        try await repository.addEpisodesToList(listID: listID, episodeIDs: [ids[0]])
        try await repository.addEpisodesToList(listID: listID, episodeIDs: [ids[1]], showingAnyway: [ids[1]])
        try await repository.addEpisodesToList(listID: listID, episodeIDs: [ids[2]])
        let outside = EphemeralPreviewEpisode.make(
            feedURL: "https://example.com/b.xml", guid: "b1", title: "b1", showTitle: "B",
            episodeDescription: "", audioURL: "https://example.com/b1.mp3",
            publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 600,
            episodeArtworkURL: nil, showArtworkURL: nil, resumePosition: 0
        )
        _ = try await repository.addHeldEpisode(outside, toListID: listID, shown: true)
        let heldRows = try await database.unfollowedMembersForTesting(listID: listID)
        let heldEpisode = try XCTUnwrap(heldRows.first?.episode)

        try await repository.removeFromList(listID: listID, episodeIDs: [ids[0], ids[1]], held: [heldEpisode])

        var members = try await database.orderedListMemberIDs(listID: listID)
        XCTAssertEqual(Set(members.included), [ids[2]], "Only the one not picked is left")
        XCTAssertEqual(Set(members.excluded), [ids[0], ids[1]])
        var held = try await database.unfollowedMembersForTesting(listID: listID)
        XCTAssertTrue(held.isEmpty, "The held one is gone from the list")

        try await repository.putBackInList(
            listID: listID, episodeIDs: [ids[0], ids[1]], showingAnyway: [ids[1]],
            held: [(episode: heldEpisode, shown: true)]
        )

        members = try await database.orderedListMemberIDs(listID: listID)
        XCTAssertEqual(Set(members.included), Set(ids + [heldEpisode.id]), "the held one is a member like the rest")
        XCTAssertTrue(members.excluded.isEmpty)
        let lists = try await repository.loadEpisodeLists()
        let list = try XCTUnwrap(lists.first { $0.id == listID })
        XCTAssertEqual(list.queryMembership.shown, [ids[1], heldEpisode.id], "Shown anyway as each was")
        held = try await database.unfollowedMembersForTesting(listID: listID)
        XCTAssertEqual(held.map(\.episode.guid), ["b1"])
        XCTAssertEqual(held.first?.isShown, true)
    }

    /// A held episode keeps its place when the show is written another way (scheme, case,
    /// trailing dot): the feed's identity joins them, not its spelling.
    func testAHeldEpisodeKeepsItsPlaceUnderAnotherSpellingOfItsFeed() async throws {
        let database = try PodcastDatabase(preview: ())
        let listID = try await database.saveEpisodeList(
            title: "Held", showID: nil, sort: .asAdded, filter: .all, downloadedOnly: false,
            showHidden: false, searchText: "", randomSeed: nil
        )
        func episode(feedURL: String) -> PodcastEpisode {
            EphemeralPreviewEpisode.make(
                feedURL: feedURL, guid: "g1", title: "One", showTitle: "Show", episodeDescription: "",
                audioURL: "https://example.com/g1.mp3", publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
                duration: 600, episodeArtworkURL: nil, showArtworkURL: nil, resumePosition: 0
            )
        }
        let held = episode(feedURL: "https://Example.com/feed.xml")
        _ = try await database.addHeldEpisode(held, feedURL: "https://Example.com/feed.xml", toList: listID, shown: false)
        let heard = episode(feedURL: "http://example.com./feed.xml")
        try await database.saveAuditionPlaceForTesting(feedURL: "http://example.com./feed.xml", episode: heard, position: 120)

        let rows = try await database.unfollowedMembersForTesting(listID: listID)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.episode.state.positionSeconds, 120)
    }
}
