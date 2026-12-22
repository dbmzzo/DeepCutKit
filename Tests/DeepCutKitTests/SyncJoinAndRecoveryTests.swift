// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import CryptoKit
import SQLite3
import XCTest
@testable import DeepCutKit

/// Joining, recovery and removal, each a scenario that failed until sync was fixed: an empty device
/// joining, an older copy put back, a damaged file, a show followed again elsewhere. Libraries are kept in
/// step through a folder (`StoreSyncTransport` over `FolderSyncStore`).
final class SyncJoinAndRecoveryTests: SyncTestHarness {
    // MARK: - (a) A list with an episode taken out of it loses its hand-added ones to a new device

    /// Known. A list holds `two-1` and has `one-1` taken out of
    /// it. An empty library joins; it follows both shows in one round, and
    /// `restoreKeptListScope` writes the exclusion back, which the list trigger notes as a
    /// change here. The drain then rebuilds the list from a members table that never had
    /// `two-1` placed, and drops it from the record because it now resolves.
    func testA_aListWithARemovalKeepsItsHandAddedEpisodesWhenAnEmptyDeviceJoins() async throws {
        let phone = try await device("phone")
        try await follow(phone, "one", "two")
        let list = try await newList(phone, "G")
        try await phone.repository.addEpisodesToList(listID: list, episodeIDs: [
            try await episodeID(phone, "two-1"), try await episodeID(phone, "one-1")
        ])
        try await phone.repository.removeEpisodeFromList(listID: list, episodeID: try await episodeID(phone, "one-1"))
        await sync(phone)

        let tablet = try await device("tablet")
        await sync(tablet, phone, tablet)

        let onTablet = try await members(tablet, "G")
        let onPhone = try await members(phone, "G")
        XCTAssertEqual(onTablet.included, ["two-1"], "the new device")
        XCTAssertEqual(onPhone.included, ["two-1"], "the device that made the list")
        XCTAssertEqual(onPhone.excluded, ["one-1"])
    }

    /// The same fault reached another way: no episode taken out, but the list is limited to
    /// a show. `restoreKeptListScope` gives the show back to the list on follow
    /// (`episode_list_shows`, noted as a change), and the hand-added episode of the other
    /// show, followed in the same round, is dropped.
    func testA2_aListLimitedToAShowKeepsAHandAddedEpisodeOfAnotherWhenAnEmptyDeviceJoins() async throws {
        let phone = try await device("phone")
        let ids = try await follow(phone, "one", "two")
        let list = try await newList(phone, "Scoped", shows: [ids[0]])
        try await phone.repository.addEpisodesToList(listID: list, episodeIDs: [try await episodeID(phone, "two-2")])
        await sync(phone)

        let tablet = try await device("tablet")
        await sync(tablet, phone, tablet)

        let onTablet = try await members(tablet, "Scoped")
        let onPhone = try await members(phone, "Scoped")
        XCTAssertEqual(onTablet.included, ["two-2"], "the new device")
        XCTAssertEqual(onPhone.included, ["two-2"], "the device that made the list")
        let scope = try await listShows(tablet, "Scoped")
        XCTAssertEqual(scope, [Self.url("one")])
    }

    // MARK: - (d) The older-copy refusal leaves the older copy on the store

    /// Known. A store put back to an older copy of a record is refused by
    /// the devices that have the newer one (`remoteIsOlder`, PodcastDatabase+Sync.swift:639),
    /// but nothing marks the newer one to go back up, so the store keeps the older copy and
    /// a device that joins later takes it.
    func testD_anOlderCopyPutBackOnTheStoreIsNotWhatAJoiningDeviceGets() async throws {
        let phone = try await device("phone")
        let laptop = try await device("laptop")
        try await follow(phone, "one")
        await settle([phone, laptop], rounds: 1)
        _ = try await phone.repository.enqueue(episodeIDs: [try await episodeID(phone, "one-1")], atFront: false)
        await settle([phone, laptop], rounds: 2)
        let file = recordFile(.upNext)
        let older = try Data(contentsOf: file)
        try await Task.sleep(for: .milliseconds(20))
        _ = try await phone.repository.enqueue(episodeIDs: [try await episodeID(phone, "one-2")], atFront: false)
        await settle([phone, laptop], rounds: 2)

        try older.write(to: file)
        await settle([laptop, phone], rounds: 2)
        let onPhone = try await upNext(phone)
        XCTAssertEqual(onPhone, ["one-1", "one-2"], "refused, as the older-copy rule means")

        let tablet = try await device("tablet")
        await sync(tablet)
        let onTablet = try await upNext(tablet)
        XCTAssertEqual(onTablet, ["one-1", "one-2"], "the joining device took the older copy left on the store")
    }

    // MARK: - Clock skew: a device whose clock ran far ahead refuses later edits for good

    /// New. A record stamped more than a day ahead is taken as now by the devices that fetch
    /// it (`believable`), but the device that sent it keeps its own future stamp in
    /// `sync_records.modified_at`. A later edit from another device is stamped from the
    /// fetched (clamped) stamp, so it is older than the sender's own, and the older-copy rule
    /// (`remoteIsOlder`) refuses it there: the two devices disagree until the sender edits
    /// again, which then overwrites everyone. (The far-ahead clock is simulated by moving
    /// the phone's own stamp three days on, as its clock would have stamped it.)
    func testClock_aDeviceWhoseClockWasFarAheadStillTakesALaterEditFromAnother() async throws {
        let phone = try await device("phone")
        let laptop = try await device("laptop")
        let list = try await newList(phone, "Skewed")
        await settle([phone, laptop], rounds: 1)
        // (the phone's own clock runs three days ahead for its edit.)
        try await phone.database.setSyncClockSkewForTesting(3 * 86_400)
        try await phone.database.renameEpisodeList(id: list, title: "Skewed (phone)")
        try await phone.database.setSyncClockSkewForTesting(0)
        await sync(phone, laptop)
        let there = try await listID(laptop, "Skewed (phone)")
        XCTAssertNotNil(there, "the laptop took the phone's edit")

        try await Task.sleep(for: .milliseconds(20))
        try await laptop.database.renameEpisodeList(id: try XCTUnwrap(there), title: "Skewed (laptop)")
        await settle([laptop, phone], rounds: 2)
        let onPhone = try await listID(phone, "Skewed (laptop)")
        XCTAssertNotNil(onPhone, "the phone refused the laptop's later edit as an older copy")
    }

    // MARK: - (c) on the folder store: a removal of a record in a damaged file never travels

    /// The folder store has the same rule as WebDAV's:
    /// `FolderSyncStore.delete` (FolderSyncStore.swift:101) writes no removal for a record
    /// whose file it can't read, so the unfollow never reaches the other device.
    func testC_folder_aRemovalOfARecordWhoseFileIsDamagedStillTravels() async throws {
        let phone = try await device("phone")
        let laptop = try await device("laptop")
        let ids = try await follow(phone, "one", "two")
        await settle([phone, laptop], rounds: 2)
        try Data("{\"f\":{\"su".utf8).write(to: recordFile(.show(feedKey: FeedIdentity.key(for: Self.url("two")))))

        try await phone.repository.deleteShow(showID: ids[1])
        await settle([phone, laptop], rounds: 2)
        let left = try await shows(laptop)
        XCTAssertEqual(left, [Self.url("one")], "the laptop never heard of the unfollow")
    }
}

extension SyncJoinAndRecoveryTests {
    // MARK: - A show followed again elsewhere never reaches a device still running

    /// New (found by the random test, seeds 2 and 3 of 200). `StoreSyncTransport` tries each
    /// deferred show once in its lifetime (`attemptedFollows`, StoreSyncTransport.swift:
    /// 109 and 244-247), and remembers successes as well as failures. A show this device
    /// followed by sync, then dropped when another device unfollowed, is never
    /// followed again when a device takes it up again: the Show record waits in
    /// `sync_deferred` until the app is relaunched. Everything of the show (marks,
    /// saved, list members) waits with it. The app's iCloud transport has the same set
    /// (LibrarySync.swift:286-288).
    func testR_aShowFollowedAgainOnAnotherDeviceIsFollowedAgainHere() async throws {
        let phone = try await device("phone")
        let laptop = try await device("laptop")
        let ids = try await follow(phone, "one")
        await settle([phone, laptop], rounds: 1)
        let first = try await shows(laptop)
        XCTAssertEqual(first, [Self.url("one")])

        try await phone.repository.deleteShow(showID: ids[0])
        await settle([phone, laptop], rounds: 1)
        let gone = try await shows(laptop)
        XCTAssertEqual(gone, [])

        let again = try await follow(phone, "one")
        try await phone.repository.setEpisodeSaved(episodeID: try await episodeID(phone, "one-2"), isSaved: true)
        _ = again
        await settle([phone, laptop], rounds: 2)
        let back = try await shows(laptop)
        XCTAssertEqual(back, [Self.url("one")], "the laptop never followed again")
        let marks = try await saved(laptop)
        XCTAssertEqual(marks, ["one-2"])
    }
}

extension SyncJoinAndRecoveryTests {
    // MARK: - Unfollowed and followed again between two syncs: this device's marks are lost here only

    /// New (random test, seeds 4, 17, 116, 125, 180, 181). Unfollowing deletes the show's
    /// listening states and saved here; the removal of their records is swept only when
    /// the drain finds the show gone (`reconcileSyncRecord`, PodcastDatabase+Sync.swift:
    /// 412-428). Followed again before the next drain (two commands of the tool, or a
    /// follow Search seconds after an unfollow in the app), the drain finds the
    /// show there and sweeps nothing: the marks are gone here, the records stay on the store
    /// (pending 0, so never sent again or fetched again), and the other devices keep them.
    /// The two never agree again. Either outcome is defensible; disagreeing is not.
    func testU_unfollowedAndFollowedAgainBeforeASyncLeavesBothDevicesAlike() async throws {
        let phone = try await device("phone")
        let laptop = try await device("laptop")
        let ids = try await follow(phone, "one")
        try await phone.repository.setPlayed(episodeID: try await episodeID(phone, "one-1"), isPlayed: true)
        try await phone.repository.setEpisodeSaved(episodeID: try await episodeID(phone, "one-2"), isSaved: true)
        await settle([phone, laptop], rounds: 1)
        let there = try await finished(laptop)
        XCTAssertEqual(there, ["one-1"])

        try await phone.repository.deleteShow(showID: ids[0])
        try await follow(phone, "one")
        await settle([phone, laptop], rounds: 2)

        let phoneFinished = try await finished(phone)
        let laptopFinished = try await finished(laptop)
        XCTAssertEqual(phoneFinished, laptopFinished, "finished marks")
        let phoneMarks = try await saved(phone)
        let laptopMarks = try await saved(laptop)
        XCTAssertEqual(phoneMarks, laptopMarks, "saved")
    }

    // MARK: - Up Next keeps an episode its show's unfollow took out, for everyone else

    /// New (random test, seeds 60, 97, 166, 188). An episode leaves Up Next here when its show
    /// is unfollowed (`play_queue_episode_gone`), but the record keeps it: `buildSyncUpNext`
    /// (PodcastDatabase+UpNextSync.swift:54-63) hands back the stored record whenever what it
    /// can place matches the queue, and an entry this device can no longer place is kept "for
    /// the device that can". Any device that has or later gets the show puts it up next;
    /// this one, following again, doesn't (the row isn't marked unresolved, so
    /// `resolveWaitingSync` never applies it again).
    func testN_anEpisodeOutOfUpNextByAnUnfollowIsOutOfItEverywhere() async throws {
        let phone = try await device("phone")
        let ids = try await follow(phone, "one")
        _ = try await phone.repository.enqueue(episodeIDs: [try await episodeID(phone, "one-3")], atFront: false)
        await sync(phone)
        try await phone.repository.deleteShow(showID: ids[0])
        await sync(phone)
        try await follow(phone, "one")
        await sync(phone)

        let laptop = try await device("laptop")
        await settle([phone, laptop], rounds: 2)
        let here = try await upNext(phone)
        let there = try await upNext(laptop)
        // an entry of a show unfollowed stays up next (drawn from its snapshot
        // meanwhile), so it is up next here and everywhere.
        XCTAssertEqual(here, ["one-3"])
        XCTAssertEqual(there, here, "the laptop has it up next from the record")
    }

    // MARK: - A change undone before it was sent refuses another device's later one

    /// New (random test, seed 18). A change here stamps the record's row (`modified_at`) when
    /// the outbox is drained; changed back before it is sent, the drain finds the row as the
    /// server has it and sets `pending` to 0, but leaves the new stamp
    /// (PodcastDatabase+Sync.swift:379-387). The older-copy rule (`remoteIsOlder`, :639) then takes
    /// that stamp for the copy last synced, and refuses another device's change made
    /// before it but fetched after: the two devices disagree until one changes the record
    /// again. Here Up Next: the laptop clears it; the phone, not yet having heard, puts an
    /// episode up next and takes it off again; the laptop's clearing never reaches the phone.
    func testF1_aChangeUndoneBeforeItWasSentDoesNotRefuseAnotherDevicesChange() async throws {
        let phone = try await device("phone")
        let laptop = try await device("laptop")
        try await follow(phone, "one")
        _ = try await phone.repository.enqueue(episodeIDs: [try await episodeID(phone, "one-1")], atFront: false)
        await settle([phone, laptop], rounds: 2)

        try await laptop.repository.clearQueue()
        try await Task.sleep(for: .milliseconds(20))
        let two = try await episodeID(phone, "one-2")
        _ = try await phone.repository.enqueue(episodeIDs: [two], atFront: false)
        _ = try await phone.repository.dequeue(episodeIDs: [two])

        await settle([laptop, phone], rounds: 2)
        let onLaptop = try await upNext(laptop)
        let onPhone = try await upNext(phone)
        XCTAssertEqual(onLaptop, [])
        XCTAssertEqual(onPhone, [], "the phone refused the laptop's clearing as an older copy")
    }
}

extension SyncJoinAndRecoveryTests {
    // MARK: - A change kept over the store's newer copy, then undone, is never sent

    /// New (random test, seeds 18 and 300). A fetched record older than a change waiting
    /// here is passed over (`localIsNewer` → `.keptLocal`, PodcastDatabase+Sync.swift:629-634),
    /// and only `on_server` and `system_fields` are noted: `payload_hash` (and, for Up Next
    /// and lists, `payload`) stay what they were before the other device's change. If the
    /// change here is then undone before it is sent (here: its episode's show is
    /// unfollowed in the same round, by the fetched removal), the drain compares the row
    /// with the old hash, finds it unchanged and stops waiting. Nothing is sent; the store
    /// keeps the other device's copy, which this device has passed over and its cursor is
    /// past. They never agree again.
    func testK_aChangeKeptOverANewerCopyAndThenUndoneStillLeavesBothAlike() async throws {
        let phone = try await device("phone")
        let laptop = try await device("laptop")
        try await follow(phone, "one", "two")
        _ = try await phone.repository.enqueue(episodeIDs: [try await episodeID(phone, "one-1")], atFront: false)
        await settle([phone, laptop], rounds: 2)

        try await laptop.repository.clearQueue()
        let laptopTwo = try await showID(laptop, "two")
        try await laptop.repository.deleteShow(showID: try XCTUnwrap(laptopTwo))
        await sync(laptop)
        try await Task.sleep(for: .milliseconds(20))
        _ = try await phone.repository.enqueue(episodeIDs: [try await episodeID(phone, "two-1")], atFront: false)

        await settle([phone, laptop], rounds: 3)
        let onPhone = try await upNext(phone)
        let onLaptop = try await upNext(laptop)
        XCTAssertEqual(onPhone, onLaptop)
    }

    /// The same, where this device had never had an Up Next record: with no stored copy, the
    /// queue emptied reads as no record at all, and the drain marks it for removal
    /// (`reconcileSyncRecord` → `pending = 2`), which "an emptied queue is sent as an empty
    /// record, never as a removal" rules out. The removal goes up; the other devices apply
    /// it as nothing (`applyRemoteSyncDeletion`, `.upNext`), keep their queue, and a device
    /// joining later gets no Up Next at all.
    func testK2_upNextIsNeverRemovedFromTheStore() async throws {
        let phone = try await device("phone")
        let laptop = try await device("laptop")
        try await follow(phone, "one", "two")
        await settle([phone, laptop], rounds: 2)

        _ = try await laptop.repository.enqueue(episodeIDs: [try await episodeID(laptop, "one-0")], atFront: false)
        let laptopTwo = try await showID(laptop, "two")
        try await laptop.repository.deleteShow(showID: try XCTUnwrap(laptopTwo))
        await sync(laptop)
        try await Task.sleep(for: .milliseconds(20))
        _ = try await phone.repository.enqueue(episodeIDs: [try await episodeID(phone, "two-1")], atFront: false)
        await settle([phone, laptop], rounds: 3)

        let file = try Data(contentsOf: recordFile(.upNext))
        XCTAssertEqual(try SyncBody.decode(file).record, .upNext, "Up Next was removed from the store")
        let onPhone = try await upNext(phone)
        let onLaptop = try await upNext(laptop)
        XCTAssertEqual(onPhone, onLaptop)
        let tablet = try await device("tablet")
        await sync(tablet)
        let onTablet = try await upNext(tablet)
        XCTAssertEqual(onTablet, onLaptop)
    }
}

extension SyncJoinAndRecoveryTests {
    // MARK: - A kept episode two lists hold is lost to one when the other is deleted elsewhere

    /// New. An episode of an unfollowed show held by two lists is one `saved_episodes` row
    /// and one `HeldEpisode` record. Holding it in a second list changes nothing the record
    /// says, so nothing is sent. The other device, which holds it in only the first list,
    /// deletes that list and with it the kept episode (`dropSavedEpisodesIfUnheld`), and the
    /// record's removal travels. Applied here (`applyRemoteSyncDeletion`, `.savedEpisode`,
    /// PodcastDatabase+Sync.swift:761-766) it deletes the row whatever lists still hold it:
    /// the second list's member is left pointing at nothing, drawn nowhere, and dropped from
    /// the list's record (`buildSyncList` joins `saved_episodes`), so it is gone everywhere.
    func testS_anEpisodeHeldByTwoListsStaysInTheOneLeftWhenTheOtherIsDeletedElsewhere() async throws {
        let phone = try await device("phone")
        let laptop = try await device("laptop")
        let first = try await newList(phone, "First")
        _ = try await phone.repository.addHeldEpisode(audition("x-1"), toListID: first, shown: false)
        await settle([phone, laptop], rounds: 2)
        let held = try await members(laptop, "First")
        XCTAssertEqual(held.included, ["x-1"])

        let second = try await newList(laptop, "Second")
        _ = try await laptop.repository.addHeldEpisode(audition("x-1"), toListID: second, shown: false)
        try await phone.repository.deleteEpisodeList(id: first)
        await sync(phone, laptop)
        await settle([phone, laptop], rounds: 2)

        let onLaptop = try await members(laptop, "Second")
        let onPhone = try await members(phone, "Second")
        XCTAssertEqual(onLaptop.included, ["x-1"], "the laptop's own list lost it")
        XCTAssertEqual(onPhone.included, ["x-1"])
    }

    // MARK: - A held episode vanishes from a device whose feed fetch fails

    /// New (random test, seed 3 of the first run). A list holds an episode of a show nobody
    /// follows. The phone follows the show: the episode becomes the list's
    /// ordinary member, and the kept copy (`saved_episodes`) goes, which travels as the
    /// `HeldEpisode` record's removal. On a device that can't fetch the feed (offline for
    /// the one try the transport makes, a feed blocked where it is), the removal is applied,
    /// the list's member there points at nothing, and the episode drops out of the list,
    /// unplayable, until the feed is fetched. The record of the kept episode was the only
    /// thing that device could draw it from.
    func testH_aHeldEpisodeStaysInTheListOnADeviceThatCantFetchItsShow() async throws {
        let phone = try await device("phone")
        let laptop = try await device("laptop", failing: ["x"])
        let list = try await newList(phone, "Held")
        _ = try await phone.repository.addHeldEpisode(audition("x-1"), toListID: list, shown: false)
        await settle([phone, laptop], rounds: 2)
        let before = try await members(laptop, "Held")
        XCTAssertEqual(before.included, ["x-1"])

        try await follow(phone, "x")
        await settle([phone, laptop], rounds: 2)
        let after = try await members(laptop, "Held")
        XCTAssertEqual(after.included, ["x-1"], "the episode left the list on the device without the show")
    }
}

/// The WebDAV store's share of the faults, against the fake server of `WebDAVSyncStoreTests`.
final class SyncJoinAndRecoveryWebDAVTests: XCTestCase {
    private let account = WebDAVAccount(
        folder: URL(string: "https://dav.example/dav/DeepCut")!, user: "reader", password: "secret"
    )
    private let metaPath = "/dav/DeepCut/deepcut.json"

    override func setUp() {
        FakeWebDAVServer.reset()
    }

    private func connect(passphrase: String? = nil) async throws -> WebDAVConnection {
        try await WebDAVSyncStore.connect(to: account, passphrase: passphrase, rounds: 1000, protocolClasses: [FakeWebDAVServer.self])
    }

    private func store(_ connection: WebDAVConnection) -> WebDAVSyncStore {
        WebDAVSyncStore(account: account, connection: connection, protocolClasses: [FakeWebDAVServer.self])
    }

    private func record(_ name: String, removed: Bool = false) -> SyncBody {
        SyncBody(record: SyncRecordKey(kind: "test", parts: [name]),
                 fields: ["removed": SyncField(value: .bool(removed), stamp: SyncStamp(hlc: removed ? 2 : 1, device: 1))])
    }

    private func recordFiles() -> [String] {
        FakeWebDAVServer.with { $0.files.keys.filter { $0 != self.metaPath }.sorted() }
    }

    /// Known. The tool connects on every run. With the meta file
    /// briefly missing (a share half-mounted, a sync client mid-write), `connect`
    /// (WebDAVSyncStore.swift:321-343) takes the 404 for "no copy here", deletes every file
    /// of records (the clean-up of files a stopped deletion left) and starts a new copy under a new id. Every other device
    /// then sees another copy's id and turns sync off; the library's records are gone from
    /// the server.
    func testB_aMetaFileBrieflyMissingAtConnectNeitherDeletesTheRecordsNorStartsANewCopy() async throws {
        let first = try await connect()
        _ = try await store(first).merge([record("one"), record("two"), record("three")])
        let before = recordFiles()
        XCTAssertFalse(before.isEmpty)

        let meta = FakeWebDAVServer.with { $0.files.removeValue(forKey: self.metaPath) }
        let again = try? await connect()
        if let meta, again == nil { FakeWebDAVServer.with { $0.files[self.metaPath] = meta } }

        XCTAssertEqual(recordFiles(), before, "the records were deleted from the server")
        XCTAssertTrue(again == nil || again == first, "a new copy was started in place of the one there")
    }

    /// Known. A file of records that can't be read hands over nothing
    ///, and a removal of a record in it was never written. Now a removal is a field,
    /// joined into the file like any other: the damaged file is written afresh with it.
    func testC_aRemovalOfARecordInADamagedFileStillReachesAnotherDevice() async throws {
        let connection = try await connect()
        let mine = store(connection)
        let name = "setting-damaged"
        _ = try await mine.merge([record(name)])
        let path = try XCTUnwrap(recordFiles().first)
        FakeWebDAVServer.with { $0.put(path, Data("{\"truncated".utf8)) }

        _ = try await mine.merge([record(name, removed: true)])
        let fetched = try await store(connection).changes(since: nil).bodies
        XCTAssertEqual(fetched, [record(name, removed: true)], "no removal was written: \(fetched)")
    }
}
