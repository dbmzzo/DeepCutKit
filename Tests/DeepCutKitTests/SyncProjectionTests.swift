// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SQLite3
import XCTest
@testable import DeepCutKit

/// the episode facts are written as fields and the library's tables are
/// their projections. Each test ends with the projection check (the tables rebuilt from the
/// fields match what is there).
final class SyncProjectionTests: XCTestCase {
    private let feedURL = "https://example.com/feed.rss"

    private func episode(_ guid: String, duration: TimeInterval? = 100) -> ParsedEpisode {
        ParsedEpisode(guid: guid, title: guid, description: "", audioURL: "https://example.com/\(guid).mp3",
                      publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: duration, artworkURL: nil)
    }

    private func feed(_ guids: [String]) -> ParsedFeed {
        ParsedFeed(title: "Show", author: nil, summary: nil, artworkURL: nil, episodes: guids.map { episode($0) })
    }

    private func library(_ guids: [String] = ["a", "b", "c"]) async throws -> PodcastDatabase {
        let db = try PodcastDatabase(preview: ())
        _ = try await db.upsertFeed(feedURL: feedURL, feed: feed(guids))
        return db
    }

    private func id(_ db: PodcastDatabase, _ guid: String) async throws -> Int64 {
        let found = try await db.episodeID(feedURL: feedURL, episodeGUID: guid)
        return try XCTUnwrap(found)
    }

    private func assertProjected(_ db: PodcastDatabase, file: StaticString = #filePath, line: UInt = #line) async throws {
        let mismatches = try await db.syncProjectionMismatches()
        XCTAssertEqual(mismatches, [], file: file, line: line)
    }

    func testEveryWriteOfAnEpisodesFactsIsAFieldAndItsProjection() async throws {
        let db = try await library()
        let a = try await id(db, "a")
        let key = FeedIdentity.key(for: feedURL)

        try await db.updateEpisodeProgress(episodeID: a, positionSeconds: 30, duration: 100)
        var state = try await db.listenState(forEpisodeID: a)
        XCTAssertEqual(state?.positionSeconds, 30)
        XCTAssertNotNil(state?.lastPlayedAt)
        let position = try await db.syncEpisodeFacts(feedKey: key, guid: "a").position
        XCTAssertEqual(position, 30)
        try await assertProjected(db)

        try await db.setEpisodePlayed(episodeID: a, isPlayed: true)
        state = try await db.listenState(forEpisodeID: a)
        XCTAssertEqual(state?.isPlayed, true)
        XCTAssertEqual(state?.positionSeconds, 0)
        try await assertProjected(db)

        try await db.setEpisodePlayed(episodeID: a, isPlayed: false)
        try await db.markEpisodeCompleted(episodeID: a)
        try await db.markEpisodeCompleted(episodeID: a)
        state = try await db.listenState(forEpisodeID: a)
        XCTAssertEqual(state?.playCount, 2)
        try await assertProjected(db)

        try await db.setEpisodeSaved(episodeID: a, isSaved: true)
        try await db.setEpisodeHidden(episodeID: a, isHidden: true)
        let favorites = try await db.syncRows("SELECT is_saved FROM episodes WHERE id = ?;", [.int(a)]) { sqlite3_column_int($0, 0) }
        XCTAssertEqual(favorites, [1])
        let hidden = try await db.syncRows("SELECT COUNT(*) FROM hidden_episodes WHERE episode_id = ?;", [.int(a)]) { sqlite3_column_int($0, 0) }
        XCTAssertEqual(hidden, [1])
        try await assertProjected(db)

        // An Undo puts a state back as it was, its count included.
        let before = EpisodeListenState(positionSeconds: 12, isPlayed: false, playCount: 0, lastPlayedAt: nil)
        try await db.restoreListenStates([a: before])
        state = try await db.listenState(forEpisodeID: a)
        XCTAssertEqual(state?.positionSeconds, 12)
        XCTAssertEqual(state?.playCount, 0)
        XCTAssertEqual(state?.isPlayed, false)
        try await assertProjected(db)

        try await db.resetEpisodeState(episodeID: a)
        state = try await db.listenState(forEpisodeID: a)
        XCTAssertNil(state)
        try await db.setEpisodeHidden(episodeID: a, isHidden: false)
        try await assertProjected(db)
    }

    func testAWriteOutsideAProjectionIsRefused() async throws {
        let db = try await library()
        let a = try await id(db, "a")
        for sql in [
            "INSERT INTO listen_states (episode_id, position_seconds, is_played, play_count) VALUES (\(a), 0, 1, 0);",
            "UPDATE episodes SET is_saved = 1 WHERE id = \(a);",
            "INSERT INTO hidden_episodes (episode_id, hidden_at) VALUES (\(a), 0);",
            // When it was last heard syncs: a projection's too.
            "INSERT INTO listen_states (episode_id, last_played_at) VALUES (\(a), 5);"
        ] {
            do {
                try await db.execute(sql)
                XCTFail("written outside a projection: \(sql)")
            } catch {}
        }
        // This device's own columns are its to write.
        try await db.execute("INSERT INTO hidden_episodes (episode_id, hidden_at) SELECT \(a), 5 WHERE 0;")
        try await assertProjected(db)
    }

    func testTheLaunchRepairsFinishThroughTheFields() async throws {
        let db = try await library(["stuck", "near", "midway"])
        let stuck = try await id(db, "stuck"), near = try await id(db, "near"), midway = try await id(db, "midway")
        for (episode, position) in [(stuck, 99.0), (near, 96.0), (midway, 50.0)] {
            try await db.saveListenState(EpisodeListenState(positionSeconds: position, isPlayed: false, playCount: 2, lastPlayedAt: nil),
                                         forEpisodeID: episode)
        }
        try await db.repairListenStatesAtLaunch()
        let s = try await db.listenState(forEpisodeID: stuck)
        let n = try await db.listenState(forEpisodeID: near)
        let m = try await db.listenState(forEpisodeID: midway)
        XCTAssertEqual(s?.isPlayed, true); XCTAssertEqual(s?.positionSeconds, 0); XCTAssertEqual(s?.playCount, 2)
        XCTAssertEqual(n?.isPlayed, true); XCTAssertEqual(n?.positionSeconds, 0); XCTAssertEqual(n?.playCount, 3)
        XCTAssertEqual(m?.isPlayed, false); XCTAssertEqual(m?.positionSeconds, 50)
        try await assertProjected(db)
    }

    func testAnAuditionCarriesOntoTheFollowAndTheUnfollowCutsIt() async throws {
        let db = try PodcastDatabase(preview: ())
        let key = FeedIdentity.key(for: feedURL)
        let auditioned = PodcastEpisode(id: -1, showID: -1, guid: "a", title: "a", showTitle: "Show", episodeDescription: "",
                                        audioURL: "https://example.com/a.mp3", publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
                                        duration: 100, state: .empty, isHidden: false, isSaved: false,
                                        previewFeedURL: feedURL)
        try await db.saveAuditionPlaceForTesting(feedURL: feedURL, episode: auditioned, position: 40)
        try await db.setPreviewSaved(feedURL: feedURL, episode: auditioned, isSaved: true)
        try await assertProjected(db)

        let showID = try await db.upsertFeed(feedURL: feedURL, feed: feed(["a", "b"]))
        let a = try await id(db, "a")
        let state = try await db.listenState(forEpisodeID: a)
        XCTAssertEqual(state?.positionSeconds, 40)
        let followed = try await db.syncIsFollowed(feedKey: key)
        XCTAssertTrue(followed)
        let favorites = try await db.syncRows("SELECT is_saved FROM episodes WHERE id = ?;", [.int(a)]) { sqlite3_column_int($0, 0) }
        XCTAssertEqual(favorites, [1])
        try await assertProjected(db)

        try await db.deleteShow(showID: showID)
        let stillFollowed = try await db.syncIsFollowed(feedKey: key)
        XCTAssertFalse(stillFollowed)
        let cut = try await db.syncEpisodeFacts(feedKey: key, guid: "a")
        XCTAssertNil(cut.position)
        XCTAssertTrue(cut.isSaved, "what the reader marked outlives the follow")
        XCTAssertNotNil(cut.lastPlayed, "when it was heard outlives the follow, as play counts do")

        // Followed again: what the unfollow hid shows again.
        _ = try await db.upsertFeed(feedURL: feedURL, feed: feed(["a", "b"]))
        let again = try await id(db, "a")
        let fresh = try await db.listenState(forEpisodeID: again)
        XCTAssertEqual(fresh?.positionSeconds, 40)
        XCTAssertEqual(fresh?.isPlayed, false)
        XCTAssertEqual(fresh?.lastPlayedAt.map { $0.timeIntervalSince1970 }, cut.lastPlayed)
        try await assertProjected(db)
    }

    func testALibraryFromBeforeTheStageKeepsWhatItHad() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "SyncProjection-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "library.sqlite")
        var db: PodcastDatabase? = try PodcastDatabase(at: file)
        _ = try await db!.upsertFeed(feedURL: feedURL, feed: feed(["a", "b"]))
        let a = try await id(db!, "a")
        // As an older build left it: rows written directly, and no fields.
        try await db!.execute("UPDATE sync_v4_control SET value = 1 WHERE key = 'projecting';")
        try await db!.execute("INSERT INTO sync_v4_control (key, value) VALUES ('projecting', 1) ON CONFLICT(key) DO UPDATE SET value = 1;")
        try await db!.execute("INSERT INTO listen_states (episode_id, position_seconds, is_played, play_count) VALUES (\(a), 0, 1, 3);")
        try await db!.execute("UPDATE episodes SET is_saved = 1 WHERE id = \(a);")
        try await db!.execute("UPDATE sync_v4_control SET value = 0 WHERE key = 'projecting';")
        try await db!.execute("DELETE FROM sync_fields; DELETE FROM sync_v4_control WHERE key = 'seeded';")
        db = nil

        let reopened = try PodcastDatabase(at: file)
        try await assertProjected(reopened)
        // A later write of one fact leaves the others as they were.
        try await reopened.setEpisodeHidden(episodeID: a, isHidden: true)
        let state = try await reopened.listenState(forEpisodeID: a)
        XCTAssertEqual(state?.isPlayed, true)
        XCTAssertEqual(state?.playCount, 3)
        try await reopened.markEpisodeCompleted(episodeID: a)
        let counted = try await reopened.listenState(forEpisodeID: a)
        XCTAssertEqual(counted?.playCount, 4)
        try await assertProjected(reopened)
    }

    /// Stage 6 (found by the app's two-device stress test): Clear Progress on a device whose
    /// plays were counted on another can't take that device's count below 0, so the sum stays;
    /// it deleted the row all the same, and the table read no plays while the fields read two.
    /// The row now keeps what the fields say; only the last-played time, this device's own, goes.
    func testClearProgressOfPlaysCountedElsewhereLeavesTheTableAsTheFieldsSay() async throws {
        let phone = try await library()
        let tablet = try await library()
        var state = EpisodeListenState.empty
        state.playCount = 2
        state.lastPlayedAt = Date()
        try await phone.saveListenState(state, forEpisodeID: try await id(phone, "a"))
        try await tablet.takeSyncBodies(try await phone.unsentSyncBodies())
        let a = try await id(tablet, "a")
        let before = try await tablet.listenState(forEpisodeID: a)?.playCount
        XCTAssertEqual(before, 2)

        try await tablet.resetEpisodeState(episodeID: a)
        try await assertProjected(tablet)
        let after = try await tablet.listenState(forEpisodeID: a)
        XCTAssertEqual(after?.playCount ?? 0, 2, "another device's plays are its own count")
        XCTAssertNil(after?.lastPlayedAt)
    }

    /// A field that can't be read is no word on the follow: it must never read as an
    /// unfollow, which would delete the show here and on every device.
    func testAnUnreadableFollowFieldLeavesTheShowFollowed() async throws {
        let db = try await library()
        try await db.syncRun("UPDATE sync_fields SET value = '\"maybe\"', hlc = hlc + 1 WHERE field = 'sub';")
        let changes = try await db.syncFollowChanges()
        XCTAssertEqual(changes.unfollow, [])
        XCTAssertTrue(changes.follow.isEmpty)
    }

    /// The same for a list whose `live` field can't be read: it is kept as it is.
    func testAnUnreadableLiveFieldLeavesTheListInPlace() async throws {
        let db = try await library()
        let id = try await db.saveEpisodeList(title: "Mine", showID: nil, sort: .newestFirst, filter: .all,
                                              downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil)
        try await db.syncRun("UPDATE sync_fields SET value = '\"maybe\"', hlc = hlc + 1 WHERE field = 'live' AND record LIKE 'list%';")
        try await db.projectSyncLists(nil)
        let lists = try await db.loadEpisodeLists()
        XCTAssertTrue(lists.contains { $0.id == id })
    }
}
