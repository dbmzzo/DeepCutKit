// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SQLite3
import XCTest
@testable import DeepCutKit

/// Groups on the root: two fields of the prefs record each, a list's group a field of its
/// own, the read rule that a removed group leaves its lists in none, and when a hand-made list
/// was last added to, read from its members' stamps.
final class ListGroupTests: SyncTestHarness {
    private func group(_ device: Device, _ listID: Int64) async throws -> String? {
        let groups = try await device.database.listGroups()
        let list = try await device.repository.loadEpisodeLists().first { $0.id == listID }
        return ListGroup.resolve(list?.groupID, in: groups)
    }

    func testAGroupAndAListInItTravel() async throws {
        let a = try await device("a")
        let b = try await device("b")
        let listA = try await newList(a, "Now")
        await sync(a, b)
        let made = try await a.database.createListGroup(name: "Work", order: 2)
        try await a.database.setListGroup(listID: listA, groupID: made.id)
        await settle([a, b])

        let groupsB = try await b.database.listGroups()
        XCTAssertEqual(groupsB.map(\.name), ["Work"])
        XCTAssertEqual(groupsB.first?.order, 2)
        let foundB = try await listID(b, "Now")
        let listB = try XCTUnwrap(foundB)
        let inB = try await group(b, listB)
        XCTAssertEqual(inB, made.id)
        let mismatches = try await b.database.syncPrefsProjectionMismatches()
        XCTAssertEqual(mismatches, [])
    }

    /// Ungroup writes nothing to the lists; the read rule leaves them in none, on the device
    /// that removed it and on another.
    func testARemovedGroupLeavesItsListsInNone() async throws {
        let a = try await device("a")
        let b = try await device("b")
        let listA = try await newList(a, "Now")
        let made = try await a.database.createListGroup(name: "Work", order: 0)
        try await a.database.setListGroup(listID: listA, groupID: made.id)
        await settle([a, b])
        try await a.database.removeListGroup(id: made.id)
        let stored = try await a.database.syncRows("SELECT list_group FROM episode_lists WHERE id = ?;", [.int(listA)]) { Self.text($0, 0) }
        XCTAssertEqual(stored, [made.id], "Ungroup wrote to its list")
        let inA = try await group(a, listA)
        XCTAssertNil(inA)
        await settle([a, b])
        let groupsB = try await b.database.listGroups()
        XCTAssertTrue(groupsB.isEmpty)
        let foundB = try await listID(b, "Now")
        let listB = try XCTUnwrap(foundB)
        let inB = try await group(b, listB)
        XCTAssertNil(inB)
    }

    /// A rename never brings back a group removed (here; another device's rename can).
    func testARenameDoesNotBringBackARemovedGroup() async throws {
        let a = try await device("a")
        let made = try await a.database.createListGroup(name: "Work", order: 0)
        try await a.database.removeListGroup(id: made.id)
        try await a.database.renameListGroup(id: made.id, name: "Again")
        let groups = try await a.database.listGroups()
        XCTAssertTrue(groups.isEmpty)
    }

    /// A list can't be put in a group that isn't there.
    func testAListIsPutOnlyInAGroupThatIsThere() async throws {
        let a = try await device("a")
        let list = try await newList(a, "Now")
        try await a.database.setListGroup(listID: list, groupID: "nowhere")
        let stored = try await a.database.syncRows("SELECT COALESCE(list_group, '') FROM episode_lists WHERE id = ?;", [.int(list)]) { Self.text($0, 0) }
        XCTAssertEqual(stored, [""])
    }

    /// One numbering for the lists and the groups, written as one order.
    func testTheRootsOrderIsWrittenForListsAndGroups() async throws {
        let a = try await device("a")
        let first = try await newList(a, "First")
        let second = try await newList(a, "Second")
        let made = try await a.database.createListGroup(name: "Work", order: 9)
        try await a.database.applyRootOrder(listOrders: [first: 2, second: 0], groupOrders: [made.id: 1], listGroups: [first: made.id])
        let lists = try await a.repository.loadEpisodeLists()
        XCTAssertEqual(lists.first { $0.id == first }?.displayOrder, 2)
        XCTAssertEqual(lists.first { $0.id == second }?.displayOrder, 0)
        XCTAssertEqual(lists.first { $0.id == first }?.groupID, made.id)
        let groups = try await a.database.listGroups()
        XCTAssertEqual(groups.first?.order, 1)
    }

    /// A backup carries the groups (as the library's preferences) and each list's group.
    func testABackupCarriesGroups() async throws {
        let a = try await device("a")
        let list = try await newList(a, "Now")
        let made = try await a.database.createListGroup(name: "Work", order: 0)
        try await a.database.setListGroup(listID: list, groupID: made.id)
        let backup = try await a.repository.exportLibraryListsJSON()

        let b = try await device("b")
        _ = try await b.repository.importLibraryLists(fromJSONData: backup)
        let groups = try await b.database.listGroups()
        XCTAssertEqual(groups.map(\.name), ["Work"])
        let foundB = try await listID(b, "Now")
        let listB = try XCTUnwrap(foundB)
        let inB = try await group(b, listB)
        XCTAssertEqual(inB, made.id)
    }

    /// J5: a hand-made list says when it was last added to, by its members' stamps.
    func testAHandMadeListSaysWhenItWasLastAddedTo() async throws {
        let a = try await device("a")
        _ = try await follow(a, "s")
        let list = try await newList(a, "Mine")
        let none = try await a.database.listsLastAdded()
        XCTAssertNil(none[list])
        // Ahead of now: the clock never goes back.
        let later = Int64(Date().timeIntervalSince1970 * 1000) + 10 * 86_400_000
        try await a.database.setSyncFieldNowForTesting(later)
        try await a.repository.addEpisodesToList(listID: list, episodeIDs: [try await episodeID(a, "s-0")])
        try await a.database.setSyncFieldNowForTesting(later + 86_400_000)
        try await a.repository.addEpisodesToList(listID: list, episodeIDs: [try await episodeID(a, "s-1")])
        let dates = try await a.database.listsLastAdded()
        XCTAssertEqual(try XCTUnwrap(dates[list]).timeIntervalSince1970, Double(later + 86_400_000) / 1000, accuracy: 1)
    }
}

/// A starting list joins a group as any list does.
final class StartingListGroupTests: SyncTestHarness {
    func testAStartingListJoinsAGroup() async throws {
        let a = try await device("a")
        let lists = try await a.repository.loadEpisodeLists()
        let all = try XCTUnwrap(lists.first { $0.title == "All Episodes" })
        let made = try await a.database.createListGroup(name: "Done", order: 0)
        try await a.database.applyRootOrder(listOrders: [:], groupOrders: [:], listGroups: [all.id: made.id])
        var read = try await a.repository.loadEpisodeLists().first { $0.id == all.id }
        XCTAssertEqual(read?.groupID, made.id, "by a drag")
        try await a.database.applyRootOrder(listOrders: [:], groupOrders: [:], listGroups: [all.id: nil])
        try await a.database.setListGroup(listID: all.id, groupID: made.id)
        read = try await a.repository.loadEpisodeLists().first { $0.id == all.id }
        XCTAssertEqual(read?.groupID, made.id, "from its menu")
    }
}

/// Against a copy of a real library, where one is given (`DEEPCUT_GROUP_LIBRARY`).
final class RealLibraryGroupTests: XCTestCase {
    func testEveryListJoinsAGroupInARealLibrary() async throws {
        guard let path = ProcessInfo.processInfo.environment["DEEPCUT_GROUP_LIBRARY"] else { throw XCTSkip("no library given") }
        let db = try PodcastDatabase(at: URL(fileURLWithPath: path))
        let made = try await db.createListGroup(name: "Done", order: 0)
        for list in try await db.loadEpisodeLists() {
            try await db.applyRootOrder(listOrders: [:], groupOrders: [:], listGroups: [list.id: made.id])
            let read = try await db.loadEpisodeLists().first { $0.id == list.id }
            XCTAssertEqual(read?.groupID, made.id, "\(list.title)")
        }
    }
}
