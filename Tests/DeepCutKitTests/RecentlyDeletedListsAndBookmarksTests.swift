// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// A list or a bookmark the reader deletes goes to Recently Deleted for 30 days, and comes back
/// whole from there, on every device.
final class RecentlyDeletedListsAndBookmarksTests: SyncTestHarness {
    func testADeletedListComesBackWholeOnEveryDevice() async throws {
        let a = try await device("a")
        let b = try await device("b")
        try await follow(a, "s")
        let listID = try await a.repository.saveEpisodeList(
            title: "Guest spots", showID: nil, selectedShowIDs: [], sort: .asAdded, filter: .all,
            downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil
        )
        try await a.repository.addEpisodesToList(
            listID: listID, episodeIDs: [try await episodeID(a, "s-2"), try await episodeID(a, "s-0")]
        )
        await sync(a, b)
        await sync(a, b)

        try await a.repository.deleteEpisodeList(id: listID)
        let kept = try await a.repository.recentlyDeletedLists()
        XCTAssertEqual(kept.map(\.title), ["Guest spots"])
        XCTAssertEqual(kept.first?.handAdded, 2)
        await sync(a, b)
        var onB = try await b.repository.loadEpisodeLists().map(\.title)
        XCTAssertFalse(onB.contains("Guest spots"), "the delete travels")

        let restored = try await a.repository.restoreRecentlyDeletedList(id: try XCTUnwrap(kept.first?.id))
        XCTAssertNotNil(restored)
        let left = try await a.repository.recentlyDeletedLists()
        XCTAssertEqual(left, [])
        let members = try await self.members(a, "Guest spots").included
        XCTAssertEqual(members, ["s-2", "s-0"], "its episodes, in the reader's order")
        await sync(a, b)
        onB = try await b.repository.loadEpisodeLists().map(\.title)
        XCTAssertTrue(onB.contains("Guest spots"), "the restore travels")
        let membersOnB = try await self.members(b, "Guest spots").included
        XCTAssertEqual(membersOnB, ["s-2", "s-0"])
    }

    func testADeletedBookmarkComesBackWithItsIdAndNote() async throws {
        let a = try await device("a")
        try await follow(a, "s")
        let episode = try await episodeID(a, "s-1")
        let saved = try await a.repository.saveEpisodeBookmark(episodeID: episode, at: 750, note: "Kicker quote")

        try await a.repository.removeEpisodeBookmark(saved.bookmark)
        let kept = try await a.repository.recentlyDeletedBookmarks()
        XCTAssertEqual(kept.map(\.note), ["Kicker quote"])
        XCTAssertEqual(kept.first?.time, 750)
        var bookmarks = try await a.repository.episodeBookmarks(episodeID: episode)
        XCTAssertEqual(bookmarks, [])

        let back = try await a.repository.restoreRecentlyDeletedBookmark(id: try XCTUnwrap(kept.first?.id))
        XCTAssertEqual(back, episode)
        bookmarks = try await a.repository.episodeBookmarks(episodeID: episode)
        XCTAssertEqual(bookmarks.map(\.id), [saved.bookmark.id])
        XCTAssertEqual(bookmarks.map(\.note), ["Kicker quote"])
        let left = try await a.repository.recentlyDeletedBookmarks()
        XCTAssertEqual(left, [])
    }

    /// A bookmark's own Undo takes it out of Recently Deleted; a bookmark just saved and taken back by
    /// its save's Undo never goes there.
    func testUndoLeavesNothingInRecentlyDeleted() async throws {
        let a = try await device("a")
        try await follow(a, "s")
        let episode = try await episodeID(a, "s-1")
        let saved = try await a.repository.saveEpisodeBookmark(episodeID: episode, at: 30)
        try await a.repository.removeEpisodeBookmark(saved.bookmark)
        try await a.repository.restoreEpisodeBookmark(saved.bookmark)
        var kept = try await a.repository.recentlyDeletedBookmarks()
        XCTAssertEqual(kept, [])

        let another = try await a.repository.saveEpisodeBookmark(episodeID: episode, at: 90)
        try await a.repository.removeEpisodeBookmark(another.bookmark, keeping: false)
        kept = try await a.repository.recentlyDeletedBookmarks()
        XCTAssertEqual(kept, [])
    }

    func testDeletedListsAndBookmarksAreKeptThirtyDays() async throws {
        let a = try await device("a")
        try await follow(a, "s")
        let listID = try await a.repository.saveEpisodeList(
            title: "Short lived", showID: nil, selectedShowIDs: [], sort: .newestFirst, filter: .all,
            downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil
        )
        try await a.repository.deleteEpisodeList(id: listID)
        let saved = try await a.repository.saveEpisodeBookmark(episodeID: try await episodeID(a, "s-1"), at: 30)
        try await a.repository.removeEpisodeBookmark(saved.bookmark)

        try await a.database.purgeRecentlyDeleted(now: Date().addingTimeInterval(29 * 86_400))
        var lists = try await a.repository.recentlyDeletedLists()
        var bookmarks = try await a.repository.recentlyDeletedBookmarks()
        XCTAssertEqual(lists.count, 1)
        XCTAssertEqual(bookmarks.count, 1)
        XCTAssertEqual(lists.first?.daysLeft(now: Date().addingTimeInterval(29 * 86_400)), 1)

        try await a.database.purgeRecentlyDeleted(now: Date().addingTimeInterval(31 * 86_400))
        lists = try await a.repository.recentlyDeletedLists()
        bookmarks = try await a.repository.recentlyDeletedBookmarks()
        XCTAssertEqual(lists, [])
        XCTAssertEqual(bookmarks, [])
    }
}
