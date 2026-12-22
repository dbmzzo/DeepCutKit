// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SQLite3
import XCTest
@testable import DeepCutKit

/// Sync faults found by a fresh review of the fixed code, each a test that failed until it
/// was fixed. Libraries are kept in step through a folder, as in the other sync fault tests.
final class SyncClockSkewAndRemovalTests: SyncTestHarness {
    // MARK: - Helpers

    func listTitles(_ device: Device) async throws -> [String] {
        try await device.database.syncRows(
            "SELECT title FROM episode_lists WHERE sync_id NOT LIKE 'system:%' ORDER BY title;"
        ) { Self.text($0, 0) }
    }

    // MARK: - 1. A device whose clock is far ahead undoes later edits everywhere

    /// A known limit. A device whose clock is two days ahead edits a list. The
    /// others take its stamp as now (`believable`); its own `synced_at` is its clock's. Another
    /// device's later rename, stamped past what it took, is older than that, so the older-copy rule refuses it
    /// on the fast device and sends the fast device's copy back, and the others take that
    /// (clamped to their now, newer than their own rename). The rename is gone everywhere
    /// until the real date catches up with the wrong one: every edit to any record the fast
    /// device last touched, for two days.
    func test1_aDeviceWhoseClockIsDaysAheadDoesNotUndoALaterEditElsewhere() async throws {
        let fast = try await device("fast")
        let tablet = try await device("tablet")
        // (the fast device's own clock reads two days ahead.)
        try await fast.database.setSyncClockSkewForTesting(2 * 86_400)
        _ = try await newList(fast, "Plan")
        await sync(fast)
        await sync(tablet)

        try await Task.sleep(for: .milliseconds(20))
        let found = try await listID(tablet, "Plan")
        try await tablet.repository.renameEpisodeList(id: try XCTUnwrap(found), title: "Plan B")
        await settle([tablet, fast], rounds: 3)

        let onTablet = try await listTitles(tablet)
        let onFast = try await listTitles(fast)
        XCTAssertEqual(onTablet, ["Plan B"], "the later edit")
        XCTAssertEqual(onFast, ["Plan B"])
    }

    // MARK: - 2. A removal is not stamped past the copy it removes

    /// The older-copy rule, "a change made here after a record was taken is newer than it, whatever
    /// the two clocks say" (`reconcileSyncRecord`'s `max(changedAt, modifiedAt.nextUp)`), is
    /// kept for saves only: a removal is stamped with the clock as it is
    /// (`PodcastDatabase+Sync.swift:468`, and the sweep at 498). A copy from a device whose
    /// clock runs ten minutes ahead, removed here an instant later, is then "newer" than its
    /// removal; handed over again (a round that failed after applying, a WebDAV file read
    /// whole after a relaunch, iCloud's batch fetched again) it is applied over the removal
    /// waiting to go (`localIsNewer` is false, and the older-copy rule's `remoteIsOlder` passes over pending 2),
    /// which is then forgotten. The list deleted here comes back everywhere.
    func test2_aListDeletedHereStaysDeletedWhenTheCopyItRemovedIsHandedOverAgain() async throws {
        let ahead = try await device("ahead")
        let phone = try await device("phone")
        // The other device's clock is ten minutes ahead(its own clock's skew).
        try await ahead.database.setSyncClockSkewForTesting(600)
        _ = try await newList(ahead, "Gone")
        await sync(ahead)

        let cursor = try await phone.database.syncEngineState()
        await sync(phone)
        let found = try await listID(phone, "Gone")
        try await phone.repository.deleteEpisodeList(id: try XCTUnwrap(found))
        // The round that brought the list failed after applying it: the next fetches it again.
        try await phone.database.saveSyncEngineState(cursor)
        await settle([phone, ahead], rounds: 3)

        let onPhone = try await listTitles(phone)
        let onAhead = try await listTitles(ahead)
        XCTAssertEqual(onPhone, [], "deleted here, and nothing changed it since")
        XCTAssertEqual(onAhead, [])
    }

    // MARK: - 5. Unmarking a finish seen from a device a few minutes ahead is undone

    /// The same rule missing from the merged facts. Played is "whichever device chose it
    /// last" by `played_changed_at`, each device's own clock (`states_played_stamp_update`,
    /// `mergeSyncEpisodeState`), with nothing like the stamp-past rule. The phone's clock runs
    /// ten minutes ahead; it marks an episode finished. The tablet hears of it, and the reader
    /// then marks it unplayed there: stamped with the tablet's now, which is before the
    /// finish it has already seen. The phone keeps its finish as the later choice and sends it
    /// back, and the tablet takes it. The reader's last word is undone on both, with nothing
    /// newer made anywhere. Within `believable`'s day, so no clock "far ahead" is needed.
    func test5_markingUnplayedAFinishAlreadySeenHereStandsWhateverTheOtherClockSaid() async throws {
        let phone = try await device("phone")
        let tablet = try await device("tablet")
        try await follow(phone, "a")
        await settle([phone, tablet], rounds: 2)
        try await phone.repository.setPlayed(episodeID: try await episodeID(phone, "a-1"), isPlayed: true)
        // The phone's clock is ten minutes ahead of the tablet's.
        try await phone.database.syncRun(
            "UPDATE listen_states SET played_changed_at = played_changed_at + 600 WHERE episode_id = ?;",
            [.int(try await episodeID(phone, "a-1"))]
        )
        await settle([phone, tablet], rounds: 2)
        let seen = try await finished(tablet)
        XCTAssertEqual(seen, ["a-1"])

        try await Task.sleep(for: .milliseconds(20))
        try await tablet.repository.setPlayed(episodeID: try await episodeID(tablet, "a-1"), isPlayed: false)
        await settle([tablet, phone], rounds: 3)

        let onTablet = try await finished(tablet)
        let onPhone = try await finished(phone)
        XCTAssertEqual(onTablet, [], "marked unplayed after the finish was seen here")
        XCTAssertEqual(onPhone, [])
    }

    // MARK: - 7. Quit between applying a show's removal and unfollowing it

    /// A fetched removal of a show deletes its `sync_records` row in the batch's transaction
    /// and hands back `.unfollow`; the show itself goes after the transaction commits
    /// (`StoreSyncTransport.unfollow(as:)`, `try?`; iCloud's engine the same). The app
    /// killed in between (a background refresh's time running out), the next launch is handed
    /// the removal again, finds no row (`applyRemoteSyncDeletion`, `guard let row … else {
    /// return .applied }`) and unfollows nothing. The show stays on this device for good,
    /// with nothing noted to send: unfollowed everywhere else, here it is followed, and
    /// any later change that notes it (a feed moving) sends it back to everyone.
    func test7_aShowsRemovalAppliedJustBeforeTheAppQuitStillUnfollows() async throws {
        let phone = try await device("phone")
        let tablet = try await device("tablet")
        try await follow(phone, "a", "b")
        await settle([phone, tablet], rounds: 2)
        let both = try await shows(tablet)
        XCTAssertEqual(both, [Self.url("a"), Self.url("b")])

        let found = try await showID(phone, "b")
        try await phone.repository.deleteShow(showID: try XCTUnwrap(found))
        await sync(phone)

        // The tablet's round applies the removal, and the app is killed before it acts on it.
        // (the copy's bodies taken, the unfollow that follows them never made.)
        let copy = try await FolderSyncStore(folder: folder).changes(since: nil)
        _ = try await tablet.database.takeSyncBodies(copy.bodies)
        // Launched again: a new transport, and the fetch from the cursor it had.
        let relaunched = Device(
            name: "tablet", repository: tablet.repository,
            transport: StoreSyncTransport(repository: tablet.repository, store: FolderSyncStore(folder: folder), pollEvery: nil)
        )
        await settle([relaunched, phone], rounds: 3)

        let onTablet = try await shows(relaunched)
        XCTAssertEqual(onTablet, [Self.url("a")], "unfollowed on the phone")
    }

    // MARK: - 8. Up Next past the 200 that travel loses its tail to another device's edit

    /// "200 at most travel. The queue itself may hold more, on its own device." But a record
    /// from another device is applied as the whole hand-picked part (`applySyncUpNext`:
    /// `writeQueue(handPicked: picked, …)`): the tablet, which has the first 200, takes one
    /// off, and the phone's queue is cut to the 199 its record names. The 10 the phone had
    /// beyond 200 are gone, and nothing on any device took them off.
    func test8_anUpNextLongerThanWhatTravelsKeepsItsTailWhenAnotherDeviceChangesIt() async throws {
        func big(_ name: String) async throws -> Device {
            let repository = PodcastRepository(database: try PodcastDatabase(preview: ()), feedLoader: { url, _ in
                Self.feed(url.deletingPathExtension().lastPathComponent, episodes: 210)
            })
            return Device(
                name: name, repository: repository,
                transport: StoreSyncTransport(repository: repository, store: FolderSyncStore(folder: folder), pollEvery: nil)
            )
        }
        let phone = try await big("phone")
        let tablet = try await big("tablet")
        try await follow(phone, "a")
        var ids: [Int64] = []
        for index in 0 ..< 210 { ids.append(try await episodeID(phone, "a-\(index)")) }
        try await phone.repository.enqueue(episodeIDs: ids, atFront: false)
        await settle([phone, tablet], rounds: 2)
        let onTabletFirst = try await upNext(tablet)
        XCTAssertEqual(onTabletFirst.count, 200, "what travels")

        try await Task.sleep(for: .milliseconds(20))
        try await tablet.repository.dequeue(episodeIDs: [try await episodeID(tablet, "a-0")])
        await settle([tablet, phone], rounds: 3)

        let onPhone = try await upNext(phone)
        // Up Next holds 200 by hand and every entry travels, so there is no tail
        // to lose: a-0 alone was taken off.
        XCTAssertEqual(onPhone.count, 199, "only a-0 was taken off")
        XCTAssertEqual(onPhone.last, "a-199")
    }

    // MARK: - 9. Reset Sync on a device behind brings back what others removed

    /// It is accepted that after Reset Sync what was removed here and is still in iCloud
    /// comes back. The reverse is worse, and not said: what another device removed, that
    /// the resetting device hadn't heard of yet, comes back everywhere. The reset forgets
    /// `sync_records`, so the store's removal (a folder's or WebDAV's tombstone; in CloudKit,
    /// the record simply gone) finds no row and is passed over (`applyRemoteSyncDeletion`,
    /// `guard let row … else { return .applied }`), and the whole library noted afresh sends
    /// the list up as new over it. Reset Sync is "the way out of anything stale": the device
    /// it is used on is the one most likely to be behind. Here a list, a saved mark and a show.
    func test9_resetSyncOnADeviceBehindDoesNotBringBackWhatAnotherDeviceRemoved() async throws {
        let phone = try await device("phone")
        let tablet = try await device("tablet")
        try await follow(phone, "a", "b")
        _ = try await newList(phone, "Old")
        try await phone.repository.setEpisodeSaved(episodeID: try await episodeID(phone, "a-1"), isSaved: true)
        await settle([phone, tablet], rounds: 2)

        // Removed on the tablet; the phone hasn't synced since.
        let list = try await listID(tablet, "Old")
        try await tablet.repository.deleteEpisodeList(id: try XCTUnwrap(list))
        try await tablet.repository.setEpisodeSaved(episodeID: try await episodeID(tablet, "a-1"), isSaved: false)
        let show = try await showID(tablet, "b")
        try await tablet.repository.deleteShow(showID: try XCTUnwrap(show))
        await sync(tablet)

        // Settings → Sync → Reset Sync on the phone.
        try await phone.database.resetSyncBookkeeping()
        await settle([phone, tablet], rounds: 3)

        for device in [phone, tablet] {
            let lists = try await listTitles(device)
            let marks = try await saved(device)
            let followed = try await shows(device)
            XCTAssertEqual(lists, [], "\(device.name): the list the tablet deleted")
            XCTAssertEqual(marks, [], "\(device.name): the saved mark the tablet took off")
            XCTAssertEqual(followed, [Self.url("a")], "\(device.name): the show the tablet unfollowed")
        }
    }

    // MARK: - 10. An edit made while sync was off beats a later one made elsewhere

    /// The known limit is the other way round from what one might expect. Turned on again,
    /// `noteWholeLibraryForSync` notes every record the store has at *now* (its last
    /// statement, meant for rows removed while sync was off), and the drain takes the latest
    /// note of each. A list renamed here while sync was off is so stamped with the instant
    /// sync came back on, not when it was renamed, and beats a rename made on another device
    /// after it: the earlier edit wins everywhere. The same for every record changed while
    /// off: a list's members, a saved mark's removal, a preference.
    func test10_anEditMadeWhileSyncWasOffDoesNotBeatALaterEditElsewhere() async throws {
        let phone = try await device("phone")
        let tablet = try await device("tablet")
        _ = try await newList(phone, "Shared")
        await settle([phone, tablet], rounds: 2)

        let onPhone = try await listID(phone, "Shared")
        try await phone.repository.renameEpisodeList(id: try XCTUnwrap(onPhone), title: "Phone's")
        try await Task.sleep(for: .milliseconds(30))
        let onTablet = try await listID(tablet, "Shared")
        try await tablet.repository.renameEpisodeList(id: try XCTUnwrap(onTablet), title: "Tablet's")
        await sync(tablet)
        try await Task.sleep(for: .milliseconds(30))
        await settle([phone, tablet], rounds: 3)

        let phoneTitles = try await listTitles(phone)
        let tabletTitles = try await listTitles(tablet)
        XCTAssertEqual(tabletTitles, ["Tablet's"], "the later rename")
        XCTAssertEqual(phoneTitles, ["Tablet's"])
    }
}

/// These faults again in the WebDAV store, over the fake server.
final class SyncClockSkewAndRemovalWebDAVTests: SyncTestHarness {
    let account = WebDAVAccount(folder: URL(string: "https://dav.example/dav/DeepCut")!, user: "reader", password: "secret")
    let metaPath = "/dav/DeepCut/deepcut.json"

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

    /// The app quit and opened again: the same library, a new store that knows nothing of the
    /// files but what the cursor in the library says.
    func relaunched(_ device: Device, _ connection: WebDAVConnection) -> Device {
        Device(
            name: device.name, repository: device.repository,
            transport: StoreSyncTransport(repository: device.repository, store: store(connection), pollEvery: nil)
        )
    }

    func bucketPaths() -> [String] {
        FakeWebDAVServer.with { state in
            state.files.keys.filter {
                $0.hasPrefix("/dav/DeepCut/") && $0 != "/dav/DeepCut/deepcut.json" && !$0.contains("probe")
            }.sorted()
        }
    }

    // MARK: - 3. A rewritten file loses what only a relaunched device had of it

    /// A known limit, shown with what it costs. Every file of records is
    /// damaged. The phone, still running, passes over each and writes it afresh, then sends
    /// what it has of each again; but not the records waiting there for a show it couldn't
    /// follow (`sendSyncRecordsAgain` sends only what `buildSyncPayload` can build). The
    /// tablet, the one device that has that show, was relaunched before it fetched: its new
    /// store has no copy of the files to see records gone from (`state.entries` nil,
    /// `WebDAVSyncStore.swift:577`), so it sends nothing again. The copy has lost the show and
    /// its saved mark for good: a device joining never hears of them, and nothing says so.
    func test3_aDeviceJoiningAfterAFileWasWrittenAfreshHasWhatOnlyARelaunchedDeviceHad() async throws {
        let connection = try await connect()
        let phone = try await device("phone", failing: ["b"], store: store(connection))
        let tablet = try await device("tablet", store: store(connection))
        try await follow(phone, "a")
        try await follow(tablet, "b")
        try await tablet.repository.setEpisodeSaved(episodeID: try await episodeID(tablet, "b-1"), isSaved: true)
        await settle([phone, tablet], rounds: 2)
        let tabletShows = try await shows(tablet)
        XCTAssertEqual(tabletShows, [Self.url("a"), Self.url("b")])

        // A failed upload, a partial write: every file of records unreadable.
        let damaged = bucketPaths()
        XCTAssertFalse(damaged.isEmpty)
        FakeWebDAVServer.with { state in
            for path in damaged { state.put(path, Data("not a file of records".utf8)) }
        }
        // (Not relaunched, the tablet sees records gone from the file and sends its own again:
        // the test passes.)
        let tabletAgain = relaunched(tablet, connection)
        await settle([phone, tabletAgain], rounds: 3)

        let laptop = try await device("laptop", store: store(connection))
        await settle([laptop], rounds: 2)
        let onLaptop = try await shows(laptop)
        let saved = try await saved(laptop)
        XCTAssertEqual(onLaptop, [Self.url("a"), Self.url("b")], "the show only the tablet has")
        XCTAssertEqual(saved, ["b-1"])
    }

    // MARK: - 4. Delete Server Data deletes a copy another device has just started

    /// Delete Server Data writes a marker, deletes the files it listed, and then deletes the
    /// meta file whatever it now is (`WebDAVSyncStore.swift:852`, a DELETE with no
    /// `If-Match`). Another device that connects while the marker stands is meant to clear
    /// what is left and start the next copy (`connect`, line 428), and does; the deletion
    /// then goes on and deletes that copy's meta file. The new copy's devices fail every
    /// round from then on (`copyMissing`, "however long it lasts"), and Connect refuses the
    /// folder (`metaFileMissing`, as its files of records are there with no meta file).
    func test4_aCopyStartedWhileTheOldOneWasBeingDeletedSurvivesTheDeletion() async throws {
        let connection = try await connect()
        let phone = try await device("phone", store: store(connection))
        try await follow(phone, "a")
        await sync(phone)
        XCTAssertFalse(bucketPaths().isEmpty)

        // In the middle of the deletion, the tablet connects, finds the marker, and starts
        // the next copy: its meta file, and a first file of records.
        let next = WebDAVSyncStore.Meta(format: WebDAVSyncStore.format, id: "the-next-copy", encryption: nil)
        let nextMeta = try JSONEncoder().encode(next)
        let metaPath = self.metaPath
        FakeWebDAVServer.with { state in
            state.beforeNextDelete = { state in
                state.put(metaPath, nextMeta)
            }
        }
        try await phone.transport.deleteRemoteCopy()

        let meta = FakeWebDAVServer.with { $0.files[metaPath]?.data }
        let id = try meta.map { try WebDAVSyncStore.readMeta($0).id }
        XCTAssertEqual(id, "the-next-copy", "the copy the tablet started")
        let tablet = try await device("tablet", store: store(WebDAVConnection(storeID: "the-next-copy", key: nil)))
        let went = await tablet.transport.syncOnce()
        XCTAssertTrue(went, "the tablet syncs with the copy it started")
    }

    // MARK: - 6. A save landing during Delete Server Data leaves a folder no one can connect to

    /// Another device syncing while Delete Server Data runs: it checked the meta file before
    /// (`checkedMetaETag`), so `rewriteFile` writes without looking again, under
    /// `If-None-Match: *` for a file the deletion already took or a new one. Landing after the
    /// deletion listed the folder, that file is left behind once the meta file goes. A folder
    /// with files of records and no meta file is, since this branch, `metaFileMissing` at
    /// Connect, never cleared and never started again: every device, the one that deleted
    /// included, is refused at Connect from then on, and Delete Server Data needs a connected
    /// copy. Only removing the file by hand lets anyone sync to that folder again.
    func test6_aFolderIsConnectedToAgainAfterASaveLandedDuringTheDeletion() async throws {
        let connection = try await connect()
        let phone = try await device("phone", store: store(connection))
        try await follow(phone, "a")
        await sync(phone)

        // The tablet's next save lands while the phone's deletion is under way, in a file the
        // deletion's listing didn't have.
        let taken = Set(bucketPaths())
        let free = try XCTUnwrap((0 ..< 256).map { String(format: "/dav/DeepCut/%02x.json", $0) }.first { !taken.contains($0) })
        FakeWebDAVServer.with { state in
            state.beforeNextDelete = { state in
                state.put(free, Data("{\"generation\":1,\"records\":[]}".utf8))
            }
        }
        try await phone.transport.deleteRemoteCopy()

        do {
            _ = try await connect()
        } catch {
            XCTFail("Connect after Delete Server Data: \(error)")
        }
    }
}
