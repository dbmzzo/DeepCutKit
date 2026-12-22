// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SQLite3
import XCTest
@testable import DeepCutKit

/// Manual Order: a list's hand-added episodes put in the reader's own order, the library's and
/// the held ones of shows that aren't followed as one sequence, written as order keys on the
/// list's record and projected back into both member tables.
final class ListManualOrderTests: SyncTestHarness {
    /// A list sorted Manual Order holding, by hand and in this order, s-0, s-1, the held h-0
    /// and s-2; limited to `shows`, it holds their other episodes by its settings too.
    private func manualList(_ device: Device, shows: Set<Int64> = []) async throws -> Int64 {
        let listID = try await device.repository.saveEpisodeList(
            title: "Mine", showID: nil, selectedShowIDs: shows, sort: .asAdded, filter: .all,
            downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil
        )
        try await device.repository.addEpisodesToList(
            listID: listID, episodeIDs: [try await episodeID(device, "s-0"), try await episodeID(device, "s-1")]
        )
        try await device.repository.addHeldEpisode(audition("h-0"), toListID: listID, shown: false)
        try await device.repository.addEpisodesToList(listID: listID, episodeIDs: [try await episodeID(device, "s-2")])
        return listID
    }

    private func ref(_ device: Device, _ guid: String) async throws -> ListMemberRef {
        guid.hasPrefix("h-")
            ? .held(feedKey: FeedIdentity.key(for: Self.url("h")), guid: guid)
            : .library(try await episodeID(device, guid))
    }

    private func move(_ device: Device, _ listID: Int64, _ guids: [String], before anchor: String) async throws -> Bool {
        var moving: [ListMemberRef] = []
        for guid in guids { moving.append(try await ref(device, guid)) }
        return try await device.repository.moveInList(listID: listID, moving: moving, to: .before(try await ref(device, anchor)))
    }

    private func move(_ device: Device, _ listID: Int64, _ guids: [String], after anchor: String) async throws -> Bool {
        var moving: [ListMemberRef] = []
        for guid in guids { moving.append(try await ref(device, guid)) }
        return try await device.repository.moveInList(listID: listID, moving: moving, to: .after(try await ref(device, anchor)))
    }

    private func orderFields(_ device: Device, _ listID: Int64) async throws -> [String: SyncField] {
        let syncID = try await device.database.syncRows("SELECT sync_id FROM episode_lists WHERE id = ?;", [.int(listID)]) {
            Self.text($0, 0)
        }.first
        return try await device.database.syncFields(of: .list(syncID: try XCTUnwrap(syncID)))
            .filter { $0.key.hasPrefix("ord.") }
    }

    private func assertProjected(_ device: Device, file: StaticString = #filePath, line: UInt = #line) async throws {
        let lists = try await device.database.syncListProjectionMismatches()
        XCTAssertEqual(lists, [], file: file, line: line)
    }

    private func read(_ device: Device, _ listID: Int64) async throws -> [String] {
        let found = try await device.repository.loadEpisodeLists().first { $0.id == listID }
        let list = try XCTUnwrap(found)
        var spec = list.querySpec
        spec.page = EpisodeQuerySpec.Page(limit: 50)
        return try await device.repository.loadEpisodes(spec).map(\.guid)
    }

    /// Undo of Remove from This List puts each episode back where it stood in Manual Order, not
    /// last as an add goes: one alone, and two together that stood apart.
    func testUndoOfARemovalPutsEpisodesBackWhereTheyStood() async throws {
        let a = try await device("a")
        try await follow(a, "s")
        let listID = try await manualList(a)
        let s0 = try await episodeID(a, "s-0"), s1 = try await episodeID(a, "s-1")

        var before = try await a.repository.handAddedEpisodeIDs(listID: listID)
        try await a.repository.removeFromList(listID: listID, episodeIDs: [s1])
        try await a.repository.putBackInList(listID: listID, episodeIDs: [s1])
        var members = try await self.members(a, "Mine").included
        XCTAssertEqual(members, ["s-0", "h-0", "s-2", "s-1"], "an add with no order goes last, as before")

        try await a.repository.removeFromList(listID: listID, episodeIDs: [s1])
        try await a.repository.putBackInList(listID: listID, episodeIDs: [s1], orderBefore: before + [])
        members = try await self.members(a, "Mine").included
        XCTAssertEqual(members, ["s-0", "s-1", "h-0", "s-2"])
        try await assertProjected(a)

        before = try await a.repository.handAddedEpisodeIDs(listID: listID)
        let s2 = try await episodeID(a, "s-2")
        try await a.repository.removeFromList(listID: listID, episodeIDs: [s0, s2])
        try await a.repository.putBackInList(listID: listID, episodeIDs: [s0, s2], orderBefore: before)
        members = try await self.members(a, "Mine").included
        XCTAssertEqual(members, ["s-0", "s-1", "h-0", "s-2"])
        try await assertProjected(a)
    }

    /// A move changes the places in both member tables as one sequence, and only the moved
    /// member's order key: the others keep theirs.
    func testAMoveIsProjectedIntoBothMemberTablesAsOneSequence() async throws {
        let a = try await device("a")
        try await follow(a, "s")
        let listID = try await manualList(a)
        var members = try await self.members(a, "Mine").included
        XCTAssertEqual(members, ["s-0", "s-1", "h-0", "s-2"])

        let keysBefore = try await orderFields(a, listID)
        var moved = try await move(a, listID, ["s-2"], before: "s-0")
        XCTAssertTrue(moved)
        members = try await self.members(a, "Mine").included
        XCTAssertEqual(members, ["s-2", "s-0", "s-1", "h-0"])
        let keysAfter = try await orderFields(a, listID)
        let rewritten = keysAfter.keys.filter { keysAfter[$0] != keysBefore[$0] }
        XCTAssertEqual(rewritten, ["ord." + PodcastDatabase.syncListElement(feedKey: FeedIdentity.key(for: Self.url("s")), guid: "s-2")])

        // The held one, between two of the library's.
        moved = try await move(a, listID, ["h-0"], after: "s-2")
        XCTAssertTrue(moved)
        members = try await self.members(a, "Mine").included
        XCTAssertEqual(members, ["s-2", "h-0", "s-0", "s-1"])
        try await assertProjected(a)
    }

    /// A member dragged past the one beside it takes the new key, not its neighbour: either
    /// keeps the order, but a move of the neighbour made elsewhere at the same time must stand
    /// (the conformance harness found the neighbour rewritten).
    func testAMemberMovedPastItsNeighbourTakesTheNewKey() async throws {
        let a = try await device("a")
        try await follow(a, "s")
        let listID = try await manualList(a)
        let keysBefore = try await orderFields(a, listID)
        let moved = try await move(a, listID, ["s-0"], after: "s-1")
        XCTAssertTrue(moved)
        let members = try await self.members(a, "Mine").included
        XCTAssertEqual(members, ["s-1", "s-0", "h-0", "s-2"])
        let keysAfter = try await orderFields(a, listID)
        let rewritten = keysAfter.keys.filter { keysAfter[$0] != keysBefore[$0] }
        XCTAssertEqual(rewritten, ["ord." + PodcastDatabase.syncListElement(feedKey: FeedIdentity.key(for: Self.url("s")), guid: "s-0")])
        try await assertProjected(a)
    }

    /// Every reading of a list goes through `listEpisodes`: a held episode moved between two of
    /// the library's stands there, and the list's other episodes still come after its own.
    func testAListReadFollowsAReorderWithAHeldEpisodeAmongTheLibrarys() async throws {
        let a = try await device("a")
        let shows = try await follow(a, "s")
        let listID = try await manualList(a, shows: Set(shows))
        var rows = try await read(a, listID)
        XCTAssertEqual(rows, ["s-0", "s-1", "h-0", "s-2", "s-3"])

        _ = try await move(a, listID, ["h-0"], after: "s-0")
        rows = try await read(a, listID)
        XCTAssertEqual(rows, ["s-0", "h-0", "s-1", "s-2", "s-3"])

        // A drag of s-0 past the last hand-added row, among the ones the list holds by its
        // settings, lands at the end of its own.
        let page = rows
        let movable: Set<String> = ["s-0", "h-0", "s-1", "s-2"]
        let drop = try XCTUnwrap(ManualOrder.move(offsets: [0], to: page.count, in: page, movable: movable))
        XCTAssertEqual(drop.moving, ["s-0"])
        XCTAssertEqual(drop.placement, .after("s-2"))
        _ = try await move(a, listID, ["s-0"], after: "s-2")
        rows = try await read(a, listID)
        XCTAssertEqual(rows, ["h-0", "s-1", "s-2", "s-0", "s-3"])
        try await assertProjected(a)
    }

    /// Nothing moves that isn't the list's by hand, nor next to one that isn't; a member put
    /// next to itself, or where it already stands, writes nothing.
    func testAMoveStaysAmongTheHandAddedAndNoMoveWritesNothing() async throws {
        let a = try await device("a")
        let shows = try await follow(a, "s")
        let listID = try await manualList(a, shows: Set(shows))
        let before = try await orderFields(a, listID)

        var moved = try await move(a, listID, ["s-0"], after: "s-3")
        XCTAssertFalse(moved, "s-3 is the list's by its settings, not by hand")
        moved = try await move(a, listID, ["s-3"], before: "s-0")
        XCTAssertFalse(moved, "s-3 doesn't move")
        moved = try await move(a, listID, ["s-0"], before: "s-0")
        XCTAssertFalse(moved)
        moved = try await move(a, listID, ["s-0"], before: "s-1")
        XCTAssertFalse(moved, "where it already stands")
        let after = try await orderFields(a, listID)
        XCTAssertEqual(after, before)
        let rows = try await read(a, listID)
        XCTAssertEqual(rows, ["s-0", "s-1", "h-0", "s-2", "s-3"])
    }

    /// Move Up and Move Down at the ends of the run aren't offered, and a step goes past the
    /// row next to it in the run, over rows that don't move.
    func testMoveUpAndDownStopAtTheEndsOfTheRun() {
        let rows = ["a", "b", "c", "x", "y"]
        let movable: Set<String> = ["a", "b", "c"]
        XCTAssertNil(ManualOrder.step("a", .up, in: rows, movable: movable))
        XCTAssertNil(ManualOrder.step("c", .down, in: rows, movable: movable))
        XCTAssertNil(ManualOrder.step("x", .up, in: rows, movable: movable))
        XCTAssertEqual(ManualOrder.step("b", .up, in: rows, movable: movable), .before("a"))
        XCTAssertEqual(ManualOrder.step("b", .down, in: rows, movable: movable), .after("c"))
        XCTAssertEqual(ManualOrder.apply(["b"], .before("a"), to: ["a", "b", "c"]), ["b", "a", "c"])
        XCTAssertEqual(ManualOrder.apply(["b"], .after("c"), to: ["a", "b", "c"]), ["a", "c", "b"])
        // A drop at the top goes before the first that stays; nothing to move past, nothing.
        XCTAssertEqual(ManualOrder.move(offsets: [2], to: 0, in: rows, movable: movable)?.placement, .before("a"))
        XCTAssertNil(ManualOrder.move(offsets: [3], to: 0, in: rows, movable: movable))
        XCTAssertNil(ManualOrder.move(offsets: [0, 1, 2], to: 5, in: rows, movable: movable))
    }

    /// An episode added after a reorder still goes last.
    func testAnEpisodeAddedAfterAReorderGoesLast() async throws {
        let a = try await device("a")
        try await follow(a, "s")
        let listID = try await manualList(a)
        _ = try await move(a, listID, ["s-2"], before: "s-0")
        try await a.repository.addEpisodesToList(listID: listID, episodeIDs: [try await episodeID(a, "s-3")])
        try await a.repository.addHeldEpisode(audition("h-1"), toListID: listID, shown: false)
        let members = try await self.members(a, "Mine").included
        XCTAssertEqual(members, ["s-2", "s-0", "s-1", "h-0", "s-3", "h-1"])
        try await assertProjected(a)
    }

    /// Two devices reorder the same list at once: each member's order key is its own field,
    /// and both end with the same order.
    func testTwoDevicesReorderingAtOnceEndAlike() async throws {
        let a = try await device("a"), b = try await device("b")
        try await follow(a, "s")
        try await follow(b, "s")
        let listID = try await manualList(a)
        await settle([a, b])
        var onB = try await members(b, "Mine").included
        XCTAssertEqual(onB, ["s-0", "s-1", "h-0", "s-2"])
        let foundOnB = try await self.listID(b, "Mine")
        let listOnB = try XCTUnwrap(foundOnB)

        _ = try await move(a, listID, ["s-2"], before: "s-0")
        _ = try await move(b, listOnB, ["s-0"], after: "s-2")
        await settle([a, b])

        let onA = try await members(a, "Mine").included
        onB = try await members(b, "Mine").included
        XCTAssertEqual(onA, onB)
        // A put s-2 first; B put s-0 after where s-2 stood: each move holds.
        XCTAssertEqual(onA, ["s-2", "s-1", "h-0", "s-0"])

        // And again, both moving the same member, to different places: one place (the
        // greater stamp's) wins, the same on both.
        _ = try await move(a, listID, ["h-0"], before: "s-2")
        _ = try await move(b, listOnB, ["h-0"], after: "s-0")
        await settle([a, b])
        let againA = try await members(a, "Mine").included, againB = try await members(b, "Mine").included
        XCTAssertEqual(againA, againB)
        XCTAssertTrue([["h-0", "s-2", "s-1", "s-0"], ["s-2", "s-1", "s-0", "h-0"]].contains(againA), "\(againA)")
        let readA = try await read(a, listID), readB = try await read(b, listOnB)
        XCTAssertEqual(readA, readB)
        try await assertProjected(a)
        try await assertProjected(b)
    }
}
