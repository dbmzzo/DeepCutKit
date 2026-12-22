// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SQLite3
import XCTest
@testable import DeepCutKit

/// Up Next's hand-picked episodes are a stamped set, and its hand-picked
/// rows of `play_queue` their projection. Each test ends with the projection checks.
final class SyncUpNextTests: XCTestCase {
    private let feedURL = "https://example.com/feed.rss"
    private var feedKey: String { FeedIdentity.key(for: feedURL) }

    private func feed(_ guids: [String]) -> ParsedFeed {
        ParsedFeed(title: "Show", author: nil, summary: nil, artworkURL: nil, episodes: guids.map {
            ParsedEpisode(guid: $0, title: $0, description: "", audioURL: "https://example.com/\($0).mp3",
                          publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 100, artworkURL: nil)
        })
    }

    private func library(device: Int64 = 1) async throws -> PodcastDatabase {
        let db = try PodcastDatabase(preview: ())
        try await db.setSyncDeviceIDForTesting(device)
        _ = try await db.upsertFeed(feedURL: feedURL, feed: feed(["a", "b", "c", "d"]))
        return db
    }

    private func id(_ db: PodcastDatabase, _ guid: String) async throws -> Int64 {
        let found = try await db.episodeID(feedURL: feedURL, episodeGUID: guid)
        return try XCTUnwrap(found)
    }

    private func entry(_ guid: String) -> String {
        PodcastDatabase.SyncUpNextField.entry + PodcastDatabase.syncListElement(feedKey: feedKey, guid: guid)
    }

    private func order(_ guid: String) -> String {
        PodcastDatabase.SyncUpNextField.order + PodcastDatabase.syncListElement(feedKey: feedKey, guid: guid)
    }

    /// Up Next's hand-picked part, by GUID.
    private func picked(_ db: PodcastDatabase) async throws -> [String] {
        let state = try await db.playQueueState()
        var out: [String] = []
        for id in state.handPicked {
            let guid = try await db.syncRows("SELECT guid FROM episodes WHERE id = ?;", [.int(id)]) {
                String(cString: sqlite3_column_text($0, 0))
            }.first
            out.append(guid ?? "?\(id)")
        }
        return out
    }

    private func assertProjected(_ db: PodcastDatabase, file: StaticString = #filePath, line: UInt = #line) async throws {
        let upNext = try await db.syncUpNextProjectionMismatches()
        XCTAssertEqual(upNext, [], file: file, line: line)
        let episodes = try await db.syncProjectionMismatches()
        XCTAssertEqual(episodes, [], file: file, line: line)
    }

    /// Hands every field of `from` to `to`, as a store would.
    private func deliver(_ records: [SyncRecordKey], from: PodcastDatabase, to: PodcastDatabase) async throws {
        for record in records {
            guard let body = try await from.syncBody(of: record) else { continue }
            try await to.mergeSyncBody(body, whole: false)
            try await to.projectSyncRecords([record])
        }
    }

    func testPlayNextAndLastAreEntriesWithKeysAndTheTableTheirProjection() async throws {
        let db = try await library()
        let a = try await id(db, "a"), b = try await id(db, "b"), c = try await id(db, "c")
        try await db.enqueue(episodeIDs: [a], atFront: false)
        try await db.enqueue(episodeIDs: [b], atFront: false)
        try await db.enqueue(episodeIDs: [c], atFront: true)
        var found = try await picked(db)
        XCTAssertEqual(found, ["c", "a", "b"])
        let fields = try await db.syncFields(of: .upNext)
        XCTAssertEqual(fields[entry("a")]?.value, .bool(true))
        XCTAssertNotNil(fields[order("c")])
        // Play Last on one already there moves it: its key alone, `in` keeps its stamp.
        let inBefore = fields[entry("c")]?.stamp
        try await db.enqueue(episodeIDs: [c], atFront: false)
        found = try await picked(db)
        XCTAssertEqual(found, ["a", "b", "c"])
        let inAfter = try await db.syncField(.upNext, entry("c"))?.stamp
        XCTAssertEqual(inAfter, inBefore)
        // Taken out: `in` false.
        try await db.dequeue(episodeIDs: [a])
        found = try await picked(db)
        XCTAssertEqual(found, ["b", "c"])
        let gone = try await db.syncField(.upNext, entry("a"))?.value
        XCTAssertEqual(gone, .bool(false))
        try await assertProjected(db)
    }

    /// The player's rewrite of what follows the list touches no field: a rewrite of the
    /// hand-picked rows would have stamped every entry anew and undone a removal elsewhere.
    func testThePlayersRewriteStampsNothing() async throws {
        let db = try await library()
        let a = try await id(db, "a"), b = try await id(db, "b"), c = try await id(db, "c"), d = try await id(db, "d")
        try await db.enqueue(episodeIDs: [a, b], atFront: false)
        let before = try await db.allSyncFields()
        let clock = try await db.syncFieldClock().last
        try await db.setQueueFromSource([c, d, a])
        try await db.setQueueFromSource([d])
        let after = try await db.allSyncFields()
        XCTAssertEqual(after, before)
        let clockAfter = try await db.syncFieldClock().last
        XCTAssertEqual(clockAfter, clock)
        let state = try await db.playQueueState()
        XCTAssertEqual(state.episodeIDs, [a, b, d])
        XCTAssertEqual(state.handPickedCount, 2)
        try await assertProjected(db)
    }

    /// A finished episode is hidden, not taken out: unmarked anywhere, it comes back in its
    /// place. Put up next while finished, it is marked unplayed under the add's own stamp.
    func testAFinishedEpisodeIsHiddenAndComesBackWhenUnmarked() async throws {
        let db = try await library()
        let a = try await id(db, "a"), b = try await id(db, "b"), c = try await id(db, "c")
        try await db.enqueue(episodeIDs: [a, b, c], atFront: false)
        try await db.setEpisodePlayed(episodeID: b, isPlayed: true)
        var found = try await picked(db)
        XCTAssertEqual(found, ["a", "c"])
        let still = try await db.syncField(.upNext, entry("b"))?.value
        XCTAssertEqual(still, .bool(true))
        try await assertProjected(db)
        try await db.setEpisodePlayed(episodeID: b, isPlayed: false)
        found = try await picked(db)
        XCTAssertEqual(found, ["a", "b", "c"])
        // Finished, then put up next again: one write, the mark and the entry.
        try await db.setEpisodePlayed(episodeID: c, isPlayed: true)
        try await db.enqueue(episodeIDs: [c], atFront: true)
        found = try await picked(db)
        XCTAssertEqual(found, ["c", "a", "b"])
        let played = try await db.syncField(.episode(feedKey: feedKey, guid: "c"), "played")
        let key = try await db.syncField(.upNext, order("c"))
        XCTAssertEqual(played?.value, .bool(false))
        XCTAssertEqual(played?.stamp, key?.stamp)
        try await assertProjected(db)
    }

    /// A removal on one device and a drag of the same episode on another: the removal stands,
    /// as a move writes the key alone.
    func testARemovalStandsOverAMoveMadeAtTheSameTime() async throws {
        let phone = try await library(device: 1)
        let a = try await id(phone, "a"), b = try await id(phone, "b"), c = try await id(phone, "c")
        try await phone.enqueue(episodeIDs: [a, b, c], atFront: false)
        let laptop = try await library(device: 2)
        try await deliver([.upNext], from: phone, to: laptop)
        var found = try await picked(laptop)
        XCTAssertEqual(found, ["a", "b", "c"])
        // The laptop drags c to the top; the phone takes c out.
        let state = try await laptop.playQueueState()
        let la = state.handPicked
        try await laptop.reorderQueue(to: [la[2], la[0], la[1]], handPicked: 3, moved: [la[2]])
        try await phone.dequeue(episodeIDs: [c])
        try await deliver([.upNext], from: laptop, to: phone)
        try await deliver([.upNext], from: phone, to: laptop)
        found = try await picked(laptop)
        XCTAssertEqual(found, ["a", "b"])
        let onPhone = try await picked(phone)
        XCTAssertEqual(onPhone, ["a", "b"])
        try await assertProjected(phone)
        try await assertProjected(laptop)
    }

    /// A drag gives a new key to what was moved and to nothing else.
    func testADragRekeysOnlyWhatMoved() async throws {
        let db = try await library()
        let a = try await id(db, "a"), b = try await id(db, "b"), c = try await id(db, "c")
        try await db.enqueue(episodeIDs: [a, b, c], atFront: false)
        let before = try await db.syncFields(of: .upNext)
        try await db.reorderQueue(to: [b, a, c], handPicked: 3, moved: [b])
        let after = try await db.syncFields(of: .upNext)
        let found = try await picked(db)
        XCTAssertEqual(found, ["b", "a", "c"])
        XCTAssertNotEqual(after[order("b")], before[order("b")])
        XCTAssertEqual(after[order("a")], before[order("a")])
        XCTAssertEqual(after[order("c")], before[order("c")])
        XCTAssertEqual(after[entry("b")], before[entry("b")])
        try await assertProjected(db)
    }

    /// Clear takes every entry out, a finished one hidden among them too, so nothing comes
    /// back when it is unmarked.
    func testClearTakesTheHiddenOnesOutToo() async throws {
        let db = try await library()
        let a = try await id(db, "a"), b = try await id(db, "b")
        try await db.enqueue(episodeIDs: [a, b], atFront: false)
        try await db.setEpisodePlayed(episodeID: b, isPlayed: true)
        try await db.clearQueue()
        try await db.setEpisodePlayed(episodeID: b, isPlayed: false)
        let found = try await picked(db)
        XCTAssertEqual(found, [])
        try await assertProjected(db)
    }

    /// Played to its end (a play, as stage 2 counts it), an episode is out of Up Next on
    /// every device, written in the play's own stamp.
    func testAPlayTakesItOut() async throws {
        let db = try await library()
        let a = try await id(db, "a"), b = try await id(db, "b")
        try await db.enqueue(episodeIDs: [a, b], atFront: false)
        let stamp = try await db.syncRecordPlay(feedKey: feedKey, guid: "a", position: 0)
        try await db.projectSyncRecords([.episode(feedKey: feedKey, guid: "a")])
        let out = try await db.syncField(.upNext, entry("a"))
        XCTAssertEqual(out?.value, .bool(false))
        XCTAssertEqual(out?.stamp, stamp)
        let found = try await picked(db)
        XCTAssertEqual(found, ["b"])
        try await assertProjected(db)
    }

    /// An entry of a show unfollowed here stays up next: its row stays, as it is up next.
    func testAnEntryOfAShowUnfollowedHereIsDrawnFromItsSnapshot() async throws {
        let db = try await library()
        let a = try await id(db, "a")
        try await db.enqueue(episodeIDs: [a], atFront: false)
        let snap = try await db.syncField(.episode(feedKey: feedKey, guid: "a"), "snap")?.value
        guard case .object? = snap else { return XCTFail("no snapshot written with the add") }
        let showID = try await db.showID(feedURL: feedURL)
        try await db.deleteShow(showID: try XCTUnwrap(showID))
        let state = try await db.playQueueState()
        XCTAssertEqual(state.handPicked, [a])
        let kept = try await db.loadEpisode(episodeID: state.handPicked[0])
        XCTAssertEqual(kept?.previewFeedURL, feedURL, "an episode of a show that isn't followed now")
        XCTAssertEqual(kept?.audioURL, "https://example.com/a.mp3")
        try await assertProjected(db)
        // Another device without the show draws it the same way.
        let other = try PodcastDatabase(preview: ())
        try await other.setSyncDeviceIDForTesting(2)
        try await deliver([.episode(feedKey: feedKey, guid: "a"), .upNext], from: db, to: other)
        let there = try await other.playQueueState()
        XCTAssertEqual(there.handPicked, state.handPicked)
        try await assertProjected(other)
    }

    /// A hand-picked row written outside a projection is refused (debug builds).
    func testAHandPickedRowWrittenOutsideAnOperationIsRefused() async throws {
        let db = try await library()
        let a = try await id(db, "a")
        do {
            try await db.syncRun("INSERT INTO play_queue (episode_id, position, from_source) VALUES (?, 0, 0);", [.int(a)])
            XCTFail("the guard let it through")
        } catch {}
        // The list's part is the player's own.
        try await db.syncRun("INSERT INTO play_queue (episode_id, position, from_source) VALUES (?, 0, 1);", [.int(a)])
    }

    /// A library whose Up Next was picked before this stage keeps it, seeded once.
    func testAnUpNextFromBeforeIsSeeded() async throws {
        let db = try await library()
        let a = try await id(db, "a"), b = try await id(db, "b")
        try await db.syncRun("DELETE FROM sync_v4_control WHERE key = 'seededUpNext';")
        try await db.syncRun("DELETE FROM sync_fields WHERE record = 'upnext';")
        await db.resetSyncUpNextSeededForTesting()
        try await db.syncRun("UPDATE sync_v4_control SET value = 1 WHERE key = 'projecting';")
        try await db.syncRun("INSERT INTO play_queue (episode_id, position, from_source) VALUES (?, 0, 0), (?, 1, 0);", [.int(b), .int(a)])
        try await db.syncRun("UPDATE sync_v4_control SET value = 0 WHERE key = 'projecting';")
        try await db.projectSyncUpNext()
        let found = try await picked(db)
        XCTAssertEqual(found, ["b", "a"])
        let field = try await db.syncField(.upNext, entry("b"))
        XCTAssertEqual(field?.stamp, SyncStamp(hlc: 1, device: 0))
        try await assertProjected(db)
    }
}
