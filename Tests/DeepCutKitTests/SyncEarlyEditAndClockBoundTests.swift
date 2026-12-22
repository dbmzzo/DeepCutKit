// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SQLite3
import XCTest
@testable import DeepCutKit

/// Sync faults around the hybrid logical clock and what is built on it, each a test that
/// failed until it was fixed. Libraries are kept in step through a folder, as in the other
/// sync fault tests.
final class SyncEarlyEditAndClockBoundTests: SyncTestHarness {
    // MARK: - Helpers

    func listTitles(_ device: Device) async throws -> [String] {
        try await device.database.syncRows(
            "SELECT title FROM episode_lists WHERE sync_id NOT LIKE 'system:%' ORDER BY title;"
        ) { Self.text($0, 0) }
    }

    /// A library whose sync is off until the test turns it on, as a device is before the
    /// reader turns sync on in Settings.
    func deviceWithSyncOff(_ name: String) async throws -> Device {
        let made = try await device(name)
        return made
    }

    func wall() -> Double { Date().timeIntervalSince1970 }

    // MARK: - 1. A saved mark made before sync is turned on is taken off by an old removal

    /// `noteWholeLibraryForSync` notes a saved mark at 0 ("when is not known"), and with no copy
    /// here there is no floor, so it goes up stamped 0. Since removals carry their stamp
    /// (`applyRemoteSyncDeletion`), a fetched removal stamped later than 0 is "newer than the
    /// change here" and is applied, where an unstamped one left a change made here standing.
    /// The removal entries are kept for good (folder, WebDAV, iCloud's removal records), so
    /// any saved mark ever taken off on one device is taken off again, months later, on a device
    /// that saved the episode itself before turning sync on (or after Reset Sync, which
    /// notes the whole library the same way). The reader's own newer save is lost here
    /// and never reaches the others.
    func test1_aSaveMadeBeforeSyncIsTurnedOnOutlivesAnOlderRemovalElsewhere() async throws {
        let phone = try await device("phone")
        try await follow(phone, "a")
        try await phone.repository.setEpisodeSaved(episodeID: try await episodeID(phone, "a-1"), isSaved: true)
        await sync(phone)
        try await phone.repository.setEpisodeSaved(episodeID: try await episodeID(phone, "a-1"), isSaved: false)
        await sync(phone)

        // Weeks later, on a device whose sync is not on yet, the reader saved it again.
        try await Task.sleep(for: .milliseconds(20))
        let laptop = try await deviceWithSyncOff("laptop")
        try await follow(laptop, "a")
        try await laptop.repository.setEpisodeSaved(episodeID: try await episodeID(laptop, "a-1"), isSaved: true)
        await settle([laptop, phone], rounds: 3)

        let onLaptop = try await saved(laptop)
        let onPhone = try await saved(phone)
        XCTAssertEqual(onLaptop, ["a-1"], "saved here after the removal elsewhere")
        XCTAssertEqual(onPhone, ["a-1"])
    }

    // MARK: - 2. A finish marked before sync is turned on is wiped by an old Clear Progress

    /// The same for an episode's listening state: noted with `last_played_at`, which a mark
    /// doesn't write (0), though `played_changed_at` says exactly when the finish was chosen.
    /// A removal of the state (Clear Progress, `resetEpisodeState`) made long before on
    /// another device is "newer" than 0 and deletes the whole row here: the finish the reader
    /// marked here afterwards is gone, and never sent.
    func test2_aFinishMarkedBeforeSyncIsTurnedOnOutlivesAnOlderClearProgressElsewhere() async throws {
        let phone = try await device("phone")
        try await follow(phone, "a")
        try await phone.repository.setPlayed(episodeID: try await episodeID(phone, "a-1"), isPlayed: true)
        await sync(phone)
        try await phone.database.resetEpisodeState(episodeID: try await episodeID(phone, "a-1"))
        await sync(phone)

        try await Task.sleep(for: .milliseconds(20))
        let laptop = try await deviceWithSyncOff("laptop")
        try await follow(laptop, "a")
        try await laptop.repository.setPlayed(episodeID: try await episodeID(laptop, "a-1"), isPlayed: true)
        await settle([laptop, phone], rounds: 3)

        let onLaptop = try await finished(laptop)
        let onPhone = try await finished(phone)
        XCTAssertEqual(onLaptop, ["a-1"], "finished here after the progress was cleared elsewhere")
        XCTAssertEqual(onPhone, ["a-1"])
    }

    // MARK: - 3. A record's own stamp drags the clock past the day's bound

    /// `SyncClock.observed` holds a fetched stamp to this device's time and a day, so one
    /// device set far ahead can't drag every device's clock with it. But a change to a record
    /// is stamped past that record's copy (`syncStamp`'s floor), and the drain then sets the
    /// clock to the stamp (`clock = max(clock, stamp)`, PodcastDatabase+Sync.swift:509), with
    /// no bound. One edit of any record a fast device last touched carries the fast clock to
    /// this device, and from then on every stamp it writes, for every record, is as far ahead.
    func test3_editingARecordAFastDeviceTouchedKeepsTheClockWithinADay() async throws {
        let fast = try await device("fast")
        let phone = try await device("phone")
        try await fast.database.setSyncClockSkewForTesting(365 * 86_400)
        _ = try await newList(fast, "From the future")
        await sync(fast, phone)

        let found = try await listID(phone, "From the future")
        try await phone.repository.renameEpisodeList(id: try XCTUnwrap(found), title: "Renamed")

        let clock = try await phone.database.syncClockLast()
        XCTAssertLessThanOrEqual(clock, wall() + 86_400 + 5, "a year ahead, after one edit")
    }

    /// What follows it: the phone, its clock now dragged a year on, edits another list
    /// an instant before a third device (whose clock is right, like the phone's) edits the same
    /// list. The third device's edit is the later one by every real clock and is lost, for a
    /// year, on every device.
    func test3b_aDeviceDraggedAheadByOneEditDoesNotWinLaterEditsElsewhere() async throws {
        let fast = try await device("fast")
        let phone = try await device("phone")
        let tablet = try await device("tablet")
        try await fast.database.setSyncClockSkewForTesting(365 * 86_400)
        _ = try await newList(fast, "From the future")
        _ = try await newList(tablet, "Shared")
        await settle([fast, tablet, phone], rounds: 2)

        let future = try await listID(phone, "From the future")
        try await phone.repository.renameEpisodeList(id: try XCTUnwrap(future), title: "Renamed")
        await sync(phone)
        await sync(tablet)

        // Each edits "Shared" without having heard of the other's edit; the tablet's is later.
        let onPhoneID = try await listID(phone, "Shared")
        try await phone.repository.renameEpisodeList(id: try XCTUnwrap(onPhoneID), title: "Phone's")
        try await Task.sleep(for: .milliseconds(50))
        let onTabletID = try await listID(tablet, "Shared")
        try await tablet.repository.renameEpisodeList(id: try XCTUnwrap(onTabletID), title: "Tablet's")
        await settle([phone, tablet], rounds: 3)

        let onTablet = try await listTitles(tablet)
        XCTAssertTrue(onTablet.contains("Tablet's"), "the later edit, both clocks right: \(onTablet)")
    }

    /// The same drag through the trigger that stamps a finish: unmarking an episode a fast
    /// device marked finished stamps `played_changed_at` past the fast stamp
    /// (`states_played_stamp_update`, `nextSQL(pastAlso: OLD.played_changed_at)`), and
    /// `advanceClock` writes it to the clock, unbounded.
    func test3c_unmarkingAFinishFromAFastDeviceKeepsTheClockWithinADay() async throws {
        let fast = try await device("fast")
        let phone = try await device("phone")
        try await follow(fast, "a")
        await settle([fast, phone], rounds: 2)
        try await fast.database.setSyncClockSkewForTesting(365 * 86_400)
        try await fast.repository.setPlayed(episodeID: try await episodeID(fast, "a-1"), isPlayed: true)
        await settle([fast, phone], rounds: 2)
        let seen = try await finished(phone)
        XCTAssertEqual(seen, ["a-1"])

        try await phone.repository.setPlayed(episodeID: try await episodeID(phone, "a-1"), isPlayed: false)
        let clock = try await phone.database.syncClockLast()
        XCTAssertLessThanOrEqual(clock, wall() + 86_400 + 5, "a year ahead, after one unmark")
    }

    /// And it spreads with no one doing anything: a device that only takes the unmark in a
    /// fetch flips `is_played` while merging (`mergeSyncEpisodeState` → `saveListenState`),
    /// the same trigger stamps the change past the fast finish it replaces and `advanceClock`
    /// writes that to the clock, before the merge sets the stamp it meant.
    func test3d_takingAnUnmarkInAFetchKeepsTheClockWithinADay() async throws {
        let fast = try await device("fast")
        let phone = try await device("phone")
        let tablet = try await device("tablet")
        try await follow(fast, "a")
        await settle([fast, phone, tablet], rounds: 2)
        try await fast.database.setSyncClockSkewForTesting(365 * 86_400)
        try await fast.repository.setPlayed(episodeID: try await episodeID(fast, "a-1"), isPlayed: true)
        await settle([fast, phone, tablet], rounds: 2)
        let before = try await tablet.database.syncClockLast()
        XCTAssertLessThanOrEqual(before, wall() + 86_400 + 5, "held to a day by the fetch")

        try await phone.repository.setPlayed(episodeID: try await episodeID(phone, "a-1"), isPlayed: false)
        await sync(phone, tablet)
        let seen = try await finished(tablet)
        XCTAssertEqual(seen, [], "the unmark arrived")
        let clock = try await tablet.database.syncClockLast()
        XCTAssertLessThanOrEqual(clock, wall() + 86_400 + 5, "a year ahead, from a fetch alone")
    }

    // MARK: - 4. Past 2100 "after" is not later

    // MARK: - 5. An audition's removal takes off a saved mark made after it

    /// An audition's removal "keeps its own rule" (`applyRemoteSyncDeletion`: the stamp is
    /// passed over for `.previewProgress`, PodcastDatabase+Sync.swift:970), and that rule
    /// takes the saved mark off a row changed here (`is_bookmarked = 0`, then the saved mark-only
    /// row deleted, :1006-1013) whatever the two stamps say. A device that saved an
    /// audition today and then fetches a removal made last month (a device that hadn't
    /// synced since, or a new one) loses its saved mark, and the others never get it. The
    /// same save of a library episode is weighed by the stamps and stands.
    func test5_anAuditionSavedAfterItsRemovalElsewhereStaysSaved() async throws {
        let phone = try await device("phone")
        try await phone.repository.setPreviewSaved(feedURL: Self.url("x"), episode: audition("x-1"), isSaved: true)
        await sync(phone)
        try await phone.repository.setPreviewSaved(feedURL: Self.url("x"), episode: audition("x-1"), isSaved: false)
        await sync(phone)

        try await Task.sleep(for: .milliseconds(20))
        let tablet = try await device("tablet")
        try await tablet.repository.setPreviewSaved(feedURL: Self.url("x"), episode: audition("x-1"), isSaved: true)
        await settle([tablet, phone], rounds: 3)

        let onTablet = try await saved(tablet)
        let onPhone = try await saved(phone)
        XCTAssertEqual(onTablet, ["x-1"], "saved here after the removal elsewhere")
        XCTAssertEqual(onPhone, ["x-1"])
    }

    // MARK: - 7. A second removal keeps the first one's stamp

    /// A store that already holds a removal of a record passes over a second one
    /// (`FolderSyncStore.delete`: `if existing?.isDeleted == true { return }`, and
    /// `WebDAVSyncStore.delete(stamped:)`: `if entries[name]?.isDeleted == true { continue }`),
    /// so the entry keeps the earlier removal's stamp. Two devices delete a list, the second
    /// later than a rename made meanwhile on a third that hadn't synced. The third weighs its
    /// rename against the first removal only, finds it newer, and puts the list back
    /// everywhere, though the last word on it (the second deletion) was to remove it. (iCloud
    /// is spared: the second removal record is saved over the first, stamp and all.)
    func test7_aListDeletedAfterARenameElsewhereStaysDeletedThoughItWasDeletedOnceBefore() async throws {
        let first = try await device("first")
        let second = try await device("second")
        let renamer = try await device("renamer")
        _ = try await newList(first, "Doomed")
        await settle([first, second, renamer], rounds: 2)

        let gonefirst = try await listID(first, "Doomed")
        try await first.repository.deleteEpisodeList(id: try XCTUnwrap(gonefirst))
        await sync(first)
        try await Task.sleep(for: .milliseconds(20))
        let renaming = try await listID(renamer, "Doomed")
        try await renamer.repository.renameEpisodeList(id: try XCTUnwrap(renaming), title: "Renamed")
        try await Task.sleep(for: .milliseconds(20))
        // The second device hasn't heard of the first deletion: it deletes the list itself,
        // after the rename.
        let gonesecond = try await listID(second, "Doomed")
        try await second.repository.deleteEpisodeList(id: try XCTUnwrap(gonesecond))
        await sync(second)
        await settle([renamer, first, second], rounds: 3)

        for device in [first, second, renamer] {
            let titles = try await listTitles(device)
            XCTAssertEqual(titles, [], "\(device.name): deleted after the rename")
        }
    }

    // MARK: - 6. Mark All as Finished runs the clock seconds ahead

    /// The clock's counter is the millisecond itself: every stamp is at least a millisecond
    /// past the last (`SyncClock.next`), the trigger stamps each episode marked
    /// (`states_played_stamp_update` and `advanceClock`) and the drain stamps each record
    /// again. Mark All on a few thousand episodes, done in well under a second, leaves the
    /// clock seconds ahead of real time, so for those seconds anything this device does
    /// next beats a later change made elsewhere. A hybrid logical clock usually keeps its
    /// counter apart from the physical time for this reason.
    func test6_markAllAsFinishedLeavesTheClockNearRealTime() async throws {
        let repository = PodcastRepository(database: try PodcastDatabase(preview: ()), feedLoader: { url, _ in
            Self.feed(url.deletingPathExtension().lastPathComponent, episodes: 3_000)
        })
        let big = Device(name: "big", repository: repository, transport: StoreSyncTransport(
            repository: repository, store: FolderSyncStore(folder: folder), pollEvery: nil
        ))
        try await follow(big, "a")
        let ids = try await big.database.syncRows("SELECT id FROM episodes;") { sqlite3_column_int64($0, 0) }
        XCTAssertEqual(ids.count, 3_000)
        try await big.repository.setPlayed(episodeIDs: ids, isPlayed: true)

        let lead = try await big.database.syncClockLast() - wall()
        XCTAssertLessThan(lead, 1, "the clock is \(lead) s ahead of real time")
    }
}

/// These faults again in the WebDAV store, over the fake server.
final class SyncEarlyEditAndClockBoundWebDAVTests: SyncTestHarness {
    let account = WebDAVAccount(folder: URL(string: "https://dav.example/dav/DeepCut")!, user: "reader", password: "secret")

    override func setUp() {
        super.setUp()
        FakeWebDAVServer.reset()
    }

    func connect() async throws -> WebDAVConnection {
        try await WebDAVSyncStore.connect(to: account, passphrase: nil, rounds: 1000, protocolClasses: [FakeWebDAVServer.self])
    }

    func store(_ connection: WebDAVConnection) -> WebDAVSyncStore {
        WebDAVSyncStore(account: account, connection: connection, protocolClasses: [FakeWebDAVServer.self])
    }

    func listTitles(_ device: Device) async throws -> [String] {
        try await device.database.syncRows(
            "SELECT title FROM episode_lists WHERE sync_id NOT LIKE 'system:%' ORDER BY title;"
        ) { Self.text($0, 0) }
    }

    /// `SyncEarlyEditAndClockBoundTests.test7` through WebDAV: `delete(stamped:)` passes over a record whose
    /// entry is already a removal (`if entries[name]?.isDeleted == true { continue }`), so the
    /// second, later deletion keeps the first one's stamp, and a rename made between the two
    /// puts the list back everywhere.
    func test7_aListDeletedAfterARenameElsewhereStaysDeletedThoughItWasDeletedOnceBefore() async throws {
        let connection = try await connect()
        let first = try await device("first", store: store(connection))
        let second = try await device("second", store: store(connection))
        let renamer = try await device("renamer", store: store(connection))
        _ = try await newList(first, "Doomed")
        await settle([first, second, renamer], rounds: 2)

        let gonefirst = try await listID(first, "Doomed")
        try await first.repository.deleteEpisodeList(id: try XCTUnwrap(gonefirst))
        await sync(first)
        try await Task.sleep(for: .milliseconds(20))
        let renaming = try await listID(renamer, "Doomed")
        try await renamer.repository.renameEpisodeList(id: try XCTUnwrap(renaming), title: "Renamed")
        try await Task.sleep(for: .milliseconds(20))
        let gonesecond = try await listID(second, "Doomed")
        try await second.repository.deleteEpisodeList(id: try XCTUnwrap(gonesecond))
        await sync(second)
        await settle([renamer, first, second], rounds: 3)

        for device in [first, second, renamer] {
            let titles = try await listTitles(device)
            XCTAssertEqual(titles, [], "\(device.name): deleted after the rename")
        }
    }
}

/// Random runs of the clock actions (`DEEPCUT_SYNC_FUZZ_CLOCK=1`), shrunk.
extension SyncRandomConvergenceTests {
    /// Seed 312 of five libraries with skewed clocks and the clock actions, 150 steps,
    /// shrunk. D marks everything finished and doesn't send; C puts p-1 up next; E marks
    /// everything unplayed, later. D takes C's Up Next while p-1 is still finished there and
    /// passes over it (a finished episode is never put up next by a fetched record), then
    /// takes E's unmark: p-1 is unplayed on D, but Up Next is never read again, and the copy
    /// D keeps of the record reads as its queue stands (empty), so D sends nothing. D's Up
    /// Next is empty and everyone else's holds p-1, for good. The fix for seed 2112 ordered
    /// a single batch; here the finish and its undoing come in different rounds.
    func testSeed312UpNextPassedOverForAFinishUndoneLaterEndsAlike() async throws {
        deviceCount = 5
        skews = ["A": -86, "B": -21_586, "C": -28, "D": 259_225, "E": 622]
        let differing = try await replay([
            "E: follow p", "E: markall", "E: sync", "D: sync", "D: unmarkall", "C: sync", "D: markall",
            "E: jump 604800", "C: up next p-1 first", "E: unmarkall", "settle"
        ])
        XCTAssertNil(differing, "\(differing ?? [:])")
    }

    /// The same family, from the tester's unshrunk seeds, each shrunk with its seed's clock
    /// skews (fault 5): an Up Next taken while an episode in it was finished here, the finish
    /// undone later from elsewhere. 410 and 506: five libraries, `CLOCK`, `SKEW`, `WIDE`.
    func testSeed410UpNextTakenDuringMarkAllEndsAlike() async throws {
        deviceCount = 5
        skews = Self.skews(seed: 410, names: ["A", "B", "C", "D", "E"])
        let differing = try await replay([
            "D: follow r", "D: sync", "A: sync", "C: sync", "B: sync", "B: markall", "A: markall",
            "C: up next r-3 first", "C: sync", "B: unmarkall", "settle"
        ])
        XCTAssertNil(differing, "\(differing ?? [:])")
    }

    func testSeed506UpNextOfAnEpisodeFinishedHereAndUnfinishedElsewhereEndsAlike() async throws {
        deviceCount = 5
        skews = Self.skews(seed: 506, names: ["A", "B", "C", "D", "E"])
        let differing = try await replay([
            "A: follow q", "A: sync", "E: sync", "A: finish q-2", "E: up next q-2 last", "E: sync",
            "A: sync", "B: sync", "B: unfinish q-2", "settle"
        ])
        XCTAssertNil(differing, "\(differing ?? [:])")
    }

    /// 1125 and 1449: three libraries, `CLOCK`, `SKEW`, `MORE`; Reset Sync, then Mark All, so
    /// the device's own Up Next comes back to it while what is in it is finished.
    func testSeed1125UpNextFetchedAfterAResetAndMarkAllEndsAlike() async throws {
        deviceCount = 3
        skews = Self.skews(seed: 1125, names: ["A", "B", "C", "D", "E"])
        let differing = try await replay([
            "A: follow q", "A: sync", "C: sync", "C: up next q-0 last", "C: sync", "C: reset",
            "C: markall", "C: sync", "A: sync", "A: unmarkall", "settle"
        ])
        XCTAssertNil(differing, "\(differing ?? [:])")
    }

    func testSeed1449OwnUpNextFetchedBackAfterAResetAndMarkAllEndsAlike() async throws {
        deviceCount = 3
        skews = Self.skews(seed: 1449, names: ["A", "B", "C", "D", "E"])
        let differing = try await replay([
            "A: follow p", "A: up next p-2 last", "A: sync", "A: reset", "A: markall", "A: sync",
            "A: unmarkall", "settle"
        ])
        XCTAssertNil(differing, "\(differing ?? [:])")
    }
}
