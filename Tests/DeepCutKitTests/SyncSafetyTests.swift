// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// Sync's safety rules: far-future
// stamps, the carry of a changed GUID, a library put back on its own device, unreadable
// fields, Mark All's Undo, Up Next past 200 and Has Transcript.

import SQLite3
import XCTest
@testable import DeepCutKit

final class SyncSafetyTests: XCTestCase {
    private func u<T>(_ v: T?, file: StaticString = #filePath, line: UInt = #line) throws -> T { try XCTUnwrap(v, file: file, line: line) }
    private let feedURL = "https://example.com/bookmarks.rss"
    private var feedKey: String { FeedIdentity.key(for: feedURL) }

    private func feed(_ guids: [String] = ["a", "b"]) -> ParsedFeed {
        ParsedFeed(title: "Show", author: nil, summary: nil, artworkURL: nil, episodes: guids.map {
            ParsedEpisode(guid: $0, title: $0, description: "", audioURL: "https://example.com/\($0).mp3",
                          publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 3_600, artworkURL: nil)
        })
    }

    private func library(device: Int64) async throws -> PodcastDatabase {
        let db = try PodcastDatabase(preview: ())
        try await db.setSyncDeviceIDForTesting(device)
        _ = try await db.upsertFeed(feedURL: feedURL, feed: feed())
        return db
    }

    private func id(_ db: PodcastDatabase, _ guid: String = "a") async throws -> Int64 {
        try u(try await db.episodeID(feedURL: feedURL, episodeGUID: guid))
    }

    /// Every record of `from`, through the wire's text (encode, decode), as a store hands it.
    private func deliver(_ from: PodcastDatabase, to: PodcastDatabase) async throws {
        let records = try await from.allSyncFields().keys
        for record in records {
            guard let body = try await from.syncBody(of: record) else { continue }
            let wire = try SyncBody.decode(body.encoded())
            try await to.mergeSyncBody(wire, whole: false)
            try await to.projectSyncRecords([record])
        }
        try await to.projectSyncLists(nil)
    }

    private func notes(_ db: PodcastDatabase, _ guid: String = "a") async throws -> [String] {
        try await db.episodeBookmarks(episodeID: try await id(db, guid)).map(\.note)
    }

    // MARK: Bookmarks

    /// A bookmark's end goes with it when its episode's GUID changes (carrySyncEpisodeFacts).
    func testABookmarksEndSurvivesANewGUID() async throws {
        let db = try await library(device: 1)
        _ = try await db.addEpisodeBookmark(episodeID: try await id(db), at: 42, note: "kept", end: 70)
        try await db.carrySyncEpisodeFacts(feedKey: feedKey, from: "a", to: "a2")
        let carried = try await db.syncEpisodeBookmarks(feedKey: feedKey, guid: "a2")
        XCTAssertEqual(carried.map(\.note), ["kept"])
        XCTAssertEqual(carried.first?.end, 70, "the bookmark's end was dropped by the GUID carry")
    }

    // MARK: Far-future stamps

    /// A field stamped more than a year past now is malformed: no device applies it.
    func testAFarFutureBookmarkIsNeverApplied() async throws {
        let one = try await library(device: 1)
        let record = SyncRecordKey.episode(feedKey: feedKey, guid: "a")
        let hostile = SyncBody(record: record, fields: [
            "bookmark.badbadbadbad": SyncField(value: PodcastDatabase.syncBookmarkValue(time: 1, note: "far future"),
                                          stamp: SyncStamp(hlc: 9_000_000_000_000_000_000, device: 999))
        ])
        try await one.mergeSyncBody(try SyncBody.decode(hostile.encoded()), whole: false)
        try await one.projectSyncRecords([record])
        let held = try await one.syncField(record, "bookmark.badbadbadbad")
        XCTAssertNil(held, "a far-future field is never applied")
    }

    /// A far-ahead `saved`, then this device takes the saved mark on and off: both devices agree.
    func testASavePastAFarFutureStampTravels() async throws {
        let one = try await library(device: 1)
        let two = try await library(device: 2)
        let record = SyncRecordKey.episode(feedKey: feedKey, guid: "a")
        let hostile = SyncBody(record: record, fields: [
            "saved": SyncField(value: .bool(true), stamp: SyncStamp(hlc: SyncStamp.ceiling, device: 2_000_000_000))
        ])
        for db in [one, two] {
            try await db.mergeSyncBody(try SyncBody.decode(hostile.encoded()), whole: false)
            try await db.projectSyncRecords([record])
        }
        try await one.syncSetSaved(feedKey: feedKey, guid: "a", true)
        try await one.projectSyncRecords([record])
        try await deliver(one, to: two)
        let here = try await one.syncEpisodeFacts(feedKey: feedKey, guid: "a").isSaved
        let there = try await two.syncEpisodeFacts(feedKey: feedKey, guid: "a").isSaved
        XCTAssertTrue(here)
        XCTAssertEqual(there, here, "the two devices disagree for good")
    }

    // MARK: A library put back on the same device

    /// A phone restored from its own older backup keeps its install mark (a this-device-only
    /// Keychain item comes back with an encrypted backup to the same phone), so it keeps its
    /// sync id, but its single-writer counters are older than what it already sent.
    func testALibraryRestoredOnTheSameDeviceDoesNotLosePlays() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "s07-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "library.sqlite")
        let backup = directory.appending(path: "backup.sqlite")
        let phone = try PodcastDatabase(at: url)
        _ = try await phone.upsertFeed(feedURL: feedURL, feed: feed())
        try await phone.renewSyncDeviceIDIfMoved(installMark: "this phone")
        try await phone.syncRecordPlay(feedKey: feedKey, guid: "a", position: 1)
        // The backup, taken now (one play).
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(handle, "VACUUM INTO '\(backup.path)';", nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)
        // Two more plays, sent.
        try await phone.syncRecordPlay(feedKey: feedKey, guid: "a", position: 2)
        try await phone.syncRecordPlay(feedKey: feedKey, guid: "a", position: 3)
        let other = try await library(device: 77)
        try await deliver(phone, to: other)
        var counted = try await other.syncEpisodeFacts(feedKey: feedKey, guid: "a").playCount
        XCTAssertEqual(counted, 3)

        // The phone is restored from the backup, and plays once before it next syncs.
        let restored = try PodcastDatabase(at: backup)
        let moved = try await restored.renewSyncDeviceIDIfMoved(installMark: "this phone")
        XCTAssertTrue(moved, "a library file put back from a backup takes a new id")
        try await restored.syncRecordPlay(feedKey: feedKey, guid: "a", position: 4)
        try await deliver(restored, to: other)
        counted = try await other.syncEpisodeFacts(feedKey: feedKey, guid: "a").playCount
        XCTAssertGreaterThanOrEqual(counted, 3, "plays counted and sent before the restore were lost everywhere")
    }

    // MARK: Unreadable fields

    /// A member whose `mem.` field can't be read is no word on the member: it must not be
    /// taken out of the list.
    func testAnUnreadableMemberFieldIsNoRemoval() async throws {
        let db = try await library(device: 1)
        let listID = try await db.saveEpisodeList(
            title: "Hand", showID: nil, sort: .oldestFirst, filter: .all,
            downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil
        )
        _ = try await db.addEpisodesToList(listID: listID, episodeIDs: [try await id(db)])
        let syncID = try u(try await db.syncRows("SELECT sync_id FROM episode_lists WHERE id = ?;", [.int(listID)]) {
            String(cString: sqlite3_column_text($0, 0))
        }.first)
        let record = SyncRecordKey(kind: "list", parts: [syncID])
        let element = PodcastDatabase.syncListElement(feedKey: feedKey, guid: "a")
        let before = try await db.syncRows("SELECT COUNT(*) FROM episode_list_members WHERE list_id = ?;", [.int(listID)]) {
            sqlite3_column_int64($0, 0)
        }.first
        XCTAssertEqual(before, 1)
        let held = try u(try await db.syncField(record, "mem." + element))
        // A later field from a store whose value this build can't read (a number).
        let body = SyncBody(record: record, fields: [
            "mem." + element: SyncField(value: .int(3), stamp: SyncStamp(hlc: held.stamp.hlc + 1_000, device: 5))
        ])
        try await db.mergeSyncBody(try SyncBody.decode(body.encoded()), whole: false)
        try await db.projectSyncLists(nil)
        let after = try await db.syncRows("SELECT COUNT(*) FROM episode_list_members WHERE list_id = ?;", [.int(listID)]) {
            sqlite3_column_int64($0, 0)
        }.first
        XCTAssertEqual(after, 1, "an unreadable member field took the episode out of the list")
    }

    /// A `cut` that can't be read reads as never unfollowed: what the unfollow cleared comes back.
    func testAnUnreadableCutDoesNotBringBackClearedMarks() async throws {
        let db = try await library(device: 1)
        let record = SyncRecordKey.episode(feedKey: feedKey, guid: "a")
        _ = try await db.changeSyncEpisode(feedKey: feedKey, guid: "a", SyncEpisodeChange(played: true))
        try await db.projectSyncRecords([record])
        let showID = try u(try await db.showID(feedURL: feedURL))
        try await db.deleteShow(showID: showID)
        var played = try await db.syncEpisodeFacts(feedKey: feedKey, guid: "a").isPlayed
        XCTAssertFalse(played)
        let cut = try u(try await db.syncField(.show(feedKey: feedKey), "cut"))
        let body = SyncBody(record: .show(feedKey: feedKey), fields: [
            "cut": SyncField(value: .string("garbled"), stamp: SyncStamp(hlc: cut.stamp.hlc + 1_000, device: 5))
        ])
        try await db.mergeSyncBody(try SyncBody.decode(body.encoded()), whole: false)
        played = try await db.syncEpisodeFacts(feedKey: feedKey, guid: "a").isPlayed
        XCTAssertFalse(played, "an unreadable cut brought back the finish the unfollow cleared")
    }

    /// The same for a finish, a hidden mark, a show picked for a list and an Up Next entry:
    /// a later value that can't be read is never taken, and isn't sent back over.
    func testUnreadableFactsAreNoWordOnTheFact() async throws {
        let db = try await library(device: 1)
        let episode = SyncRecordKey.episode(feedKey: feedKey, guid: "a")
        _ = try await db.enqueue(episodeIDs: [try await id(db)], atFront: true)
        _ = try await db.changeSyncEpisode(feedKey: feedKey, guid: "a", SyncEpisodeChange(played: true, hidden: true))
        let element = PodcastDatabase.syncListElement(feedKey: feedKey, guid: "a")
        let later = SyncStamp(hlc: SyncStamp.systemNowMs() * 1000 + 5_000_000, device: 5)
        try await db.mergeSyncBody(SyncBody(record: episode, fields: [
            "played": SyncField(value: .string("yes?"), stamp: later),
            "hidden": SyncField(value: .int(7), stamp: later)
        ]), whole: false)
        try await db.mergeSyncBody(SyncBody(record: .upNext, fields: [
            "in." + element: SyncField(value: .string("maybe"), stamp: later)
        ]), whole: false)
        try await db.projectSyncRecords([episode, .upNext])
        let facts = try await db.syncEpisodeFacts(feedKey: feedKey, guid: "a")
        XCTAssertTrue(facts.isPlayed)
        XCTAssertTrue(facts.isHidden)
        let entry = try await db.syncField(.upNext, "in." + element)
        XCTAssertEqual(entry?.value, .bool(true), "an unreadable entry is no removal")
        XCTAssertFalse(PodcastDatabase.syncFieldIsReadable(kind: "list", name: "show.x", value: .string("on")))
        XCTAssertTrue(PodcastDatabase.syncFieldIsReadable(kind: "list", name: "show.x", value: .bool(false)))
        XCTAssertFalse(PodcastDatabase.syncFieldIsReadable(kind: "list", name: "mem.x", value: .int(3)))
        XCTAssertFalse(PodcastDatabase.syncFieldIsReadable(kind: "show", name: "cut", value: .string("garbled")))
        let unsent = try await db.unsentSyncBodies().flatMap { $0.fields.keys }
        XCTAssertFalse(unsent.contains("played"), "this device's own isn't sent back over what it couldn't read")
    }

    /// The same library file opened again keeps its id; only a file put back or copied is new.
    func testALibraryOpenedAgainInPlaceKeepsItsID() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "sync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "library.sqlite")
        var first: PodcastDatabase? = try PodcastDatabase(at: url)
        _ = try await first!.renewSyncDeviceIDIfMoved(installMark: "phone")
        let id = try await first!.syncDeviceID()
        first = nil
        let again = try PodcastDatabase(at: url)
        let moved = try await again.renewSyncDeviceIDIfMoved(installMark: "phone")
        XCTAssertFalse(moved)
        let same = try await again.syncDeviceID()
        XCTAssertEqual(same, id)
    }

    // MARK: Up Next at 200 across devices

    func testUpNextAtTwoHundredAcrossDevices() async throws {
        let guids = (0..<320).map { "e\($0)" }
        let one = try PodcastDatabase(preview: ())
        let two = try PodcastDatabase(preview: ())
        try await one.setSyncDeviceIDForTesting(1)
        try await two.setSyncDeviceIDForTesting(2)
        for db in [one, two] { _ = try await db.upsertFeed(feedURL: feedURL, feed: feed(guids)) }
        var ids1: [Int64] = [], ids2: [Int64] = []
        for g in guids[0..<150] { ids1.append(try u(try await one.episodeID(feedURL: feedURL, episodeGUID: g))) }
        for g in guids[150..<300] { ids2.append(try u(try await two.episodeID(feedURL: feedURL, episodeGUID: g))) }
        _ = try await one.enqueue(episodeIDs: ids1, atFront: false)
        _ = try await two.enqueue(episodeIDs: ids2, atFront: false)
        try await deliver(one, to: two)
        try await deliver(two, to: one)
        let a = try await one.queuedEpisodeIDs().count
        let b = try await two.queuedEpisodeIDs().count
        let inFields = try await one.syncUpNextVisible().count
        print("Up Next: shown \(a) / \(b), in the fields \(inFields)")
        XCTAssertEqual(a, 200)
        XCTAssertEqual(b, 200)
        // Play Next one more: refused while 200 are shown, though the reader asked for it first.
        let extra = try u(try await one.episodeID(feedURL: feedURL, episodeGUID: "e310"))
        let now = try await one.enqueue(episodeIDs: [extra], atFront: true)
        XCTAssertEqual(now.first, extra, "Play Next always works")
        let shown = try await one.queuedEpisodeIDs()
        XCTAssertEqual(shown.count, 200)
        XCTAssertEqual(shown.first, extra)
        let kept = try await one.syncUpNextVisible().count
        XCTAssertEqual(kept, inFields + 1, "the one that drops out of view is still kept in the fields")
    }

    /// Two devices that each see the publisher change an episode's GUID before they next sync
    /// each carry its facts: the play count must not double.
    func testAGUIDChangeSeenOnTwoDevicesKeepsThePlayCount() async throws {
        let one = try await library(device: 1)
        let two = try await library(device: 2)
        try await one.syncRecordPlay(feedKey: feedKey, guid: "a", position: 1)
        try await two.syncRecordPlay(feedKey: feedKey, guid: "a", position: 1)
        try await two.syncRecordPlay(feedKey: feedKey, guid: "a", position: 2)
        try await deliver(one, to: two)
        try await deliver(two, to: one)
        var total = try await one.syncEpisodeFacts(feedKey: feedKey, guid: "a").playCount
        XCTAssertEqual(total, 3)
        try await one.carrySyncEpisodeFacts(feedKey: feedKey, from: "a", to: "a2")
        try await two.carrySyncEpisodeFacts(feedKey: feedKey, from: "a", to: "a2")
        try await deliver(one, to: two)
        try await deliver(two, to: one)
        total = try await one.syncEpisodeFacts(feedKey: feedKey, guid: "a2").playCount
        XCTAssertEqual(total, 3, "the play count was carried once by each device and summed")
        let heard = try await one.syncEpisodeFacts(feedKey: feedKey, guid: "a").lastPlayed
        let carried = try await one.syncEpisodeFacts(feedKey: feedKey, guid: "a2").lastPlayed
        XCTAssertNotNil(heard)
        XCTAssertEqual(carried, heard, "when it was last heard goes with the episode")
    }

    /// Has Transcript is a synced list setting; what it admits should be the same on every device.
    func testHasTranscriptReadsTheSameOnEveryDevice() async throws {
        let one = try await library(device: 1)
        let two = try await library(device: 2)
        // A transcript made (or fetched) on device one only: device-only table.
        try await one.saveTranscript(EpisodeTranscript(cues: [], isTimed: false), forEpisodeID: try await id(one), sourceURL: "generated:")
        var spec = EpisodeQuerySpec()
        spec.settings.transcriptOnly = true
        let a = try await one.loadEpisodes(spec).map(\.guid)
        let b = try await two.loadEpisodes(spec).map(\.guid)
        print("Has Transcript: one \(a) two \(b)")
        XCTAssertEqual(a, b, "one synced list, two different sets of episodes")
    }

    /// Mark All's lasting Undo puts back the finish only, and only where the finish is still
    /// the mark's: listening made on another device while the Undo was offered stays.
    func testMarkAllsUndoKeepsListeningFromElsewhere() async throws {
        let one = try await library(device: 1)
        let two = try await library(device: 2)
        let a1 = try await id(one, "a"), b1 = try await id(one, "b")
        let marks = try await one.markEpisodesFinished([a1, b1])
        try await deliver(one, to: two)
        // Meanwhile, on two: the reader plays b for twenty minutes.
        try await two.syncRecordPlay(feedKey: feedKey, guid: "b", position: 1_200)
        try await deliver(two, to: one)
        // One taps the toast's Undo.
        try await one.undoFinishMarks(marks)
        try await deliver(one, to: two)
        let b = try await two.syncEpisodeFacts(feedKey: feedKey, guid: "b")
        XCTAssertEqual(b.playCount, 1, "the play made on two was taken off the count")
        XCTAssertEqual(b.position ?? 0, 1_200, "two's place was put back to the start")
        let a = try await two.syncEpisodeFacts(feedKey: feedKey, guid: "a")
        XCTAssertFalse(a.isPlayed, "the finish the mark wrote is taken back")
    }

    /// The place the mark moved to the start comes back with the Undo, where nothing has
    /// written it since; one played since keeps where it was played to.
    func testMarkAllsUndoPutsBackThePlaceTheMarkMoved() async throws {
        let one = try await library(device: 1)
        let a1 = try await id(one, "a"), b1 = try await id(one, "b")
        try await one.syncSetPosition(feedKey: feedKey, guid: "a", 300)
        try await one.syncSetPosition(feedKey: feedKey, guid: "b", 400)
        try await one.projectSyncRecords([.episode(feedKey: feedKey, guid: "a"), .episode(feedKey: feedKey, guid: "b")])
        let marks = try await one.markEpisodesFinished([a1, b1])
        try await one.syncRecordPlay(feedKey: feedKey, guid: "b", position: 90)
        try await one.undoFinishMarks(marks)
        let a = try await one.syncEpisodeFacts(feedKey: feedKey, guid: "a")
        let b = try await one.syncEpisodeFacts(feedKey: feedKey, guid: "b")
        XCTAssertEqual(a.position, 300, "the place the mark moved is back")
        XCTAssertFalse(a.isPlayed)
        XCTAssertEqual(b.position, 90, "a place written since stays")
    }

    /// On one device: an episode played to its end after the mark keeps its finish; one
    /// untouched is unmarked.
    func testMarkAllsUndoLeavesAFinishWrittenSince() async throws {
        let one = try await library(device: 1)
        let a1 = try await id(one, "a"), b1 = try await id(one, "b")
        let marks = try await one.markEpisodesFinished([a1, b1])
        try await one.setEpisodesPlayed([b1], isPlayed: false)
        try await one.setEpisodesPlayed([b1], isPlayed: true)
        try await one.undoFinishMarks(marks)
        let a = try await one.syncEpisodeFacts(feedKey: feedKey, guid: "a").isPlayed
        let b = try await one.syncEpisodeFacts(feedKey: feedKey, guid: "b").isPlayed
        XCTAssertFalse(a)
        XCTAssertTrue(b, "a finish written after the mark is not the mark's to take back")
    }
}

final class SyncFarFutureStoreTests: SyncTestHarness {
    /// A peer's far-future stamp in the store; one device saved the episode. Through the
    /// folder store, as devices really meet.
    func testAWritePastAFarFutureStampConvergesAndSettles() async throws {
        let one = try await device("one")
        let two = try await device("two")
        try await follow(one, "s")
        await sync(one, two)
        await settle([one, two])
        let feedKey = FeedIdentity.key(for: Self.url("s"))
        let record = SyncRecordKey.episode(feedKey: feedKey, guid: "s-1")
        let hostile = SyncBody(record: record, fields: [
            "saved": SyncField(value: .bool(true), stamp: SyncStamp(hlc: SyncStamp.ceiling + 5, device: Int64(Int32.max)))
        ])
        // A hostile peer writes the store's file itself, with the field joined in.
        let file = folder.appending(path: FolderSyncStore.recordsFolderName).appending(path: record.wireName + ".json")
        let held = (try? Data(contentsOf: file)).flatMap { try? SyncBody.decode($0) }
        try (held?.joined(with: hostile) ?? hostile).encoded().write(to: file)
        await settle([one, two])
        var marks = (try await saved(one), try await saved(two))
        XCTAssertEqual(marks.0, [], "a far-future field is never applied")
        XCTAssertEqual(marks.1, [])

        // One saved it.
        try await one.repository.setSaved([try await one.database.loadEpisode(episodeID: try await episodeID(one, "s-1"))!], isSaved: true)
        await settle([one, two], rounds: 4)
        marks = (try await saved(one), try await saved(two))
        XCTAssertEqual(marks.0, ["s-1"])
        XCTAssertEqual(marks.0, marks.1, "the two devices disagree after four rounds")
        // And nothing is left to send on one: a round that sends the same field again every
        // time never settles.
        await sync(one)
        let unsent = try await one.database.syncRows("SELECT COUNT(*) FROM sync_fields WHERE sent = 0;") { sqlite3_column_int64($0, 0) }.first
        XCTAssertEqual(unsent, 0, "one has a field it sends again every round")
    }

    /// A device joining while one of the store's files is damaged takes what it can read and
    /// says that a file couldn't be read: in the round's count, its state, and Activity.
    func testADamagedFileIsSaidNotPassedOverInSilence() async throws {
        let one = try await device("one")
        try await follow(one, "s", "t")
        await sync(one)
        let records = folder.appending(path: FolderSyncStore.recordsFolderName)
        let files = try FileManager.default.contentsOfDirectory(at: records, includingPropertiesForKeys: nil)
        let victim = try XCTUnwrap(files.first { $0.pathExtension == "json" })
        try Data("{ not a record".utf8).write(to: victim)

        let two = try await device("two")
        let went = await two.transport.syncOnce()
        XCTAssertTrue(went)
        let unreadable = await two.transport.lastUnreadableFiles
        XCTAssertEqual(unreadable, 1, "the damaged file is counted")
        let activity = try await two.repository.loadActivity()
        XCTAssertTrue(activity.contains { if case .syncFilesUnreadable(1) = $0.event { true } else { false } },
                      "Activity says a file couldn't be read")

        // Once a device that has its fields syncs again, the file is whole and the count is 0.
        await sync(one)
        await two.transport.syncOnce()
        let after = await two.transport.lastUnreadableFiles
        XCTAssertEqual(after, 0)
    }
}
