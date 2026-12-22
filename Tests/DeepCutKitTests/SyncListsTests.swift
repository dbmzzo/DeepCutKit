// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SQLite3
import XCTest
@testable import DeepCutKit

/// lists and what they hold are fields, and the list tables are their
/// projections. Each test ends with the projection check.
final class SyncListsTests: XCTestCase {
    private let feedURL = "https://example.com/feed.rss"
    private var feedKey: String { FeedIdentity.key(for: feedURL) }

    private func feed(_ guids: [String]) -> ParsedFeed {
        ParsedFeed(title: "Show", author: nil, summary: nil, artworkURL: nil, episodes: guids.map {
            ParsedEpisode(guid: $0, title: $0, description: "", audioURL: "https://example.com/\($0).mp3",
                          publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 100, artworkURL: nil)
        })
    }

    private func library() async throws -> PodcastDatabase {
        let db = try PodcastDatabase(preview: ())
        _ = try await db.upsertFeed(feedURL: feedURL, feed: feed(["a", "b", "c"]))
        return db
    }

    private func id(_ db: PodcastDatabase, _ guid: String) async throws -> Int64 {
        let found = try await db.episodeID(feedURL: feedURL, episodeGUID: guid)
        return try XCTUnwrap(found)
    }

    private func newList(_ db: PodcastDatabase, _ title: String) async throws -> (id: Int64, syncID: String) {
        let id = try await db.saveEpisodeList(title: title, showID: nil, selectedShowIDs: [], sort: .newestFirst, filter: .all,
                                              downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil)
        let syncID = try await db.syncRows("SELECT sync_id FROM episode_lists WHERE id = ?;", [.int(id)]) {
            String(cString: sqlite3_column_text($0, 0))
        }.first
        return (id, try XCTUnwrap(syncID))
    }

    private func element(_ guid: String) -> String { PodcastDatabase.syncListElement(feedKey: feedKey, guid: guid) }

    private func assertProjected(_ db: PodcastDatabase, file: StaticString = #filePath, line: UInt = #line) async throws {
        let lists = try await db.syncListProjectionMismatches()
        XCTAssertEqual(lists, [], file: file, line: line)
        let episodes = try await db.syncProjectionMismatches()
        XCTAssertEqual(episodes, [], file: file, line: line)
    }

    func testOrderKeysAreTheModelsInBaseTenAndKeepWhatStandsInOrder() {
        let keys = SyncOrderKey(base: 10, deviceWidth: 1)
        XCTAssertEqual(keys.between(nil, nil, device: 1), [5, 1])
        XCTAssertEqual(keys.between([5, 1], nil, device: 2), [5, 3, 2])
        XCTAssertEqual(keys.between(nil, [5, 1], device: 2), [4, 9, 2])
        XCTAssertEqual(keys.between([2, 1], [7, 1], device: 3), [4, 3])
        let front = keys.between(nil, [5, 1], device: 3)!
        XCTAssertLessThan(SyncOrderKey.compare(front, [5, 1]), 0)
        XCTAssertNil(keys.between([5], [5], device: 1))
        let wide = SyncOrderKey()
        let a = wide.between(nil, nil, device: 123_456)!, b = wide.between(a, nil, device: 7)!
        XCTAssertLessThan(SyncOrderKey.compare(a, b), 0)
        XCTAssertEqual(wide.digits(wide.text(b)), b)
        // A move: only the element moved gets a new key.
        let changed = wide.rekey(["y", "x", "z"], current: ["x": [1], "y": [2], "z": [3]], device: 9)
        XCTAssertEqual(Set(changed.keys).count, 1)
    }

    /// A run of adds at one end keeps keys short: from the neighbours' own length, every add
    /// grew the key by the device's digits, past 64 digits by concatenation, and a list of
    /// 4,050 added at once took 165 s to read back (its keys tens of thousands of digits long).
    func testKeysStayShortOverThousandsOfAddsAtEitherEnd() {
        let keys = SyncOrderKey()
        var back: [Int]?
        var front: [Int]?
        for i in 0..<5_000 {
            let next = keys.between(back, nil, device: Int64(i % 3 + 1))!
            if let back { XCTAssertLessThan(SyncOrderKey.compare(back, next), 0) }
            back = next
            let first = keys.between(nil, front, device: Int64(i % 3 + 1))!
            if let front { XCTAssertLessThan(SyncOrderKey.compare(first, front), 0) }
            front = first
        }
        XCTAssertLessThanOrEqual(back!.count, 10)
        XCTAssertLessThanOrEqual(front!.count, 10)
        // Between two, a run of inserts after the same one halves the gap each time.
        let lo: [Int] = [1]
        var hi: [Int] = [2]
        for _ in 0..<200 { hi = keys.between(lo, hi, device: 5)!; XCTAssertLessThan(SyncOrderKey.compare(lo, hi), 0) }
    }

    /// A list names an episode of a show not here whose `snap` hasn't come; Up Next's add of it
    /// writes the snap, and the list draws it at once.
    func testASnapshotWrittenByUpNextDrawsAListsMember() async throws {
        let db = try await library()
        let list = try await newList(db, "Keepers")
        let other = "https://example.org/other.rss", otherKey = FeedIdentity.key(for: "https://example.org/other.rss")
        let element = PodcastDatabase.syncListElement(feedKey: otherKey, guid: "x")
        try await db.mergeSyncBody(SyncBody(record: .list(syncID: list.syncID), fields: [
            "mem." + element: SyncField(value: .string("in"), stamp: SyncStamp(hlc: SyncStamp.systemNowMs() * 1000 + 1_000_000, device: 9)),
            "ord." + element: SyncField(value: .string("5000009"), stamp: SyncStamp(hlc: SyncStamp.systemNowMs() * 1000 + 1_000_000, device: 9))
        ]), whole: false)
        try await db.projectSyncLists(nil)
        var held = try await db.unfollowedMembersForTesting(listID: list.id)
        XCTAssertTrue(held.isEmpty, "nothing to draw it from yet")
        let episode = PodcastEpisode(id: EphemeralPreviewEpisode.identifier(feedURL: other, episodeGUID: "x"), showID: -1, guid: "x",
                                     title: "x", showTitle: "Other", episodeDescription: "", audioURL: "https://example.org/x.mp3",
                                     publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 100, state: .empty,
                                     isHidden: false, isSaved: false, previewFeedURL: other)
        _ = try await db.enqueue(episodeIDs: [episode.id], keeping: [episode], atFront: true)
        held = try await db.unfollowedMembersForTesting(listID: list.id)
        XCTAssertEqual(held.map(\.episode.guid), ["x"])
        try await assertProjected(db)
    }

    func testEditsAreFieldsAndTheTablesTheirProjection() async throws {
        let db = try await library()
        let list = try await newList(db, "Keepers")
        let record = SyncRecordKey.list(syncID: list.syncID)
        var fields = try await db.syncFields(of: record)
        XCTAssertEqual(fields["live"]?.value, .bool(true))
        XCTAssertEqual(fields["title"]?.value, .string("Keepers"))
        try await assertProjected(db)

        let a = try await id(db, "a"), b = try await id(db, "b"), c = try await id(db, "c")
        try await db.addEpisodesToList(listID: list.id, episodeIDs: [a, b])
        try await db.addEpisodesToList(listID: list.id, episodeIDs: [c], showingAnyway: [c])
        fields = try await db.syncFields(of: record)
        XCTAssertEqual(fields["mem." + element("a")]?.value, .string("in"))
        XCTAssertEqual(fields["mem." + element("c")]?.value, .string("shown"))
        var order = try await db.orderedListMemberIDs(listID: list.id).included
        XCTAssertEqual(order, [a, b, c])
        try await assertProjected(db)

        try await db.removeEpisodeFromList(listID: list.id, episodeID: b)
        fields = try await db.syncFields(of: record)
        XCTAssertEqual(fields["mem." + element("b")]?.value, .string("out"))
        order = try await db.orderedListMemberIDs(listID: list.id).included
        XCTAssertEqual(order, [a, c])
        try await assertProjected(db)

        try await db.renameEpisodeList(id: list.id, title: "Best")
        let title = try await db.syncField(record, "title")?.value
        XCTAssertEqual(title, .string("Best"))
        try await assertProjected(db)

        try await db.deleteEpisodeList(id: list.id)
        let live = try await db.syncField(record, "live")?.value
        XCTAssertEqual(live, .bool(false))
        let rows = try await db.syncRows("SELECT COUNT(*) FROM episode_lists WHERE sync_id = ?;", [.text(list.syncID)]) { sqlite3_column_int($0, 0) }
        XCTAssertEqual(rows, [0])
        try await assertProjected(db)
    }

    /// Following another device's unfollow writes no field: not a list's, and not the
    /// snapshot of a held episode, which that device wrote and which this library's feed rows
    /// don't reproduce.
    func testFollowingAnUnfollowWritesNoField() async throws {
        let db = try await library()
        let list = try await newList(db, "L")
        let a = try await id(db, "a")
        try await db.addEpisodesToList(listID: list.id, episodeIDs: [a])
        let found = try await db.showID(feedURL: feedURL)
        let showID = try XCTUnwrap(found)
        // A list limited to the show, which an unfollow here would give a pick under
        // Unfollowed Shows.
        try await db.saveEpisodeList(title: "Limited", showID: nil, selectedShowIDs: [showID], sort: .newestFirst, filter: .all,
                                     downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil)
        // The unfollowing device's own: the show off, as a fetched record brings it.
        let now = try await db.syncFieldClock().last
        try await db.mergeSyncBody(SyncBody(record: .show(feedKey: feedKey), fields: [
            "sub": SyncField(value: .bool(false), stamp: SyncStamp(hlc: now + 10, device: 2)),
            "cut": SyncField(value: .stamp(SyncStamp(hlc: now + 10, device: 2)), stamp: SyncStamp(hlc: now + 10, device: 2)),
        ]), whole: false)
        // The snapshot that device wrote, drawn from its own feed rows: not this library's.
        try await db.mergeSyncBody(SyncBody(record: .episode(feedKey: feedKey, guid: "a"), fields: [
            "snap": SyncField(value: .object(["title": .string("a, as that device had it"), "feed": .string(feedURL)]),
                              stamp: SyncStamp(hlc: now + 10, device: 2)),
        ]), whole: false)
        let before = try await db.allSyncFields()

        try await db.deleteShow(showID: showID, followingSync: true)

        let after = try await db.allSyncFields()
        var wrote: [String] = []
        for (record, fields) in after {
            for (name, field) in fields where before[record]?[name] != field { wrote.append("\(record.storageKey) \(name) was \(String(describing: before[record]?[name])) now \(field)") }
        }
        XCTAssertEqual(wrote, [], "fields written by the follow")
    }

    func testAWriteOutsideAnOperationIsRefused() async throws {
        let db = try await library()
        let list = try await newList(db, "L")
        do {
            try await db.syncRun("UPDATE episode_lists SET title = 'x' WHERE id = ?;", [.int(list.id)])
            XCTFail("the guard let a list write through")
        } catch {}
    }

    func testAListDeletedElsewhereGoesAndALaterEditBringsItBackWhole() async throws {
        let db = try await library()
        let list = try await newList(db, "L")
        let a = try await id(db, "a")
        try await db.addEpisodesToList(listID: list.id, episodeIDs: [a])
        let record = SyncRecordKey.list(syncID: list.syncID)
        let now = try await db.syncFieldClock().last
        try await db.mergeSyncBody(SyncBody(record: record, fields: ["live": SyncField(value: .bool(false), stamp: SyncStamp(hlc: now + 10, device: 2))]), whole: false)
        try await db.projectSyncLists([list.syncID])
        var rows = try await db.syncRows("SELECT COUNT(*) FROM episode_lists WHERE sync_id = ?;", [.text(list.syncID)]) { sqlite3_column_int($0, 0) }
        XCTAssertEqual(rows, [0])
        try await assertProjected(db)
        try await db.mergeSyncBody(SyncBody(record: record, fields: [
            "live": SyncField(value: .bool(true), stamp: SyncStamp(hlc: now + 20, device: 3)),
            "title": SyncField(value: .string("Back"), stamp: SyncStamp(hlc: now + 20, device: 3))
        ]), whole: false)
        try await db.projectSyncLists([list.syncID])
        rows = try await db.syncRows("SELECT COUNT(*) FROM episode_lists WHERE sync_id = ? AND title = 'Back';", [.text(list.syncID)]) { sqlite3_column_int($0, 0) }
        XCTAssertEqual(rows, [1])
        let foundID = try await db.syncListID(syncID: list.syncID)
        let newID = try XCTUnwrap(foundID)
        let members = try await db.orderedListMemberIDs(listID: newID).included
        XCTAssertEqual(members, [a])
        try await assertProjected(db)
    }

    func testALoopFromTwoDevicesDropsItsOlderEdgeAndItComesBackWhenTheNewerGoes() async throws {
        let db = try await library()
        let first = try await newList(db, "A"), second = try await newList(db, "B")
        try await db.saveEpisodeListListSources(listID: first.id, selectedListIDs: [second.id])
        func edges() async throws -> Set<[Int64]> {
            Set(try await db.syncRows("SELECT parent_list_id, child_list_id FROM episode_list_sources;") {
                [sqlite3_column_int64($0, 0), sqlite3_column_int64($0, 1)]
            })
        }
        var found = try await edges()
        XCTAssertEqual(found, [[first.id, second.id]])
        // Another device, at the same instant, made B draw from A: the newer edge stands.
        let now = try await db.syncFieldClock().last
        try await db.mergeSyncBody(SyncBody(record: .list(syncID: second.syncID), fields: [
            "src." + first.syncID: SyncField(value: .bool(true), stamp: SyncStamp(hlc: now + 10, device: 2))
        ]), whole: false)
        try await db.projectSyncLists(nil)
        found = try await edges()
        XCTAssertEqual(found, [[second.id, first.id]])
        try await assertProjected(db)
        // And when it is taken away, A draws from B again: a read, never written back.
        try await db.mergeSyncBody(SyncBody(record: .list(syncID: second.syncID), fields: [
            "src." + first.syncID: SyncField(value: .bool(false), stamp: SyncStamp(hlc: now + 20, device: 2))
        ]), whole: false)
        try await db.projectSyncLists(nil)
        found = try await edges()
        XCTAssertEqual(found, [[first.id, second.id]])
        try await assertProjected(db)
    }

    func testAHandAddedEpisodeIsHeldFromItsSnapshotOnceItsShowIsUnfollowed() async throws {
        let db = try await library()
        let list = try await newList(db, "L")
        let a = try await id(db, "a")
        try await db.addEpisodesToList(listID: list.id, episodeIDs: [a])
        let showID = try await db.showID(feedURL: feedURL)
        let unwrapped = try XCTUnwrap(showID)
        try await db.deleteShow(showID: unwrapped)
        let snap = try await db.syncField(.episode(feedKey: feedKey, guid: "a"), "snap")?.value
        guard case .object(let object)? = snap else { return XCTFail("no snapshot") }
        XCTAssertEqual(object["title"], .string("a"))
        let held = try await db.unfollowedMembersForTesting(listID: list.id).map(\.episode.guid)
        XCTAssertEqual(held, ["a"])
        try await assertProjected(db)
        // Followed again, it is the library's member, in the same place.
        _ = try await db.upsertFeed(feedURL: feedURL, feed: feed(["a", "b", "c"]))
        try await db.settleListsAfterFollow(feedURL: feedURL)
        let back = try await id(db, "a")
        let members = try await db.orderedListMemberIDs(listID: list.id).included
        XCTAssertEqual(members, [back])
        try await assertProjected(db)
    }

    func testKeepTheirProgressKeepsTheHeldEpisodesFactsPastTheCut() async throws {
        for keeping in [true, false] {
            let db = try await library()
            let list = try await newList(db, "L")
            let a = try await id(db, "a"), b = try await id(db, "b")
            try await db.addEpisodesToList(listID: list.id, episodeIDs: [a])
            try await db.updateEpisodeProgress(episodeID: a, positionSeconds: 30, duration: 100)
            try await db.setEpisodeSaved(episodeID: a, isSaved: true)
            try await db.updateEpisodeProgress(episodeID: b, positionSeconds: 40, duration: 100)
            let foundShow = try await db.showID(feedURL: feedURL)
            let showID = try XCTUnwrap(foundShow)
            let count = try await db.heldEpisodesWithProgress(showID: showID)
            XCTAssertEqual(count, [a])
            try await db.deleteShow(showID: showID, keepingHeldProgress: keeping)
            let facts = try await db.syncEpisodeFacts(feedKey: feedKey, guid: "a")
            let cut = try await db.syncShowCut(feedKey: feedKey)
            // A saved mark outlives the unfollow either way: the cut doesn't reach it.
            XCTAssertTrue(facts.isSaved)
            let held = try await db.unfollowedMembersForTesting(listID: list.id).first?.episode
            XCTAssertEqual(held?.isSaved, true)
            if keeping {
                XCTAssertEqual(facts.position, 30)
                let stamp = try await db.syncField(.episode(feedKey: feedKey, guid: "a"), "pos")?.stamp
                XCTAssertGreaterThan(try XCTUnwrap(stamp), cut)
                XCTAssertEqual(held?.state.positionSeconds, 30)
            } else {
                XCTAssertNil(facts.position)
                XCTAssertEqual(held?.state.positionSeconds, 0)
            }
            // An episode no list holds loses its place either way.
            let other = try await db.syncEpisodeFacts(feedKey: feedKey, guid: "b")
            XCTAssertNil(other.position)
            try await assertProjected(db)
        }
    }

    /// Found by the real-path conformance: an episode taken out of a list (an excluded row, at
    /// place 0) and added again kept place 0, so it stood first and its key was put first.
    func testAnEpisodeTakenOutAndAddedAgainGoesToTheEnd() async throws {
        let db = try await library()
        let list = try await newList(db, "L")
        let a = try await id(db, "a"), b = try await id(db, "b")
        try await db.addEpisodesToList(listID: list.id, episodeIDs: [a, b])
        try await db.removeEpisodeFromList(listID: list.id, episodeID: a)
        try await db.addEpisodesToList(listID: list.id, episodeIDs: [a])
        let members = try await db.orderedListMemberIDs(listID: list.id).included
        XCTAssertEqual(members, [b, a])
        let fields = try await db.syncFields(of: .list(syncID: list.syncID))
        let keyA = try XCTUnwrap(fields["ord." + element("a")]?.value.stringValue)
        let keyB = try XCTUnwrap(fields["ord." + element("b")]?.value.stringValue)
        XCTAssertLessThan(keyB, keyA)
        try await assertProjected(db)
    }

    /// Found by the real-path conformance: a library episode added to a list carried no
    /// `snap`, so a device that had unfollowed its show before the add reached it had
    /// nothing to draw the member from, for good. The add writes it.
    func testAHandAddedEpisodeCanBeDrawnByADeviceWithoutItsShow() async throws {
        let db = try await library()
        let list = try await newList(db, "L")
        let a = try await id(db, "a")
        try await db.addEpisodesToList(listID: list.id, episodeIDs: [a])
        let snap = try await db.syncField(.episode(feedKey: feedKey, guid: "a"), "snap")?.value
        guard case .object(let object)? = snap else { return XCTFail("no snapshot written with the add") }
        XCTAssertEqual(object["title"], .string("a"))
        try await assertProjected(db)
        // A device without the show takes the list and the episode's record.
        let other = try PodcastDatabase(preview: ())
        try await other.setSyncDeviceIDForTesting(2)
        for record in [SyncRecordKey.list(syncID: list.syncID), .episode(feedKey: feedKey, guid: "a")] {
            let body = try await db.syncBody(of: record)
            try await other.mergeSyncBody(try XCTUnwrap(body), whole: false)
        }
        try await other.projectSyncLists(nil)
        let row = try await other.syncListID(syncID: list.syncID)
        let held = try await other.unfollowedMembersForTesting(listID: try XCTUnwrap(row)).map(\.episode.guid)
        XCTAssertEqual(held, ["a"])
        try await assertProjected(other)
    }

    /// A backup's lists imported through the app's import (`withSyncListWrites` round the
    /// whole import) become fields the tables are the projection of, members in order; a
    /// second import of the same file changes nothing.
    func testABackupsListsImportAsFieldsAndAgainChangeNothing() async throws {
        let source = try await library()
        let list = try await newList(source, "Imported")
        let a = try await id(source, "a"), c = try await id(source, "c")
        try await source.addEpisodesToList(listID: list.id, episodeIDs: [c, a])
        let data = try await PodcastRepository(database: source).exportLibraryListsJSON()

        let db = try await library()
        let repository = PodcastRepository(database: db)
        _ = try await repository.importLibraryLists(fromJSONData: data)
        try await assertProjected(db)
        let row = try await db.syncRows("SELECT id, sync_id FROM episode_lists WHERE title = 'Imported';") {
            (sqlite3_column_int64($0, 0), String(cString: sqlite3_column_text($0, 1)))
        }.first
        let (listID, syncID) = try XCTUnwrap(row)
        let members = try await db.orderedListMemberIDs(listID: listID).included
        let ca = [try await id(db, "c"), try await id(db, "a")]
        XCTAssertEqual(members, ca)
        let fields = try await db.syncFields(of: .list(syncID: syncID))
        XCTAssertEqual(fields["mem." + element("c")]?.value, .string("in"))
        XCTAssertEqual(fields["title"]?.value, .string("Imported"))
        let before = try await db.allSyncFields()
        _ = try await repository.importLibraryLists(fromJSONData: data)
        let after = try await db.allSyncFields()
        XCTAssertEqual(after.filter { $0.key.kind == "list" && $0.key.parts[0] == syncID },
                       before.filter { $0.key.kind == "list" && $0.key.parts[0] == syncID })
        try await assertProjected(db)
    }

    /// Found by the real-path conformance: a list naming an episode of a show not here, with
    /// no `snap` come yet, showed nothing for it; when an add to another list wrote the `snap`
    /// only that list was projected, so the first went on showing nothing.
    func testASnapshotWrittenByOneListsAddDrawsTheMemberInAnother() async throws {
        let db = try await library()
        let first = try await newList(db, "First")
        let a = try await id(db, "a")
        try await db.addEpisodesToList(listID: first.id, episodeIDs: [a])
        // A device without the show takes the list's record but not the episode's.
        let other = try PodcastDatabase(preview: ())
        try await other.setSyncDeviceIDForTesting(2)
        let body = try await db.syncBody(of: .list(syncID: first.syncID))
        try await other.mergeSyncBody(try XCTUnwrap(body), whole: false)
        try await other.projectSyncLists(nil)
        let row = try await other.syncListID(syncID: first.syncID)
        let firstHere = try XCTUnwrap(row)
        var held = try await other.unfollowedMembersForTesting(listID: firstHere).map(\.episode.guid)
        XCTAssertEqual(held, [])
        // There, the same episode is added to another list from its show's feed.
        let second = try await newList(other, "Second")
        let episode = PodcastEpisode(id: EphemeralPreviewEpisode.identifier(feedURL: feedURL, episodeGUID: "a"), showID: -1, guid: "a",
                                     title: "a", showTitle: "Show", episodeDescription: "", audioURL: "https://example.com/a.mp3",
                                     publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 100, state: .empty,
                                     isHidden: false, isSaved: false, previewFeedURL: feedURL)
        _ = try await other.addHeldEpisode(episode, feedURL: feedURL, toList: second.id, shown: false)
        held = try await other.unfollowedMembersForTesting(listID: firstHere).map(\.episode.guid)
        XCTAssertEqual(held, ["a"])
        try await assertProjected(other)
    }

    /// Found by the conformance's restarts: the launch repairs of list rows an older build
    /// wrote ran on every open and set `has_source_scope` where no field said so. Once the
    /// lists are fields they don't run.
    func testOpeningALibraryAgainLeavesItsListTablesAsTheFieldsProjectThem() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "SyncListsReopen-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        var db = try PodcastDatabase(at: file)
        _ = try await db.upsertFeed(feedURL: feedURL, feed: feed(["a"]))
        let first = try await newList(db, "A"), second = try await newList(db, "B")
        _ = try await db.syncListSetSource(syncID: first.syncID, source: second.syncID, on: true)
        try await assertProjected(db)
        db = try PodcastDatabase(at: file)
        try await assertProjected(db)
    }

    /// Found by the real-path conformance with Up Next's: an episode taken out and added
    /// again whose key came out the same kept the key's old stamp, so a move of it elsewhere
    /// in between would have stood over the add. The add writes its key.
    func testAnAddWritesItsKeyEvenWhenItIsTheSame() async throws {
        let db = try await library()
        let list = try await newList(db, "L")
        let a = try await id(db, "a")
        try await db.addEpisodesToList(listID: list.id, episodeIDs: [a])
        try await db.removeEpisodeFromList(listID: list.id, episodeID: a)
        try await db.addEpisodesToList(listID: list.id, episodeIDs: [a])
        let fields = try await db.syncFields(of: .list(syncID: list.syncID))
        XCTAssertEqual(fields["ord." + element("a")]?.stamp, fields["mem." + element("a")]?.stamp)
        try await assertProjected(db)
    }

    /// Stage 6 (found by the app's iCloud spec of a batch that fails to apply): the lists'
    /// first seeding ran inside a fetch's transaction that rolled back, but its flag stayed set
    /// in memory, so the starting lists were never seeded and the next projection of every
    /// list took them away.
    func testASeedingRolledBackWithItsTransactionIsSeededAgain() async throws {
        let db = try PodcastDatabase(preview: ())
        let before = try await db.loadEpisodeLists().map(\.title).sorted()
        XCTAssertFalse(before.isEmpty)
        try await db.syncRun(
            "CREATE TEMP TRIGGER injected_failure BEFORE INSERT ON episode_lists BEGIN SELECT RAISE(ABORT, 'injected'); END;"
        )
        let incoming = SyncBody(record: .list(syncID: "elsewhere"), fields: [
            "live": SyncField(value: .bool(true), stamp: SyncStamp(hlc: 5, device: 9)),
            "title": SyncField(value: .string("Mine"), stamp: SyncStamp(hlc: 5, device: 9))
        ])
        do {
            try await db.takeSyncBodies([incoming])
            XCTFail("the injected failure didn't stop the take")
        } catch {}
        try await db.syncRun("DROP TRIGGER injected_failure;")
        try await db.takeSyncBodies([incoming])
        try await db.projectEverySyncListAndUpNext()
        let after = try await db.loadEpisodeLists().map(\.title).sorted()
        XCTAssertEqual(after, (before + ["Mine"]).sorted())
    }

    /// A list's chosen shows are one choice: an edit to them stamps the limit and every show it
    /// holds, so it stands whole over an All Shows made earlier on a device it hadn't heard from.
    func testALaterEditToAListsShowsStandsWholeOverAnEarlierAllShows() async throws {
        let db = try await library()
        let otherURL = "https://example.com/other.rss"
        let x = try await db.upsertFeed(feedURL: otherURL, feed: feed(["x1"]))
        let found = try await db.existingShowID(forFeedURL: feedURL)
        let y = try XCTUnwrap(found)
        let list = try await newList(db, "L")
        try await db.saveEpisodeListShowScope(listID: list.id, selectedShowIDs: [y])
        let record = SyncRecordKey.list(syncID: list.syncID)
        let made = try await db.syncFieldClock().last
        // Another device sets the list to every show, an instant later.
        let elsewhere = SyncStamp(hlc: made + 5, device: 2)
        try await Task.sleep(for: .milliseconds(5))
        // This one, not having heard, adds a show.
        try await db.saveEpisodeListShowScope(listID: list.id, selectedShowIDs: [y, x])
        try await db.mergeSyncBody(SyncBody(record: record, fields: [
            "has_show_scope": SyncField(value: .number(0), stamp: elsewhere),
            "show." + feedKey: SyncField(value: .bool(false), stamp: elsewhere)
        ]), whole: false)
        try await db.projectSyncLists([list.syncID])
        let shows = try await db.syncRows("SELECT show_id FROM episode_list_shows WHERE list_id = ?;", [.int(list.id)]) {
            sqlite3_column_int64($0, 0)
        }
        XCTAssertEqual(Set(shows), [y, x])
        let limited = try await db.syncField(record, "has_show_scope")
        XCTAssertEqual(limited?.value.intValue, 1)
        try await assertProjected(db)
    }

    /// A refresh that lands between merging another device's unfollow and following it
    /// must not follow the show again: it would be newer than the unfollow.
    func testARefreshBetweenAMergedUnfollowAndItsFollowDoesNotFollowAgain() async throws {
        let db = try await library()
        let existing = try await db.existingShowID(forFeedURL: feedURL)
        let showID = try XCTUnwrap(existing)
        let remote = SyncStamp(hlc: SyncStamp.systemNowMs() * 1000 + 1_000_000, device: 9)
        try await db.mergeSyncBody(SyncBody(record: .show(feedKey: feedKey), fields: [
            "sub": SyncField(value: .bool(false), stamp: remote),
            "cut": SyncField(value: .array([.number(Double(remote.hlc)), .number(9)]), stamp: remote)
        ]), whole: false)
        let wrote = try await db.refreshFeed(showID: showID, feedURL: feedURL, feed: feed(["a", "b", "c", "d"]), freshness: nil)
        _ = wrote
        let sub = try await db.syncField(.show(feedKey: feedKey), "sub")
        XCTAssertEqual(sub?.value, .bool(false))
        XCTAssertEqual(sub?.stamp, remote)
    }
}
