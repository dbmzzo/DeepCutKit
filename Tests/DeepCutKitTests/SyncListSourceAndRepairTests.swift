// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SQLite3
import XCTest
@testable import DeepCutKit

/// Faults found while fixing sync, each with a test that failed before its fix.
final class SyncListSourceAndRepairTests: SyncTestHarness {
    func sources(_ device: Device, _ title: String) async throws -> [String] {
        try await device.database.syncRows("""
        SELECT child.title FROM episode_list_sources s
        JOIN episode_lists parent ON parent.id = s.parent_list_id
        JOIN episode_lists child ON child.id = s.child_list_id
        WHERE parent.title = ? ORDER BY child.title;
        """, [.text(title)]) { Self.text($0, 0) }
    }

    /// Found by the random test (seeds 270 and others at 150 steps). Two devices each draw
    /// one list from the other before hearing of the other's: each refused the edge that
    /// arrived second as a loop, so each kept its own, and the two never agreed. The later
    /// edit stands now, and the device with the earlier one lets go of it.
    /// Found by the two-device random test with unfollows on (seeds 0x2DE7000E, 0x2DE7001D). A
    /// list limited to one show here kept that show in the old `show_id` column, which no field
    /// carries; set to All Shows on another device, it read here as limited to that show still.
    func testAListSetToAllShowsElsewhereIsNoLongerLimitedHere() async throws {
        let phone = try await device("phone")
        let laptop = try await device("laptop")
        try await follow(phone, "a", "b")
        try await follow(laptop, "a", "b")
        let list = try await newList(phone, "L")
        let foundA = try await showID(phone, "a")
        let a = try XCTUnwrap(foundA)
        try await phone.database.updateEpisodeListQuery(
            id: list, sort: .newestFirst, filter: .all, downloadedOnly: false, showHidden: false,
            searchText: "", randomSeed: nil, selectedShowIDs: [a]
        )
        await settle([phone, laptop], rounds: 2)
        let foundThere = try await listID(laptop, "L")
        let there = try XCTUnwrap(foundThere)
        let limitedThere = try await laptop.database.loadEpisodeLists().first { $0.id == there }?.selectedShowIDs
        XCTAssertEqual(limitedThere?.count, 1, "the limit travelled")

        try await Task.sleep(for: .milliseconds(20))
        try await laptop.database.updateEpisodeListQuery(
            id: there, sort: .newestFirst, filter: .all, downloadedOnly: false, showHidden: false,
            searchText: "", randomSeed: nil, selectedShowIDs: nil
        )
        await settle([phone, laptop], rounds: 2)

        let lists = try await phone.database.loadEpisodeLists()
        let here = try XCTUnwrap(lists.first { $0.id == list })
        XCTAssertNil(here.selectedShowIDs, "All Shows, as set on the laptop")
        XCTAssertNil(here.showID)
    }

    func testTwoListsDrawnFromEachOtherOnTwoDevicesEndAlike() async throws {
        let phone = try await device("phone")
        let laptop = try await device("laptop")
        let one = try await newList(phone, "One")
        let two = try await newList(phone, "Two")
        await settle([phone, laptop], rounds: 1)
        try await phone.database.saveEpisodeListListSources(listID: one, selectedListIDs: [two])
        try await Task.sleep(for: .milliseconds(20))
        let laptopOne = try await listID(laptop, "One")
        let laptopTwo = try await listID(laptop, "Two")
        try await laptop.database.saveEpisodeListListSources(listID: try XCTUnwrap(laptopTwo), selectedListIDs: [try XCTUnwrap(laptopOne)])
        await settle([phone, laptop], rounds: 3)

        let phoneOne = try await sources(phone, "One")
        let phoneTwo = try await sources(phone, "Two")
        let laptopOneSources = try await sources(laptop, "One")
        let laptopTwoSources = try await sources(laptop, "Two")
        XCTAssertEqual(phoneOne, laptopOneSources)
        XCTAssertEqual(phoneTwo, laptopTwoSources)
        XCTAssertEqual(phoneTwo, ["One"], "the later edit")
        XCTAssertEqual(phoneOne, [])
    }

    /// Found by the random test with the extra actions (seeds 76, 83, 215 at 150 steps) and
    /// the iCloud one (seed 27 at 80). A list drawn from another that is removed here, and
    /// brought back by a device that had changed it meanwhile: this device's record of the
    /// list drawn from it went on naming it, so the other devices drew from it again, while
    /// this one never did.
    func testAListDrawnFromAListRemovedHereAndBroughtBackDrawsFromItAgain() async throws {
        let phone = try await device("phone")
        let tablet = try await device("tablet")
        let laptop = try await device("laptop")
        try await follow(phone, "a")
        _ = try await newList(phone, "Doomed")
        _ = try await newList(phone, "Drawn")
        await settle([phone, tablet, laptop], rounds: 2)
        let foundDrawn = try await listID(laptop, "Drawn")
        let foundDoomed = try await listID(laptop, "Doomed")
        let drawn = try XCTUnwrap(foundDrawn)
        let doomed = try XCTUnwrap(foundDoomed)
        try await laptop.database.saveEpisodeListListSources(listID: drawn, selectedListIDs: [doomed])
        await settle([laptop, phone, tablet], rounds: 2)

        // The laptop removes the list; before that is heard of, the tablet changes it, later,
        // so the change is the newer word and brings the list back. (Changed before the
        // removal, it stays removed: a removal carries its stamp.)
        try await laptop.repository.deleteEpisodeList(id: doomed)
        try await Task.sleep(for: .milliseconds(20))
        let foundTabletDoomed = try await listID(tablet, "Doomed")
        let tabletDoomed = try XCTUnwrap(foundTabletDoomed)
        try await tablet.repository.addEpisodesToList(listID: tabletDoomed, episodeIDs: [try await episodeID(tablet, "a-1")])
        await sync(laptop, tablet)
        await settle([phone, tablet, laptop], rounds: 3)

        for device in [phone, tablet, laptop] {
            let drawnFrom = try await sources(device, "Drawn")
            XCTAssertEqual(drawnFrom, ["Doomed"], "\(device.name) draws Drawn from the list brought back")
        }
    }

    /// Found by the random test with the extra actions (seed 419 at 150 steps). Three lists
    /// drawn round in a loop by edits on two devices: the devices with the loop's older edges
    /// let go of the oldest and took the newest; the device with the newest refused the
    /// other's middle edge as a loop when it came, and never took it once the loop was gone.
    func testAListRefusedAsALoopIsDrawnFromOnceTheLoopIsGone() async throws {
        let phone = try await device("phone")
        let laptop = try await device("laptop")
        _ = try await newList(phone, "X")
        _ = try await newList(phone, "Y")
        _ = try await newList(phone, "Z")
        await settle([phone, laptop], rounds: 2)
        func id(_ device: Device, _ title: String) async throws -> Int64 {
            let found = try await listID(device, title)
            return try XCTUnwrap(found)
        }
        try await laptop.database.saveEpisodeListListSources(listID: try await id(laptop, "X"), selectedListIDs: [try await id(laptop, "Y")])
        await sync(laptop, phone)
        try await Task.sleep(for: .milliseconds(20))
        try await laptop.database.saveEpisodeListListSources(listID: try await id(laptop, "Z"), selectedListIDs: [try await id(laptop, "X")])
        await sync(laptop)
        try await Task.sleep(for: .milliseconds(20))
        // The phone, not having heard of Z's, draws Y from Z: the newest edge of the loop.
        try await phone.database.saveEpisodeListListSources(listID: try await id(phone, "Y"), selectedListIDs: [try await id(phone, "Z")])
        await settle([phone, laptop], rounds: 4)

        for title in ["X", "Y", "Z"] {
            let onPhone = try await sources(phone, title)
            let onLaptop = try await sources(laptop, title)
            XCTAssertEqual(onPhone, onLaptop, "\(title) is drawn from the same lists on both")
        }
        let onPhone = try await sources(phone, "Y")
        XCTAssertEqual(onPhone, ["Z"], "the latest edit stands")
    }

    func keptEpisodes(_ device: Device) async throws -> [String] {
        try await device.database.syncRows("""
        SELECT e.guid FROM episodes e JOIN shows s ON s.id = e.show_id WHERE s.is_subscribed = 0
          AND EXISTS (SELECT 1 FROM episode_list_members m WHERE m.episode_id = e.id AND m.disposition != 'excluded')
        ORDER BY e.guid;
        """) { Self.text($0, 0) }
    }

    /// Found by the random test (seed 14, shrunk). A list's episode kept here when its show
    /// was unfollowed, and the list then replaced whole by another device's newer record
    /// that never held it: the kept episode stayed here, held by no list, and nothing would
    /// ever let go of it, while the other devices had none.
    func testAKeptEpisodeAListLetGoOfByAnotherDevicesRecordGoes() async throws {
        let random = SyncRandomConvergenceTests()
        random.folder = folder
        let devices = try await random.freshDevices()
        for line in [
            "B: follow q", "C: new list L1C shows []", "B: sync", "C: sync", "B: sync", "C: add q-3 to L1C",
            "B: hold s-3 in L1C", "C: sync", "C: unfollow q", "settle"
        ] {
            try await random.perform(line, on: devices)
            try await Task.sleep(for: .milliseconds(2))
        }
        let differing = try await random.disagreement(devices)
        XCTAssertNil(differing, "\(differing ?? [:])")
        for device in devices {
            // What nothing holds goes at the next prune (a launch, once the row is a day old).
            try await device.database.pruneUnfollowedEpisodes(now: Date().addingTimeInterval(200 * 86_400))
            let unheld = try await device.database.syncRows("""
            SELECT e.guid FROM episodes e JOIN shows s ON s.id = e.show_id WHERE s.is_subscribed = 0
              AND NOT EXISTS (SELECT 1 FROM episode_list_members m WHERE m.episode_id = e.id AND m.disposition != 'excluded');
            """) { Self.text($0, 0) }
            XCTAssertEqual(unheld, [], "kept on \(device.name) and held by no list")
        }
    }
}

/// The WebDAV store's share: files written afresh from the libraries.
final class SyncListSourceAndRepairWebDAVTests: SyncTestHarness {
    private let account = WebDAVAccount(
        folder: URL(string: "https://dav.example/dav/DeepCut")!, user: "reader", password: "secret"
    )

    override func setUp() {
        super.setUp()
        FakeWebDAVServer.reset()
    }

    private func webDAVDevice(_ name: String, _ connection: WebDAVConnection) async throws -> Device {
        try await device(name, store: WebDAVSyncStore(account: account, connection: connection, protocolClasses: [FakeWebDAVServer.self]))
    }

    /// A damaged file of records handed nothing over and was written again only with the
    /// next save to it, so every other record it held was gone for a device joining The device that finds it damaged sends what it has of it.
    func testADamagedFileIsWrittenAfreshFromTheLibrary() async throws {
        let connection = try await WebDAVSyncStore.connect(
            to: account, passphrase: nil, rounds: 1000, protocolClasses: [FakeWebDAVServer.self]
        )
        let phone = try await webDAVDevice("phone", connection)
        for show in ["one", "two", "three", "four", "five", "six"] { try await follow(phone, show) }
        await sync(phone)
        let damaged = "/dav/DeepCut/r4-\(WebDAVSyncStore.bucket(of: .show(feedKey: FeedIdentity.key(for: Self.url("two"))))).json"
        FakeWebDAVServer.with { $0.put(damaged, Data("{\"truncated".utf8)) }

        await sync(phone)
        let laptop = try await webDAVDevice("laptop", connection)
        await sync(laptop)
        let onLaptop = try await shows(laptop)
        let onPhone = try await shows(phone)
        XCTAssertEqual(onLaptop, onPhone, "what the damaged file held never reached the new device")
    }
}
