// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

@testable import DeepCutKit
import SQLite3
import XCTest

/// One kind of episode: what is kept of a show that isn't followed is an ordinary row, made
/// when the reader first keeps something of the episode, and kept or let go of by one rule
/// when its show is unfollowed.
final class KeptEpisodeTests: XCTestCase {
    private let feedURL = "https://example.com/kept.xml"
    private var feedKey: String { FeedIdentity.key(for: feedURL) }

    private func parsed(_ guid: String, day: Double) -> ParsedEpisode {
        ParsedEpisode(
            guid: guid, title: "Episode \(guid)", description: "", audioURL: "https://example.com/\(guid).mp3",
            publishedAt: Date(timeIntervalSince1970: 1_700_000_000 + day * 86_400), duration: 600,
            artworkURL: nil, linkURL: nil
        )
    }

    private func feed(_ guids: [String]) -> ParsedFeed {
        ParsedFeed(title: "Kept", author: nil, summary: nil, artworkURL: nil,
                   episodes: guids.enumerated().map { parsed($1, day: Double($0)) })
    }

    private func drawn(_ guid: String, feedURL: String? = nil) -> PodcastEpisode {
        EphemeralPreviewEpisode.make(
            feedURL: feedURL ?? self.feedURL, guid: guid, title: "Episode \(guid)", showTitle: "Kept",
            episodeDescription: "", audioURL: "https://example.com/\(guid).mp3",
            publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 600,
            episodeArtworkURL: nil, showArtworkURL: nil, resumePosition: 0
        )
    }

    private func guids(_ db: PodcastDatabase, _ sql: String) async throws -> [String] {
        try await db.syncRows(sql) { String(cString: sqlite3_column_text($0, 0)) }
    }

    private func assertProjected(_ db: PodcastDatabase, file: StaticString = #filePath, line: UInt = #line) async throws {
        let facts = try await db.syncProjectionMismatches()
        XCTAssertEqual(facts, [], file: file, line: line)
        let lists = try await db.syncListProjectionMismatches()
        XCTAssertEqual(lists, [], file: file, line: line)
        let upNext = try await db.syncUpNextProjectionMismatches()
        XCTAssertEqual(upNext, [], file: file, line: line)
    }

    // MARK: The row is made on first touch

    func testKeepingAnEpisodeDrawnFromAFeedMakesItsRowOnce() async throws {
        let db = try PodcastDatabase(preview: ())
        let episode = drawn("a")
        XCTAssertTrue(episode.isPreview)

        let kept = try await db.keepEpisode(episode)
        XCTAssertGreaterThan(kept.id, 0)
        XCTAssertFalse(kept.isPreview)
        XCTAssertEqual(kept.previewFeedURL, feedURL, "it still says which feed it is of, to open its show's page")
        XCTAssertEqual(kept.title, "Episode a")
        XCTAssertEqual(kept.showTitle, "Kept")

        let again = try await db.keepEpisode(episode)
        XCTAssertEqual(again.id, kept.id)
        let rows = try await guids(db, "SELECT guid FROM episodes;")
        XCTAssertEqual(rows, ["a"])
        let followed = try await db.syncRows("SELECT is_subscribed FROM shows;") { sqlite3_column_int($0, 0) }
        XCTAssertEqual(followed, [0], "one show row, not followed")
        // The library proper doesn't hold it.
        let shows = try await db.loadShows()
        XCTAssertEqual(shows.count, 0)
        let library = try await db.loadEpisodes(EpisodeQuerySpec())
        XCTAssertEqual(library.count, 0)
        // What it is drawn from travels, so a device without the show can draw it.
        let snap = try await db.syncField(.episode(feedKey: feedKey, guid: "a"), "snap")
        XCTAssertNotNil(snap)
        try await assertProjected(db)
    }

    func testABookmarkIsKeptInAnEpisodeOfAShowThatIsntFollowedAndSurvivesBothWays() async throws {
        let db = try PodcastDatabase(preview: ())
        let kept = try await db.keepEpisode(drawn("a"))
        let bookmark = try await db.addEpisodeBookmark(episodeID: kept.id, at: 42, note: "this part")
        XCTAssertEqual(bookmark.time, 42)

        // Following: the same row, a followed show's now, the bookmark with it.
        _ = try await db.upsertFeed(feedURL: feedURL, feed: feed(["a", "b"]))
        try await db.settleListsAfterFollow(feedURL: feedURL)
        let followedRow = try await db.loadEpisode(episodeID: kept.id)
        XCTAssertNil(followedRow?.previewFeedURL)
        var bookmarks = try await db.episodeBookmarks(episodeID: kept.id)
        XCTAssertEqual(bookmarks.map(\.note), ["this part"])

        // Unfollowing: it is kept for its bookmark; the episode nothing holds goes.
        let found = try await db.showID(feedURL: feedURL)
        try await db.deleteShow(showID: try XCTUnwrap(found))
        let rows = try await guids(db, "SELECT guid FROM episodes;")
        XCTAssertEqual(rows, ["a"])
        bookmarks = try await db.episodeBookmarks(episodeID: kept.id)
        XCTAssertEqual(bookmarks.map(\.note), ["this part"])
        let after = try await db.loadEpisode(episodeID: kept.id)
        XCTAssertEqual(after?.previewFeedURL, feedURL)
        XCTAssertEqual(after?.hasBookmarks, true)
        try await assertProjected(db)
    }

    // MARK: Unfollowing keeps what is held

    func testUnfollowingKeepsWhatIsHeldAndLetsGoOfTheRest() async throws {
        let db = try PodcastDatabase(preview: ())
        let showID = try await db.upsertFeed(feedURL: feedURL, feed: feed(["listed", "marked", "noted", "queued", "started", "plain"]))
        func id(_ guid: String) async throws -> Int64 {
            let found = try await db.episodeID(feedURL: feedURL, episodeGUID: guid)
            return try XCTUnwrap(found)
        }
        let listID = try await db.saveEpisodeList(
            title: "Keepers", showID: nil, sort: .asAdded, filter: .all, downloadedOnly: false,
            showHidden: false, searchText: "", randomSeed: nil
        )
        try await db.addEpisodesToList(listID: listID, episodeIDs: [try await id("listed")])
        try await db.setEpisodeSaved(episodeID: try await id("marked"), isSaved: true)
        _ = try await db.addEpisodeBookmark(episodeID: try await id("noted"), at: 10)
        _ = try await db.enqueue(episodeIDs: [try await id("queued")], atFront: false)
        try await db.updateEpisodeProgress(episodeID: try await id("started"), positionSeconds: 30, duration: 600)

        try await db.deleteShow(showID: showID)

        let rows = try await guids(db, "SELECT guid FROM episodes ORDER BY guid;")
        XCTAssertEqual(rows, ["listed", "marked", "noted", "queued"],
                       "one only started in a followed show goes with it, its place cleared by the cut")
        let shows = try await db.loadShows()
        XCTAssertEqual(shows.count, 0, "the show isn't in the library")
        let group = try await db.unfollowedGroupEpisodes().map(\.guid).sorted()
        XCTAssertEqual(group, ["listed", "marked", "noted"], "what Unfollowed Shows offers: held, saved, with a bookmark")
        let members = try await db.unfollowedMembersForTesting(listID: listID).map(\.episode.guid)
        XCTAssertEqual(members, ["listed"])
        let queue = try await db.playQueueState().handPicked
        let queuedID = try await id("queued")
        XCTAssertEqual(queue, [queuedID])
        let marked = try await db.loadEpisode(episodeID: try await id("marked"))
        XCTAssertEqual(marked?.isSaved, true, "a saved mark outlives the unfollow")
        try await assertProjected(db)

        // Followed again: the same rows, and the rest back from the feed.
        let again = try await db.upsertFeed(feedURL: feedURL, feed: feed(["listed", "marked", "noted", "queued", "started", "plain"]))
        try await db.settleListsAfterFollow(feedURL: feedURL)
        XCTAssertEqual(again, showID, "the show's own row, turned on again")
        let all = try await db.loadEpisodes(EpisodeQuerySpec()).count
        XCTAssertEqual(all, 6)
        try await assertProjected(db)
    }

    func testAShowLeftWithNothingKeptHasNoRow() async throws {
        let db = try PodcastDatabase(preview: ())
        let showID = try await db.upsertFeed(feedURL: feedURL, feed: feed(["a", "b"]))
        try await db.deleteShow(showID: showID)
        let shows = try await db.syncRows("SELECT COUNT(*) FROM shows;") { sqlite3_column_int64($0, 0) }
        XCTAssertEqual(shows, [0])
        let episodes = try await db.syncRows("SELECT COUNT(*) FROM episodes;") { sqlite3_column_int64($0, 0) }
        XCTAssertEqual(episodes, [0])
    }

    // MARK: An episode only started

    func testAnEpisodeOnlyStartedIsLetGoOfAfterNinetyDays() async throws {
        let db = try PodcastDatabase(preview: ())
        let kept = try await db.saveAuditionPlaceForTesting(feedURL: feedURL, episode: drawn("a"), position: 120)
        XCTAssertEqual(kept.state.positionSeconds, 120)
        // A new row is passed over for a day, then held while it was heard in the last 90.
        try await db.pruneUnfollowedEpisodes()
        try await db.pruneUnfollowedEpisodes(now: Date().addingTimeInterval(60 * 86_400))
        var rows = try await guids(db, "SELECT guid FROM episodes;")
        XCTAssertEqual(rows, ["a"])
        try await db.pruneUnfollowedEpisodes(now: Date().addingTimeInterval(91 * 86_400))
        rows = try await guids(db, "SELECT guid FROM episodes;")
        XCTAssertEqual(rows, [])
        let shows = try await db.syncRows("SELECT COUNT(*) FROM shows;") { sqlite3_column_int64($0, 0) }
        XCTAssertEqual(shows, [0], "and its show's row with it")
        // Its fields are as they were: a row is this device's to let go of.
        let facts = try await db.syncEpisodeFacts(feedKey: feedKey, guid: "a")
        XCTAssertEqual(facts.position, 120)
    }

    func testASavedEpisodeIsNeverLetGoOf() async throws {
        let db = try PodcastDatabase(preview: ())
        try await db.setSaved([drawn("a")], isSaved: true)
        try await db.pruneUnfollowedEpisodes(now: Date().addingTimeInterval(400 * 86_400))
        let rows = try await guids(db, "SELECT guid FROM episodes;")
        XCTAssertEqual(rows, ["a"])
        // The saved mark taken off, nothing holds it.
        let id = try await db.episodeID(feedURL: feedURL, episodeGUID: "a")
        try await db.setEpisodeSaved(episodeID: try XCTUnwrap(id), isSaved: false)
        try await db.pruneUnfollowedEpisodes(now: Date().addingTimeInterval(400 * 86_400))
        let after = try await guids(db, "SELECT guid FROM episodes;")
        XCTAssertEqual(after, [])
    }

    // MARK: Lists read rows

    func testAListReadsItsEpisodesOfUnfollowedShowsAsItsOtherRows() async throws {
        let db = try PodcastDatabase(preview: ())
        _ = try await db.upsertFeed(feedURL: "https://example.com/in.xml", feed: feed(["in1", "in2"]))
        let listID = try await db.saveEpisodeList(
            title: "Mixed", showID: nil, sort: .asAdded, filter: .all, downloadedOnly: false,
            showHidden: false, searchText: "", randomSeed: nil
        )
        let in1 = try await db.episodeID(feedURL: "https://example.com/in.xml", episodeGUID: "in1")
        _ = try await db.addHeldEpisode(drawn("out1"), feedURL: feedURL, toList: listID, shown: false)
        try await db.addEpisodesToList(listID: listID, episodeIDs: [try XCTUnwrap(in1)])
        _ = try await db.addHeldEpisode(drawn("out2"), feedURL: feedURL, toList: listID, shown: false)

        let lists = try await db.loadEpisodeLists()
        let list = try XCTUnwrap(lists.first { $0.id == listID })
        // A list of the whole library, in the order added: held ones lead, in their places.
        let read = try await db.loadEpisodes(list.querySpec).map(\.guid)
        XCTAssertEqual(Array(read.prefix(3)), ["out1", "in1", "out2"])
        XCTAssertEqual(Set(read), ["out1", "in1", "out2", "in2"], "and the rest of the library after")
        let count = try await db.countEpisodes(list.querySpec)
        XCTAssertEqual(count, 4)
        // Another list of the whole library holds neither.
        let plain = try await db.loadEpisodes(EpisodeQuerySpec()).map(\.guid)
        XCTAssertEqual(Set(plain), ["in1", "in2"])
    }

    func testAListTakesWhatIsKeptOfThePickedUnfollowedShows() async throws {
        let db = try PodcastDatabase(preview: ())
        let other = "https://example.com/other.xml"
        try await db.setSaved([drawn("a"), drawn("x", feedURL: other)], isSaved: true)
        // One only started isn't what the reader kept.
        try await db.saveAuditionPlaceForTesting(feedURL: feedURL, episode: drawn("b"), position: 30)
        let listID = try await db.saveEpisodeList(
            title: "Takes", showID: nil, selectedShowIDs: [], sort: .newestFirst, filter: .all,
            downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil
        )
        func read() async throws -> [String] {
            let lists = try await db.loadEpisodeLists()
            let list = try XCTUnwrap(lists.first { $0.id == listID })
            let count = try await db.countEpisodes(list.querySpec)
            let rows = try await db.loadEpisodes(list.querySpec).map(\.guid).sorted()
            XCTAssertEqual(count, rows.count)
            return rows
        }
        var rows = try await read()
        XCTAssertEqual(rows, [], "limited to no shows, taking none")
        try await db.updateEpisodeListUnfollowedShows(id: listID, keys: [feedKey])
        rows = try await read()
        XCTAssertEqual(rows, ["a"])
        try await db.updateEpisodeListIncludesUnfollowed(id: listID, includes: true)
        rows = try await read()
        XCTAssertEqual(rows, ["a", "x"])
        let offered = try await db.unfollowedShows()
        XCTAssertEqual(offered.map(\.keptCount), [1, 1])
    }

    func testAListOfWhatWasStartedOrSavedReachesEveryShows() async throws {
        let db = try PodcastDatabase(preview: ())
        try await db.setSaved([drawn("a")], isSaved: true)
        try await db.saveAuditionPlaceForTesting(feedURL: feedURL, episode: drawn("b"), position: 30)
        var spec = EpisodeQuerySpec()
        spec.settings.savedOnly = true
        var rows = try await db.loadEpisodes(spec).map(\.guid)
        XCTAssertEqual(rows, ["a"])
        spec.settings.savedOnly = false
        spec.settings.filter = .listened
        rows = try await db.loadEpisodes(spec).map(\.guid)
        XCTAssertEqual(rows, ["b"])
        // Followed Shows Only leaves them out.
        spec.scope.followedOnly = true
        rows = try await db.loadEpisodes(spec).map(\.guid)
        XCTAssertEqual(rows, [])
    }

    // MARK: A member that comes by sync

    func testAMemberOfAShowNotHereGetsItsRowFromItsSnapshot() async throws {
        let one = try PodcastDatabase(preview: ())
        try await one.setSyncDeviceIDForTesting(1)
        let listID = try await one.saveEpisodeList(
            title: "L", showID: nil, sort: .asAdded, filter: .all, downloadedOnly: false,
            showHidden: false, searchText: "", randomSeed: nil
        )
        _ = try await one.addHeldEpisode(drawn("a"), feedURL: feedURL, toList: listID, shown: false)
        let syncIDs = try await one.syncRows("SELECT sync_id FROM episode_lists WHERE id = ?;", [.int(listID)]) {
            String(cString: sqlite3_column_text($0, 0))
        }
        let syncID = try XCTUnwrap(syncIDs.first)

        let two = try PodcastDatabase(preview: ())
        try await two.setSyncDeviceIDForTesting(2)
        for record in [SyncRecordKey.episode(feedKey: feedKey, guid: "a"), .list(syncID: syncID)] {
            let body = try await one.syncBody(of: record)
            try await two.mergeSyncBody(try XCTUnwrap(body), whole: false)
        }
        try await two.projectSyncLists(nil)
        let row = try await two.syncListID(syncID: syncID)
        let members = try await two.unfollowedMembersForTesting(listID: try XCTUnwrap(row))
        XCTAssertEqual(members.map(\.episode.guid), ["a"])
        XCTAssertGreaterThan(try XCTUnwrap(members.first).episode.id, 0)
        XCTAssertEqual(members.first?.episode.audioURL, "https://example.com/a.mp3")
        try await assertProjected(two)
    }

    // MARK: A library from before

    /// The tables an older build made, as it made them.
    static let retiredTablesSQL = """
    CREATE TABLE preview_progress (feed_url TEXT NOT NULL, episode_guid TEXT NOT NULL, position_seconds REAL NOT NULL,
        updated_at REAL NOT NULL, title TEXT, audio_url TEXT, published_at REAL, duration REAL, artwork_url TEXT,
        show_title TEXT, show_artwork_url TEXT, is_played INTEGER NOT NULL DEFAULT 0, is_bookmarked INTEGER,
        feed_key TEXT, PRIMARY KEY (feed_url, episode_guid));
    CREATE TABLE saved_episodes (feed_key TEXT NOT NULL, episode_guid TEXT NOT NULL, feed_url TEXT NOT NULL,
        title TEXT NOT NULL, audio_url TEXT NOT NULL, published_at REAL, duration REAL, artwork_url TEXT,
        show_title TEXT, show_artwork_url TEXT, saved_at REAL NOT NULL, updated_at REAL NOT NULL,
        PRIMARY KEY (feed_key, episode_guid));
    CREATE TABLE episode_list_saved_members (list_id INTEGER NOT NULL, feed_key TEXT NOT NULL,
        episode_guid TEXT NOT NULL, disposition TEXT NOT NULL, position INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (list_id, feed_key, episode_guid));
    CREATE TABLE outside_downloads (episode_id INTEGER PRIMARY KEY, feed_url TEXT NOT NULL, episode_guid TEXT NOT NULL,
        title TEXT NOT NULL, audio_url TEXT NOT NULL, published_at REAL NOT NULL, duration REAL, artwork_url TEXT,
        show_title TEXT, show_artwork_url TEXT, original_audio_url TEXT, local_filename TEXT, downloaded_at REAL,
        byte_count INTEGER);
    CREATE TABLE play_queue_episodes (episode_id INTEGER PRIMARY KEY, feed_url TEXT NOT NULL, episode_guid TEXT NOT NULL,
        title TEXT NOT NULL, audio_url TEXT NOT NULL, published_at REAL NOT NULL, duration REAL, artwork_url TEXT,
        show_title TEXT, show_artwork_url TEXT);
    """

    /// A new library has none of them, and the launch's carry-over leaves none.
    func testANewLibraryHasNoRetiredTables() async throws {
        let db = try PodcastDatabase(preview: ())
        try await db.migrateKeptEpisodesToRows()
        for table in PodcastDatabase.retiredKeptTables {
            let left = try await db.syncRows("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?;", [.text(table)]) { _ in true }
            XCTAssertTrue(left.isEmpty, table)
        }
    }

    func testALibraryFromBeforeIsCarriedOverOnce() async throws {
        let db = try PodcastDatabase(preview: ())
        let listID = try await db.saveEpisodeList(
            title: "Old", showID: nil, sort: .asAdded, filter: .all, downloadedOnly: false,
            showHidden: false, searchText: "", randomSeed: nil
        )
        let key = feedKey
        let heldID = EphemeralPreviewEpisode.identifier(feedURL: feedURL, episodeGUID: "held")
        let loadedID = EphemeralPreviewEpisode.identifier(feedURL: feedURL, episodeGUID: "loaded")
        // As an older build left it: the five tables, and the facts as fields.
        try await db.execute(Self.retiredTablesSQL)
        try await db.execute("""
        INSERT INTO saved_episodes (feed_key, episode_guid, feed_url, title, audio_url, published_at, duration, show_title, saved_at, updated_at)
        VALUES ('\(key)', 'held', '\(feedURL)', 'Held', 'https://example.com/held.mp3', 1700000000, 600, 'Kept', 1, 1);
        INSERT INTO episode_list_saved_members (list_id, feed_key, episode_guid, disposition, position)
        VALUES (\(listID), '\(key)', 'held', 'shown', 0);
        INSERT INTO preview_progress (feed_url, feed_key, episode_guid, position_seconds, updated_at, title, audio_url, published_at, duration, show_title)
        VALUES ('\(feedURL)', '\(key)', 'heard', 0, \(Date().timeIntervalSince1970), 'Heard', 'https://example.com/heard.mp3', 1700000000, 600, 'Kept');
        INSERT INTO outside_downloads (episode_id, feed_url, episode_guid, title, audio_url, published_at, duration, show_title, original_audio_url, local_filename, downloaded_at, byte_count)
        VALUES (\(loadedID), '\(feedURL)', 'loaded', 'Loaded', 'https://example.com/loaded.mp3', 1700000000, 600, 'Kept', 'https://example.com/loaded.mp3', 'outside-1-x.mp3', 1700000100, 5);
        INSERT INTO auto_download_marks (episode_id, skipped) SELECT 0, 0 WHERE 0;
        """)
        try await db.changeSyncEpisode(feedKey: key, guid: "heard", SyncEpisodeChange(position: 90, save: true, lastPlayed: .now))
        let record = try await db.syncRows("SELECT sync_id FROM episode_lists WHERE id = ?;", [.int(listID)]) {
            String(cString: sqlite3_column_text($0, 0))
        }
        let element = PodcastDatabase.syncListElement(feedKey: key, guid: "held")
        _ = try await db.writeSyncFields([
            (PodcastDatabase.SyncFieldRef(.list(syncID: try XCTUnwrap(record.first)), "mem." + element), .value(.string("shown"))),
            (PodcastDatabase.SyncFieldRef(.list(syncID: try XCTUnwrap(record.first)), "ord." + element), .value(.string("5000001")))
        ])
        _ = heldID

        try await db.migrateKeptEpisodesToRows()

        // Carried over, the old tables are gone.
        for table in PodcastDatabase.retiredKeptTables {
            let left = try await db.syncRows("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?;", [.text(table)]) { _ in true }
            XCTAssertTrue(left.isEmpty, table)
        }

        let rows = try await guids(db, "SELECT guid FROM episodes ORDER BY guid;")
        XCTAssertEqual(rows, ["heard", "held", "loaded"])
        let members = try await db.unfollowedMembersForTesting(listID: listID)
        XCTAssertEqual(members.map(\.episode.guid), ["held"])
        XCTAssertEqual(members.first?.isShown, true)
        let heardID = try await db.episodeID(feedURL: feedURL, episodeGUID: "heard")
        let heard = try await db.loadEpisode(episodeID: try XCTUnwrap(heardID))
        XCTAssertEqual(heard?.state.positionSeconds, 90)
        XCTAssertEqual(heard?.isSaved, true)
        let downloadedID = try await db.episodeID(feedURL: feedURL, episodeGUID: "loaded")
        let download = try await db.episodeDownloadRecord(episodeID: try XCTUnwrap(downloadedID))
        XCTAssertEqual(download?.localFilename, "outside-1-x.mp3", "the file where it is, its record the row's")
        try await assertProjected(db)

        // Once: a second run changes nothing.
        let before = try await db.allSyncFields()
        try await db.migrateKeptEpisodesToRows()
        let after = try await db.allSyncFields()
        XCTAssertEqual(before, after)
        let again = try await guids(db, "SELECT guid FROM episodes ORDER BY guid;")
        XCTAssertEqual(again, rows)
    }

    // MARK: Listening

    func testListeningToAKeptEpisodeIsUnderAShowTheLibraryHasNoPageOf() async throws {
        let db = try PodcastDatabase(preview: ())
        let kept = try await db.keepEpisode(drawn("a"))
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        try await db.recordListeningSession(episodeID: kept.id, startedAt: start, endedAt: start.addingTimeInterval(60),
                                            listenedSeconds: 60, wasCompletion: false)

        let samples = try await db.loadListeningSamples(since: nil)
        XCTAssertEqual(samples.count, 1)
        let showID = try XCTUnwrap(samples.first?.showID)
        XCTAssertLessThan(showID, 0, "a negative show id is a show with no page of the library's")
        let titles = try await db.loadKeptShowTitles()
        XCTAssertEqual(titles[showID], "Kept")
        let shows = try await db.loadShowListening()
        XCTAssertEqual(shows.count, 0, "the shows listed are the followed ones")
    }

    // MARK: The reader chooses what an unfollow removes

    /// A show with one episode kept each way: in a list by hand, saved, with a bookmark,
    /// downloaded by hand; and one nothing holds.
    private func marked(_ db: PodcastDatabase) async throws -> (showID: Int64, listID: Int64, syncID: String) {
        let showID = try await db.upsertFeed(feedURL: feedURL, feed: feed(["listed", "marked", "noted", "saved", "plain"]))
        func id(_ guid: String) async throws -> Int64 {
            let found = try await db.episodeID(feedURL: feedURL, episodeGUID: guid)
            return try XCTUnwrap(found)
        }
        let listID = try await db.saveEpisodeList(
            title: "Keepers", showID: nil, sort: .asAdded, filter: .all, downloadedOnly: false,
            showHidden: false, searchText: "", randomSeed: nil
        )
        try await db.addEpisodesToList(listID: listID, episodeIDs: [try await id("listed")])
        try await db.setEpisodeSaved(episodeID: try await id("marked"), isSaved: true)
        _ = try await db.addEpisodeBookmark(episodeID: try await id("noted"), at: 10, note: "here")
        let saved = try await id("saved")
        try await db.saveEpisodeDownload(
            episodeID: saved, originalAudioURL: "https://example.com/saved.mp3",
            localFilename: "test-saved.mp3", downloadedAt: .now, byteCount: 100
        )
        let syncIDs = try await db.syncRows("SELECT sync_id FROM episode_lists WHERE id = ?;", [.int(listID)]) {
            String(cString: sqlite3_column_text($0, 0))
        }
        return (showID, listID, try XCTUnwrap(syncIDs.first))
    }

    func testAnUnfollowSaysWhatItWouldKeep() async throws {
        let db = try PodcastDatabase(preview: ())
        let made = try await marked(db)
        let started = try await db.episodeID(feedURL: feedURL, episodeGUID: "marked")
        try await db.updateEpisodeProgress(episodeID: try XCTUnwrap(started), positionSeconds: 30, duration: 600)
        let holdings = try await db.unfollowHoldings(showID: made.showID)
        XCTAssertEqual(holdings, UnfollowHoldings(listEpisodes: 1, saved: 1, bookmarks: 1, downloads: 1, withProgress: 1))
        XCTAssertFalse(holdings.isEmpty)

        let bare = try PodcastDatabase(preview: ())
        let other = try await bare.upsertFeed(feedURL: feedURL, feed: feed(["a"]))
        let none = try await bare.unfollowHoldings(showID: other)
        XCTAssertTrue(none.isEmpty, "with nothing kept there is nothing to ask")
    }

    func testAnUnfollowRemovesEachKindOnlyWhereChosen() async throws {
        let kinds: [(UnfollowRemoval, String)] = [
            (.listEpisodes, "listed"), (.saved, "marked"), (.bookmarks, "noted"), (.downloads, "saved"),
        ]
        for (kind, gone) in kinds {
            let db = try PodcastDatabase(preview: ())
            let made = try await marked(db)
            let files = try await db.deleteShow(showID: made.showID, removing: kind)
            let rows = try await guids(db, "SELECT guid FROM episodes ORDER BY guid;")
            XCTAssertEqual(rows, ["listed", "marked", "noted", "saved"].filter { $0 != gone }, "removing \(gone)")
            XCTAssertEqual(files, kind == .downloads ? ["test-saved.mp3"] : [], "removing \(gone)")
            try await assertProjected(db)
        }
    }

    func testAnUnfollowRemovingEverythingLeavesNothingAndWritesItForEveryDevice() async throws {
        let db = try PodcastDatabase(preview: ())
        let made = try await marked(db)
        let bookmarks = try await db.syncEpisodeBookmarks(feedKey: feedKey, guid: "noted")
        let bookmarkID = try XCTUnwrap(bookmarks.first?.id)

        // A second device that has what was marked, and not the show.
        let two = try PodcastDatabase(preview: ())
        try await two.setSyncDeviceIDForTesting(2)
        let records: [SyncRecordKey] = ["listed", "marked", "noted"].map { .episode(feedKey: feedKey, guid: $0) } + [.list(syncID: made.syncID)]
        func send() async throws {
            for record in records {
                let body = try await db.syncBody(of: record)
                try await two.mergeSyncBody(try XCTUnwrap(body), whole: false)
            }
            try await two.projectSyncRecords(records)
            try await two.projectSyncLists(nil)
        }
        try await send()
        let had = try await guids(two, "SELECT guid FROM episodes ORDER BY guid;")
        XCTAssertEqual(had, ["listed", "marked", "noted"])

        try await db.deleteShow(showID: made.showID, removing: .everything)

        let rows = try await guids(db, "SELECT guid FROM episodes;")
        XCTAssertEqual(rows, [])
        let shows = try await db.syncRows("SELECT COUNT(*) FROM shows;") { sqlite3_column_int64($0, 0) }
        XCTAssertEqual(shows, [0], "a show left with nothing has no row")
        let save = try await db.syncField(.episode(feedKey: feedKey, guid: "marked"), "saved")
        XCTAssertEqual(save?.value, .bool(false))
        let bookmark = try await db.syncField(.episode(feedKey: feedKey, guid: "noted"), PodcastDatabase.SyncBookmarkField.prefix + bookmarkID)
        XCTAssertEqual(bookmark?.value, .null)
        let member = try await db.syncField(.list(syncID: made.syncID), PodcastDatabase.SyncListField.member + PodcastDatabase.syncListElement(feedKey: feedKey, guid: "listed"))
        XCTAssertEqual(member?.value, .string("none"), "let go, not taken out: nothing says so when the show comes back")
        try await assertProjected(db)

        // The other device: what was removed arrives as removed, and its rows go.
        try await send()
        _ = try await two.pruneUnfollowedEpisodes(now: Date().addingTimeInterval(7 * 86_400))
        let left = try await guids(two, "SELECT guid FROM episodes;")
        XCTAssertEqual(left, [])
        try await assertProjected(two)

        // Followed again, nothing of it comes back marked.
        _ = try await db.upsertFeed(feedURL: feedURL, feed: feed(["listed", "marked", "noted", "saved", "plain"]))
        try await db.settleListsAfterFollow(feedURL: feedURL)
        let again = try await db.loadEpisodes(EpisodeQuerySpec())
        XCTAssertEqual(again.count, 5)
        XCTAssertFalse(again.contains { $0.isSaved || $0.hasBookmarks })
        let members = try await db.syncRows("SELECT COUNT(*) FROM episode_list_members WHERE list_id = ?;", [.int(made.listID)]) {
            sqlite3_column_int64($0, 0)
        }
        XCTAssertEqual(members, [0])
        try await assertProjected(db)
    }

    func testWhatStaysKeepsItsPlaceWhereAskedAndWhatIsRemovedDoesnt() async throws {
        let db = try PodcastDatabase(preview: ())
        let made = try await marked(db)
        for guid in ["listed", "marked"] {
            let id = try await db.episodeID(feedURL: feedURL, episodeGUID: guid)
            try await db.updateEpisodeProgress(episodeID: try XCTUnwrap(id), positionSeconds: 30, duration: 600)
        }
        try await db.deleteShow(showID: made.showID, removing: .listEpisodes, keepingHeldProgress: true)
        let marked = try await db.syncEpisodeFacts(feedKey: feedKey, guid: "marked")
        XCTAssertEqual(marked.position, 30, "a saved episode stays, with its place")
        let listed = try await db.syncEpisodeFacts(feedKey: feedKey, guid: "listed")
        XCTAssertNil(listed.position, "one let go of has no place kept")
        try await assertProjected(db)
    }

    func testFollowingAnotherDevicesUnfollowRemovesOnlyItsOwnDownloads() async throws {
        let db = try PodcastDatabase(preview: ())
        let made = try await marked(db)
        let fields = try await db.syncRows("SELECT COUNT(*) FROM sync_fields WHERE record NOT LIKE 'show%';") { sqlite3_column_int64($0, 0) }
        let files = try await db.deleteShow(showID: made.showID, removing: .everything, followingSync: true)
        XCTAssertEqual(files, ["test-saved.mp3"], "downloads are this device's, which no other device can remove")
        let rows = try await guids(db, "SELECT guid FROM episodes ORDER BY guid;")
        XCTAssertEqual(rows, ["listed", "marked", "noted"], "what the reader removed there of what travels arrives as removed")
        let after = try await db.syncRows("SELECT COUNT(*) FROM sync_fields WHERE record NOT LIKE 'show%';") { sqlite3_column_int64($0, 0) }
        XCTAssertEqual(after, fields, "and it writes no field of an episode or a list")
        let deleted = try await db.recentlyDeletedShows()
        XCTAssertEqual(deleted.map(\.downloads), [1], "the download is in this device's Recently Deleted")
        XCTAssertEqual(deleted.map(\.saved), [0])
    }

    // MARK: Recently Deleted

    func testAnUnfollowKeepsWhatItRemovedInRecentlyDeleted() async throws {
        let db = try PodcastDatabase(preview: ())
        let made = try await marked(db)
        try await db.deleteShow(showID: made.showID, removing: .everything)
        let deleted = try await db.recentlyDeletedShows()
        XCTAssertEqual(deleted.count, 1)
        let entry = try XCTUnwrap(deleted.first)
        XCTAssertEqual(entry.showTitle, "Kept")
        XCTAssertEqual(entry.feedURL, feedURL)
        XCTAssertEqual([entry.listEpisodes, entry.saved, entry.bookmarks, entry.downloads], [1, 1, 1, 1])
        XCTAssertEqual(entry.daysLeft(now: entry.deletedAt), 30)

        // An unfollow that removes nothing keeps an entry too, with nothing in it, so the show
        // can be got back from there.
        let bare = try PodcastDatabase(preview: ())
        let other = try await bare.upsertFeed(feedURL: feedURL, feed: feed(["a"]))
        try await bare.deleteShow(showID: other, removing: .everything)
        let empty = try await bare.recentlyDeletedShows()
        XCTAssertEqual(empty.map { [$0.listEpisodes, $0.saved, $0.bookmarks, $0.downloads] }, [[0, 0, 0, 0]])
    }

    func testRestoringPutsBackWhatAnUnfollowRemoved() async throws {
        let db = try PodcastDatabase(preview: ())
        let made = try await marked(db)
        let markedID = try await db.episodeID(feedURL: feedURL, episodeGUID: "marked")
        try await db.updateEpisodeProgress(episodeID: try XCTUnwrap(markedID), positionSeconds: 30, duration: 600)
        let bookmarksBefore = try await db.syncEpisodeBookmarks(feedKey: feedKey, guid: "noted")
        try await db.deleteShow(showID: made.showID, removing: .everything)
        let gone = try await guids(db, "SELECT guid FROM episodes;")
        XCTAssertEqual(gone, ["marked"], "kept only as started lately, its saved mark gone")

        let entry = try await db.recentlyDeletedShows()
        let restore = try await db.restoreRecentlyDeleted(id: try XCTUnwrap(entry.first?.id))

        let rows = try await guids(db, "SELECT guid FROM episodes ORDER BY guid;")
        XCTAssertEqual(rows, ["listed", "marked", "noted", "saved"], "each drawn again from its snapshot")
        func episode(_ guid: String) async throws -> PodcastEpisode {
            let id = try await db.episodeID(feedURL: feedURL, episodeGUID: guid)
            let found = try await db.loadEpisode(episodeID: try XCTUnwrap(id))
            return try XCTUnwrap(found)
        }
        let saved = try await episode("marked")
        XCTAssertTrue(saved.isSaved)
        XCTAssertEqual(saved.state.positionSeconds, 0, "a restore writes no place: while unfollowed it reads as never started")
        XCTAssertEqual(saved.previewFeedURL, feedURL, "an episode of a show that isn't followed")
        let noted = try await episode("noted")
        let bookmarks = try await db.episodeBookmarks(episodeID: noted.id)
        XCTAssertEqual(bookmarks.map(\.note), ["here"])
        XCTAssertEqual(bookmarks.map(\.id), bookmarksBefore.map(\.id), "the same bookmark, written again")
        let listed = try await episode("listed")
        let members = try await db.syncRows("SELECT episode_id FROM episode_list_members WHERE list_id = ? AND disposition = 'included';",
                                            [.int(made.listID)]) { sqlite3_column_int64($0, 0) }
        XCTAssertEqual(members, [listed.id])
        XCTAssertEqual(restore.listIDs, [made.listID])
        let downloaded = try await episode("saved")
        XCTAssertEqual(restore.episodesToDownload, [downloaded.id], "a download comes back as one to download again")
        XCTAssertEqual(restore.missing, 0)
        let left = try await db.recentlyDeletedShows()
        XCTAssertEqual(left, [], "the entry goes once restored")
        // Written as fields, so the restore travels.
        let save = try await db.syncField(.episode(feedKey: feedKey, guid: "marked"), "saved")
        XCTAssertEqual(save?.value, .bool(true))
        try await assertProjected(db)
        // Following again brings the place back, as an unfollow only hid it.
        _ = try await db.upsertFeed(feedURL: feedURL, feed: feed(["listed", "marked", "noted", "saved", "plain"]))
        let followed = try await episode("marked")
        XCTAssertEqual(followed.state.positionSeconds, 30)
    }

    func testRestoringAfterFollowingAgainPutsMarksOnTheFeedsRows() async throws {
        let db = try PodcastDatabase(preview: ())
        let made = try await marked(db)
        try await db.deleteShow(showID: made.showID, removing: .everything)
        _ = try await db.upsertFeed(feedURL: feedURL, feed: feed(["listed", "marked", "noted", "saved", "plain"]))
        try await db.settleListsAfterFollow(feedURL: feedURL)
        let entry = try await db.recentlyDeletedShows()
        try await db.restoreRecentlyDeleted(id: try XCTUnwrap(entry.first?.id))
        let episodes = try await db.loadEpisodes(EpisodeQuerySpec())
        XCTAssertEqual(episodes.count, 5)
        XCTAssertEqual(episodes.filter(\.isSaved).map(\.guid), ["marked"])
        XCTAssertEqual(episodes.filter(\.hasBookmarks).map(\.guid), ["noted"])
        try await assertProjected(db)
    }

    func testRestoringPassesOverAListDeletedSince() async throws {
        let db = try PodcastDatabase(preview: ())
        let made = try await marked(db)
        try await db.deleteShow(showID: made.showID, removing: .everything)
        try await db.deleteEpisodeList(id: made.listID)
        let entry = try await db.recentlyDeletedShows()
        let restore = try await db.restoreRecentlyDeleted(id: try XCTUnwrap(entry.first?.id))
        XCTAssertEqual(restore.listIDs, [])
        let members = try await db.syncRows("SELECT COUNT(*) FROM episode_list_members;") { sqlite3_column_int64($0, 0) }
        XCTAssertEqual(members, [0])
        // The episode only that list held has nothing to hold it: the launch's prune lets it
        // go after a day, as it does the one waiting to be downloaded again that never was.
        _ = try await db.pruneUnfollowedEpisodes(now: Date().addingTimeInterval(2 * 86_400))
        let rows = try await guids(db, "SELECT guid FROM episodes ORDER BY guid;")
        XCTAssertEqual(rows, ["marked", "noted"])
        try await assertProjected(db)
    }

    func testRecentlyDeletedKeepsAnEntryThirtyDays() async throws {
        let db = try PodcastDatabase(preview: ())
        let made = try await marked(db)
        try await db.deleteShow(showID: made.showID, removing: .saved)
        try await db.purgeRecentlyDeleted(now: Date().addingTimeInterval(29 * 86_400))
        let kept = try await db.recentlyDeletedShows()
        XCTAssertEqual(kept.count, 1)
        try await db.purgeRecentlyDeleted(now: Date().addingTimeInterval(31 * 86_400))
        let purged = try await db.recentlyDeletedShows()
        XCTAssertEqual(purged, [])
    }

    func testAMarkWithNoRowHereIsNotWhatWasKeptWhenItsShowIsFollowed() async throws {
        let db = try PodcastDatabase(preview: ())
        let listID = try await db.saveEpisodeList(
            title: "Takes", showID: nil, sort: .newestFirst, filter: .all, downloadedOnly: false,
            showHidden: false, searchText: "", randomSeed: nil
        )
        try await db.saveEpisodeListShowScope(listID: listID, selectedShowIDs: [])
        try await db.updateEpisodeListIncludesUnfollowed(id: listID, includes: true)
        // A saved mark that came as a field alone: no row here, and nothing to make one from.
        _ = try await db.syncSetSaved(feedKey: feedKey, guid: "a", true)
        let before = try await db.keptEpisodeGUIDs(feedURL: feedURL)
        XCTAssertEqual(before, [])

        _ = try await db.upsertFeed(feedURL: feedURL, feed: feed(["a", "b"]))
        try await db.settleListsAfterFollow(feedURL: feedURL, kept: before)
        let members = try await db.syncRows("SELECT COUNT(*) FROM episode_list_members WHERE list_id = ?;", [.int(listID)]) {
            sqlite3_column_int64($0, 0)
        }
        XCTAssertEqual(members, [0], "the list is given nothing by hand: nothing was kept of the show here")
    }
}
