// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SQLite3
import XCTest
@testable import DeepCutKit

/// A restore from Recently Deleted brings back only what is still gone: it never writes over
/// anything written since the delete, here or on another device, and never touches a place or
/// a finish. A restored list takes back its row id and a free place; a restored show its
/// settings on this device. An entry whose thing came back another way is let go.
final class RecentlyDeletedRestoreTests: SyncTestHarness {
    private func position(_ device: Device, _ guid: String) async throws -> Double {
        let id = try await episodeID(device, guid)
        let episode = try await device.repository.loadEpisode(episodeID: id)
        return try XCTUnwrap(episode).state.positionSeconds
    }

    private func notes(_ device: Device, _ guid: String) async throws -> [String] {
        let id = try await episodeID(device, guid)
        return try await device.repository.episodeBookmarks(episodeID: id).map(\.note)
    }

    // MARK: Nothing written since is written over

    /// A deletes a bookmark; B, not yet told, edits its note, which brings it back by the later
    /// stamp. A's restore of its entry (taken by its id, as the page would no longer offer it)
    /// leaves B's note.
    func testRestoringADeletedBookmarkKeepsANoteEditedSinceElsewhere() async throws {
        let a = try await device("a"), b = try await device("b")
        try await follow(a, "s")
        let saved = try await a.repository.saveEpisodeBookmark(episodeID: try await episodeID(a, "s-1"), at: 100, note: "old")
        await settle([a, b])

        try await a.repository.removeEpisodeBookmark(saved.bookmark)
        let entry = try await a.database.syncRows("SELECT id FROM recently_deleted_bookmarks;") { sqlite3_column_int64($0, 0) }
        // B's edit is later than A's delete: in the same millisecond the two stamps tie and
        // the device ids decide, which is no test of "later".
        try await Task.sleep(for: .milliseconds(5))
        let found1 = try await b.repository.episodeBookmarks(episodeID: try await episodeID(b, "s-1")).first
        let onB = try XCTUnwrap(found1)
        let landed = try await b.repository.updateEpisodeBookmark(
            EpisodeBookmark(id: onB.id, episodeID: onB.episodeID, time: onB.time, note: "new from B", end: onB.end))
        XCTAssertTrue(landed)
        await settle([a, b])
        let merged = try await notes(a, "s-1")
        XCTAssertEqual(merged, ["new from B"], "the later edit stands over the earlier delete")

        try await a.repository.restoreRecentlyDeletedBookmark(id: try XCTUnwrap(entry.first))
        await settle([a, b])
        let afterA = try await notes(a, "s-1"), afterB = try await notes(b, "s-1")
        XCTAssertEqual(afterA, ["new from B"], "the restore wrote its old note over a later edit")
        XCTAssertEqual(afterB, ["new from B"])
    }

    /// The same through an unfollow's entry.
    func testRestoringAnUnfollowKeepsABookmarkNoteEditedSinceElsewhere() async throws {
        let a = try await device("a"), b = try await device("b")
        let showIDs = try await follow(a, "s")
        _ = try await a.repository.saveEpisodeBookmark(episodeID: try await episodeID(a, "s-1"), at: 100, note: "old")
        await settle([a, b])

        try await a.repository.deleteShow(showID: showIDs[0], removing: .everything)
        let found2 = try await b.repository.episodeBookmarks(episodeID: try await episodeID(b, "s-1")).first
        let was = try XCTUnwrap(found2)
        _ = try await b.repository.updateEpisodeBookmark(
            EpisodeBookmark(id: was.id, episodeID: was.episodeID, time: was.time, note: "new from B", end: was.end))
        await settle([a, b])

        let entry = try await a.repository.recentlyDeletedShows()
        try await a.repository.restoreRecentlyDeleted(id: try XCTUnwrap(entry.first?.id))
        await settle([a, b])
        let afterA = try await notes(a, "s-1"), afterB = try await notes(b, "s-1")
        XCTAssertEqual(afterA, ["new from B"], "the restore wrote its old note over a later edit")
        XCTAssertEqual(afterB, ["new from B"])
    }

    /// A save taken off since the unfollow, here, stays off when the unfollow is restored.
    func testRestoringAnUnfollowLeavesASaveTakenOffSince() async throws {
        let a = try await device("a")
        var showIDs = try await follow(a, "s")
        try await a.repository.setEpisodeSaved(episodeID: try await episodeID(a, "s-1"), isSaved: true)
        try await a.repository.setEpisodeSaved(episodeID: try await episodeID(a, "s-2"), isSaved: true)
        try await a.repository.deleteShow(showID: showIDs[0], removing: .everything)
        showIDs = try await follow(a, "s")
        // Saved again and taken off again: written since.
        try await a.repository.setEpisodeSaved(episodeID: try await episodeID(a, "s-2"), isSaved: true)
        try await a.repository.setEpisodeSaved(episodeID: try await episodeID(a, "s-2"), isSaved: false)

        let entry = try await a.repository.recentlyDeletedShows()
        try await a.repository.restoreRecentlyDeleted(id: try XCTUnwrap(entry.first?.id))
        let now = try await saved(a)
        XCTAssertEqual(now, ["s-1"], "the save taken off since stays off; the other comes back")
    }

    /// One device. Unfollow (entry: saved, at 100 s). Follow again, listen on to 900 s,
    /// unfollow again. Restore the first entry, then follow: the reader is at 900 s.
    func testRestoringAnOldEntryDoesNotTakeListeningBack() async throws {
        let a = try await device("a")
        var showIDs = try await follow(a, "s")
        var id = try await episodeID(a, "s-1")
        try await a.database.updateEpisodeProgress(episodeID: id, positionSeconds: 100, duration: 1800)
        try await a.repository.setEpisodeSaved(episodeID: id, isSaved: true)
        try await a.repository.deleteShow(showID: showIDs[0], removing: .everything)

        showIDs = try await follow(a, "s")
        id = try await episodeID(a, "s-1")
        let back = try await position(a, "s-1")
        XCTAssertEqual(back, 100, "following again brings the place back")
        try await a.database.updateEpisodeProgress(episodeID: id, positionSeconds: 900, duration: 1800)
        try await a.repository.deleteShow(showID: showIDs[0], removing: .everything)

        let entries = try await a.repository.recentlyDeletedShows()
        XCTAssertEqual(entries.map(\.saved), [0, 1], "the second unfollow had nothing marked, and is listed too")
        try await a.repository.restoreRecentlyDeleted(id: try XCTUnwrap(entries.last?.id))
        let unfollowed = try await position(a, "s-1")
        XCTAssertEqual(unfollowed, 0, "a restore writes no place: while unfollowed it reads as never started")
        _ = try await follow(a, "s")
        let now = try await position(a, "s-1")
        XCTAssertEqual(now, 900, "the restore put the reader back at the first unfollow's place")
    }

    /// Two devices. B listens on to 600 s while A unfollows with an entry from 100 s. A
    /// restores, then follows again.
    func testRestoringDoesNotTakeBackListeningDoneElsewhere() async throws {
        let a = try await device("a"), b = try await device("b")
        let showIDs = try await follow(a, "s")
        let id = try await episodeID(a, "s-1")
        try await a.database.updateEpisodeProgress(episodeID: id, positionSeconds: 100, duration: 1800)
        try await a.repository.setEpisodeSaved(episodeID: id, isSaved: true)
        await settle([a, b])

        try await b.database.updateEpisodeProgress(episodeID: try await episodeID(b, "s-1"), positionSeconds: 600, duration: 1800)
        try await a.repository.deleteShow(showID: showIDs[0], removing: .everything)
        await settle([a, b])
        let entries = try await a.repository.recentlyDeletedShows()
        try await a.repository.restoreRecentlyDeleted(id: try XCTUnwrap(entries.first?.id))
        _ = try await follow(a, "s")
        await settle([a, b])
        let onA = try await position(a, "s-1"), onB = try await position(b, "s-1")
        XCTAssertEqual(onA, 600, "B's later listening was written over by the restore's older place")
        XCTAssertEqual(onB, 600)
    }

    // MARK: Lists

    /// A hand-ordered list's episodes of a show, taken by an unfollow and put back by Restore,
    /// come back in the order the reader had them.
    func testRestoredListEntriesKeepTheReadersOrder() async throws {
        let a = try await device("a")
        let showIDs = try await follow(a, "s", "t")
        let madeID = try await a.repository.saveEpisodeList(
            title: "Order", showID: nil, selectedShowIDs: [], sort: .asAdded, filter: .all,
            downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil)
        var ids: [Int64] = []
        for guid in ["s-0", "t-0", "s-1", "s-2"] { ids.append(try await episodeID(a, guid)) }
        try await a.repository.addEpisodesToList(listID: madeID, episodeIDs: ids)
        try await a.repository.deleteShow(showID: showIDs[0], removing: .everything)
        let entries = try await a.repository.recentlyDeletedShows()
        try await a.repository.restoreRecentlyDeleted(id: try XCTUnwrap(entries.first?.id))
        let after = try await members(a, "Order").included
        XCTAssertEqual(after.filter { $0.hasPrefix("s-") }, ["s-0", "s-1", "s-2"],
                       "the restored episodes stand newest first, not as the reader had them")
    }

    /// A list deleted, its group removed and its place taken while it was gone: restored, it
    /// has its row id back, stands in no group, and takes a place no other name has.
    func testARestoredListTakesBackItsRowIDAndAFreePlaceAndLeavesARemovedGroup() async throws {
        let a = try await device("a")
        let madeID = try await newList(a, "Grouped")
        let group = try await a.repository.createListGroup(name: "News", order: 100)
        try await a.repository.setListGroup(listID: madeID, groupID: group.id)
        let found3 = try await a.repository.loadEpisodeLists().first { $0.id == madeID }?.displayOrder
        let place = try XCTUnwrap(found3)

        try await a.repository.deleteEpisodeList(id: madeID)
        try await a.repository.removeListGroup(id: group.id)
        let other = try await newList(a, "Newcomer")
        try await a.repository.applyRootOrder(listOrders: [other: place], groupOrders: [:])

        let entry = try await a.repository.recentlyDeletedLists()
        let back = try await a.repository.restoreRecentlyDeletedList(id: try XCTUnwrap(entry.first?.id))
        XCTAssertEqual(back, madeID, "a restored list came back under a new row id")
        let lists = try await a.repository.loadEpisodeLists()
        let restored = try XCTUnwrap(lists.first { $0.id == madeID })
        XCTAssertEqual(restored.groupID ?? "", "", "the restored list kept the removed group's id")
        let newcomer = try XCTUnwrap(lists.first { $0.id == other })
        XCTAssertNotEqual(restored.displayOrder, newcomer.displayOrder, "the restored list came back at a place another list holds")
        let syncID = try await a.database.syncRows("SELECT sync_id FROM episode_lists WHERE id = ?;", [.int(madeID)]) { Self.text($0, 0) }
        let stored = try await a.database.syncField(.list(syncID: try XCTUnwrap(syncID.first)), "list_group")
        XCTAssertEqual(stored?.value.stringValue, "", "written to the list's field, so it travels")
    }

    // MARK: Entries let go

    /// A list or a bookmark that came back another way leaves Recently Deleted, and one deleted
    /// twice has one entry.
    func testAnEntryWhoseThingCameBackAnotherWayIsLetGo() async throws {
        let a = try await device("a"), b = try await device("b")
        try await follow(a, "s")
        let madeID = try await newList(a, "Keepers")
        let saved = try await a.repository.saveEpisodeBookmark(episodeID: try await episodeID(a, "s-1"), at: 30, note: "first")
        await settle([a, b])

        try await a.repository.deleteEpisodeList(id: madeID)
        try await a.repository.removeEpisodeBookmark(saved.bookmark)
        // B, not yet told, edits both: each comes back by the later stamp.
        let found4 = try await listID(b, "Keepers")
        let bList = try XCTUnwrap(found4)
        try await b.repository.addEpisodesToList(listID: bList, episodeIDs: [try await episodeID(b, "s-2")])
        let found5 = try await b.repository.episodeBookmarks(episodeID: try await episodeID(b, "s-1")).first
        let onB = try XCTUnwrap(found5)
        _ = try await b.repository.updateEpisodeBookmark(
            EpisodeBookmark(id: onB.id, episodeID: onB.episodeID, time: onB.time, note: "edited", end: onB.end))
        await settle([a, b])
        let lists = try await a.repository.recentlyDeletedLists()
        let bookmarks = try await a.repository.recentlyDeletedBookmarks()
        XCTAssertEqual(lists, [], "a list brought back by an edit elsewhere is still offered")
        XCTAssertEqual(bookmarks, [], "a bookmark brought back by an edit elsewhere is still offered")

        // Deleted twice: one entry each.
        let found6 = try await listID(a, "Keepers")
        let again = try XCTUnwrap(found6)
        try await a.repository.deleteEpisodeList(id: again)
        let found7 = try await a.repository.recentlyDeletedLists().first?.id
        let undone = try await a.repository.restoreRecentlyDeletedList(id: try XCTUnwrap(found7))
        try await a.repository.deleteEpisodeList(id: try XCTUnwrap(undone))
        let twice = try await a.repository.recentlyDeletedLists()
        XCTAssertEqual(twice.map(\.title), ["Keepers"], "a list deleted twice has two entries")
    }

    /// An entry past its 30 days isn't offered, though the launch's purge hasn't run.
    func testAnEntryPastThirtyDaysIsNotOffered() async throws {
        let a = try await device("a")
        let showIDs = try await follow(a, "s")
        try await a.repository.setEpisodeSaved(episodeID: try await episodeID(a, "s-1"), isSaved: true)
        try await a.repository.deleteShow(showID: showIDs[0], removing: .everything)
        let madeID = try await newList(a, "Short lived")
        try await a.repository.deleteEpisodeList(id: madeID)
        let later = Date().addingTimeInterval(31 * 86_400)
        let shows = try await a.database.recentlyDeletedShows(now: later)
        let lists = try await a.database.recentlyDeletedLists(now: later)
        XCTAssertEqual(shows, [])
        XCTAssertEqual(lists, [])
        let today = try await a.database.recentlyDeletedShows()
        XCTAssertEqual(today.count, 1)
    }

    // MARK: A show's settings on this device

    /// Restored while unfollowed, the show's notices and rule wait for it to be followed
    /// again; restored while followed, they are set at once.
    func testRestoringAShowBringsBackItsNoticesAndItsRule() async throws {
        for followFirst in [false, true] {
            let a = try await device("a\(followFirst)")
            var showIDs = try await follow(a, "s")
            try await a.database.setNotifiesOfNewEpisodes(true, showID: showIDs[0])
            try await a.database.setAutoDownloadAmount(3, for: .show(showIDs[0]))
            try await a.repository.setEpisodeSaved(episodeID: try await episodeID(a, "s-1"), isSaved: true)
            try await a.repository.deleteShow(showID: showIDs[0], removing: .everything)
            let gone = try await a.database.autoDownloadRules()
            XCTAssertEqual(gone.count, 0, "the unfollow takes the show's rule")

            let entry = try await a.repository.recentlyDeletedShows()
            if followFirst {
                showIDs = try await follow(a, "s")
                // A kept row keeps its notices through the unfollow: off, to see the restore set them.
                try await a.database.setNotifiesOfNewEpisodes(false, showID: showIDs[0])
            }
            try await a.repository.restoreRecentlyDeleted(id: try XCTUnwrap(entry.first?.id))
            if !followFirst {
                let waiting = try await a.database.autoDownloadRules()
                XCTAssertEqual(waiting.count, 0, "an unfollowed show is given no rule")
                showIDs = try await follow(a, "s")
            }
            let rules = try await a.database.autoDownloadRules()
            XCTAssertEqual(rules.map(\.amount), [3], "the rule didn't come back (followed first: \(followFirst))")
            let notifies = try await a.database.notifiesOfNewEpisodes(showID: showIDs[0])
            XCTAssertTrue(notifies, "the notices didn't come back (followed first: \(followFirst))")
        }
    }
}
