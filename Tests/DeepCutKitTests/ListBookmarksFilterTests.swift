// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SQLite3
import XCTest
@testable import DeepCutKit

/// Has Bookmarks: a list setting that keeps only the episodes with a bookmark kept in them, saved,
/// synced and backed up as Has Transcript is.
final class ListBookmarksFilterTests: SyncTestHarness {
    private let feedURL = "https://example.com/bookmarks.rss"

    /// A show of four episodes, the first and third with a bookmark.
    private func libraryWithBookmarks() async throws -> PodcastDatabase {
        let db = try PodcastDatabase(preview: ())
        let episodes = (0 ..< 4).map { index in
            ParsedEpisode(
                guid: "m-\(index)", title: "Episode \(index)", description: "",
                audioURL: "https://example.com/m-\(index).mp3",
                publishedAt: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + index * 86_400)),
                duration: 1800, artworkURL: nil
            )
        }
        _ = try await db.upsertFeed(
            feedURL: feedURL,
            feed: ParsedFeed(title: "Bookmarks", author: nil, summary: nil, artworkURL: nil, episodes: episodes)
        )
        for episode in try await db.loadEpisodes(oldestFirst) where ["m-0", "m-2"].contains(episode.guid) {
            _ = try await db.addEpisodeBookmark(episodeID: episode.id, at: 90, note: "here")
        }
        return db
    }

    private var oldestFirst: EpisodeQuerySpec {
        var spec = EpisodeQuerySpec()
        spec.settings.sort = .oldestFirst
        return spec
    }

    private func list(_ db: PodcastDatabase, _ id: Int64) async throws -> EpisodeList {
        let lists = try await db.loadEpisodeLists()
        return try XCTUnwrap(lists.first { $0.id == id })
    }

    func testAQueryWithHasBookmarksKeepsOnlyEpisodesWithOne() async throws {
        let db = try await libraryWithBookmarks()
        let every = try await db.loadEpisodes(oldestFirst)
        XCTAssertEqual(every.map(\.guid), ["m-0", "m-1", "m-2", "m-3"])
        XCTAssertEqual(every.map(\.hasBookmarks), [true, false, true, false], "every row says whether it has one")

        var spec = oldestFirst
        spec.settings.bookmarksOnly = true
        let kept = try await db.loadEpisodes(spec)
        XCTAssertEqual(kept.map(\.guid), ["m-0", "m-2"])
        let count = try await db.countEpisodes(spec)
        XCTAssertEqual(count, 2)
    }

    /// The list follows the bookmarks: an episode's first brings it in, its last going takes it out.
    func testTheListFollowsBookmarksKeptAndRemoved() async throws {
        let db = try await libraryWithBookmarks()
        var spec = oldestFirst
        spec.settings.bookmarksOnly = true
        let every = try await db.loadEpisodes(oldestFirst)
        let second = try XCTUnwrap(every.first { $0.guid == "m-1" })
        let first = try XCTUnwrap(every.first { $0.guid == "m-0" })

        let added = try await db.addEpisodeBookmark(episodeID: second.id, at: 10)
        var kept = try await db.loadEpisodes(spec)
        XCTAssertEqual(kept.map(\.guid), ["m-0", "m-1", "m-2"])

        // Two bookmarks in one episode are still one row.
        _ = try await db.addEpisodeBookmark(episodeID: first.id, at: 300)
        kept = try await db.loadEpisodes(spec)
        XCTAssertEqual(kept.map(\.guid), ["m-0", "m-1", "m-2"])

        try await db.removeEpisodeBookmark(added)
        kept = try await db.loadEpisodes(spec)
        XCTAssertEqual(kept.map(\.guid), ["m-0", "m-2"])
        let one = try await db.loadEpisode(episodeID: second.id)
        XCTAssertEqual(one?.hasBookmarks, false)
    }

    func testHasBookmarksIsSavedReadBackAndChanged() async throws {
        let db = try await libraryWithBookmarks()
        let id = try await db.saveEpisodeList(
            title: "Marked", showID: nil, sort: .oldestFirst, filter: .all,
            downloadedOnly: false, bookmarksOnly: true, showHidden: false, searchText: "", randomSeed: nil
        )
        var saved = try await list(db, id)
        XCTAssertTrue(saved.bookmarksOnly)
        XCTAssertFalse(saved.holdsWholeLibrary, "a list that leaves some out isn't the whole library")
        let rows = try await db.loadEpisodes(saved.querySpec)
        XCTAssertEqual(rows.map(\.guid), ["m-0", "m-2"])

        try await db.updateEpisodeListQuery(
            id: id, sort: .oldestFirst, filter: .all, downloadedOnly: false, bookmarksOnly: false,
            showHidden: false, searchText: "", randomSeed: nil
        )
        saved = try await list(db, id)
        XCTAssertFalse(saved.bookmarksOnly)
        XCTAssertTrue(saved.holdsWholeLibrary)
        let found = try await syncID(db, id)
        let fields = try await db.syncFields(of: .list(syncID: try XCTUnwrap(found)))
        XCTAssertEqual(fields["bookmarks_only"]?.value.intValue, 0, "the setting is the list's field, as its column")
    }

    /// A bookmark can be kept in an episode of a show that isn't followed, and a Has Bookmarks
    /// list holds that episode to the setting as it holds any.
    func testAHeldEpisodeWithABookmarkIsAdmittedByHasBookmarks() async throws {
        let db = try PodcastDatabase(preview: ())
        let held = try await db.keepEpisode(audition("x-0"))
        var spec = EpisodeQuerySpec(onlyEpisodeIDs: [held.id])
        spec.settings.bookmarksOnly = true
        var admitted = try await db.settingsAdmit(spec)
        XCTAssertEqual(admitted, [], "none kept in it yet")
        _ = try await db.addEpisodeBookmark(episodeID: held.id, at: 30, note: "here")
        admitted = try await db.settingsAdmit(spec)
        XCTAssertEqual(admitted, [held.id])
    }

    /// A whole-library Has Bookmarks list holds the bookmarked episodes of unfollowed shows too,
    /// as a Saved list does: it is where a reader looks for everything bookmarked.
    func testAWholeLibraryHasBookmarksListTakesUnfollowedShowsBookmarkedEpisodes() async throws {
        let db = try PodcastDatabase(preview: ())
        let held = try await db.keepEpisode(audition("x-0"))
        _ = try await db.addEpisodeBookmark(episodeID: held.id, at: 30, note: "here")
        var spec = EpisodeQuerySpec()
        spec.settings.bookmarksOnly = true
        let found = try await db.loadEpisodes(spec).map(\.id)
        XCTAssertEqual(found, [held.id])
        spec.scope.followedOnly = true
        let followed = try await db.loadEpisodes(spec)
        XCTAssertEqual(followed, [], "Followed Shows Only still leaves them out")
    }

    func testHasBookmarksTravelsBetweenDevicesBothWays() async throws {
        let a = try await device("a"), b = try await device("b")
        let id = try await a.repository.saveEpisodeList(
            title: "Marked", showID: nil, sort: .newestFirst, filter: .all,
            downloadedOnly: false, bookmarksOnly: true, showHidden: false, searchText: "", randomSeed: nil
        )
        await settle([a, b])
        let foundOnB = try await listID(b, "Marked")
        let onB = try XCTUnwrap(foundOnB)
        var there = try await list(b.database, onB)
        XCTAssertTrue(there.bookmarksOnly)

        try await b.repository.updateEpisodeListQuery(
            id: onB, sort: .newestFirst, filter: .all, downloadedOnly: false, bookmarksOnly: false,
            showHidden: false, searchText: "", randomSeed: nil
        )
        await settle([a, b])
        let here = try await list(a.database, id)
        XCTAssertFalse(here.bookmarksOnly)
        there = try await list(b.database, onB)
        XCTAssertFalse(there.bookmarksOnly)
        let mismatches = try await a.database.syncListProjectionMismatches()
        XCTAssertEqual(mismatches, [])
    }

    func testHasBookmarksIsInABackupOnlyWhenOnAndComesBack() async throws {
        let source = try await libraryWithBookmarks()
        _ = try await source.saveEpisodeList(
            title: "Marked", showID: nil, sort: .newestFirst, filter: .all,
            downloadedOnly: false, bookmarksOnly: true, showHidden: false, searchText: "", randomSeed: nil
        )
        _ = try await source.saveEpisodeList(
            title: "Plain", showID: nil, sort: .newestFirst, filter: .all,
            downloadedOnly: false, savedOnly: true, showHidden: false, searchText: "", randomSeed: nil
        )
        let data = try await PodcastRepository(database: source).exportLibraryListsJSON()
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(text.components(separatedBy: "\"bookmarksOnly\"").count - 1, 1, "written only for the list that has it on")

        let db = try await libraryWithBookmarks()
        _ = try await PodcastRepository(database: db).importLibraryLists(fromJSONData: data)
        let lists = try await db.loadEpisodeLists()
        XCTAssertEqual(lists.first { $0.title == "Marked" }?.bookmarksOnly, true)
        XCTAssertEqual(lists.first { $0.title == "Plain" }?.bookmarksOnly, false)

        // A row from a backup made before the setting reads as off.
        let old = try LibraryListsBackup.makeJSONDecoder().decode(LibraryListsBackup.EpisodeListRow.self, from: Data("""
        {"title": "Old", "sortOption": "newestFirst", "filterOption": "all", "downloadedOnly": false,
         "showHidden": false, "searchText": ""}
        """.utf8))
        XCTAssertNil(old.bookmarksOnly)
    }

    private func syncID(_ db: PodcastDatabase, _ id: Int64) async throws -> String? {
        try await db.syncRows("SELECT sync_id FROM episode_lists WHERE id = ?;", [.int(id)]) {
            Self.text($0, 0)
        }.first
    }
}

/// A bookmark's note is searched with its episode, and is what Search says the episode was
/// found by.
final class BookmarkNoteSearchTests: XCTestCase {
    private func library() async throws -> (PodcastDatabase, PodcastRepository, [PodcastEpisode]) {
        let db = try PodcastDatabase(preview: ())
        let episodes = (0 ..< 3).map { index in
            ParsedEpisode(
                guid: "n-\(index)", title: "Episode \(index)", description: "<p>About gardens and rain.</p>",
                audioURL: "https://example.com/n-\(index).mp3",
                publishedAt: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + index * 86_400)),
                duration: 1800, artworkURL: nil
            )
        }
        _ = try await db.upsertFeed(
            feedURL: "https://example.com/notes.rss",
            feed: ParsedFeed(title: "Notes", author: nil, summary: nil, artworkURL: nil, episodes: episodes)
        )
        try await db.indexAllEpisodesForSearch()
        var spec = EpisodeQuerySpec()
        spec.settings.sort = .oldestFirst
        return (db, PodcastRepository(database: db), try await db.loadEpisodes(spec))
    }

    private func found(_ db: PodcastDatabase, _ words: String) async throws -> [String] {
        var spec = EpisodeQuerySpec()
        spec.settings.sort = .oldestFirst
        spec.findText = words
        return try await db.loadEpisodes(spec).map(\.guid)
    }

    func testAnEpisodeIsFoundByABookmarksNoteAsItIsWrittenChangedAndRemoved() async throws {
        let (db, _, episodes) = try await library()
        let before = try await found(db, "zeppelin")
        XCTAssertEqual(before, [])

        var bookmark = try await db.addEpisodeBookmark(episodeID: episodes[1].id, at: 120, note: "the zeppelin story starts")
        let noted = try await found(db, "zeppelin")
        XCTAssertEqual(noted, ["n-1"], "found with no wait for an indexing pass")
        let withTitle = try await found(db, "episode zeppelin")
        XCTAssertEqual(withTitle, ["n-1"], "a word of the title and a word of the note together")

        bookmark.note = "the airship story starts"
        try await db.updateEpisodeBookmark(bookmark)
        let changedOld = try await found(db, "zeppelin")
        XCTAssertEqual(changedOld, [])
        let changedNew = try await found(db, "airship")
        XCTAssertEqual(changedNew, ["n-1"])

        try await db.removeEpisodeBookmark(bookmark)
        let gone = try await found(db, "airship")
        XCTAssertEqual(gone, [])
        let publishers = try await found(db, "gardens")
        XCTAssertEqual(publishers.count, 3, "the publisher's notes are still searched")
    }

    func testSearchSaysTheBookmarksNoteItFoundAnEpisodeBy() async throws {
        let (db, repository, episodes) = try await library()
        _ = try await db.addEpisodeBookmark(episodeID: episodes[0].id, at: 30)
        _ = try await db.addEpisodeBookmark(episodeID: episodes[0].id, at: 60, note: "rain on the tin roof")

        // The reader's note is said before the publisher's notes, which hold the word too.
        let lines = try await repository.searchMatchLines(text: "rain", for: episodes)
        XCTAssertEqual(lines.notes[episodes[0].id], "rain on the tin roof")
        XCTAssertEqual(lines.notes[episodes[1].id], "About gardens and rain.")
    }
}
