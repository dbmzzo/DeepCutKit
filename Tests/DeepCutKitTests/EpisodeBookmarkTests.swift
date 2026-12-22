// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SQLite3
import XCTest
@testable import DeepCutKit

/// Bookmarks: each a `bookmark.<id>` field of its episode's record, read under the show's cut and
/// projected into `episode_bookmarks`.
final class EpisodeBookmarkTests: XCTestCase {
    private let feedURL = "https://example.com/bookmarks.rss"
    private var feedKey: String { FeedIdentity.key(for: feedURL) }

    private func feed() -> ParsedFeed {
        ParsedFeed(title: "Show", author: nil, summary: nil, artworkURL: nil, episodes: ["a", "b"].map {
            ParsedEpisode(guid: $0, title: $0, description: "", audioURL: "https://example.com/\($0).mp3",
                          publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 3_600, artworkURL: nil)
        })
    }

    private func library(device: Int64 = 1) async throws -> PodcastDatabase {
        let db = try PodcastDatabase(preview: ())
        try await db.setSyncDeviceIDForTesting(device)
        _ = try await db.upsertFeed(feedURL: feedURL, feed: feed())
        return db
    }

    private func id(_ db: PodcastDatabase, _ guid: String = "a") async throws -> Int64 {
        let found = try await db.episodeID(feedURL: feedURL, episodeGUID: guid)
        return try XCTUnwrap(found)
    }

    private func assertProjected(_ db: PodcastDatabase, file: StaticString = #filePath, line: UInt = #line) async throws {
        let mismatches = try await db.syncProjectionMismatches()
        XCTAssertEqual(mismatches, [], file: file, line: line)
    }

    /// Hands the show's and its episodes' records of `from` to `to`, as a store would.
    private func deliver(_ from: PodcastDatabase, to: PodcastDatabase) async throws {
        let records = try await from.allSyncFields(kind: "ep").keys.filter { $0.parts.first == feedKey }
            + [SyncRecordKey.show(feedKey: feedKey)]
        for record in records {
            guard let body = try await from.syncBody(of: record) else { continue }
            try await to.mergeSyncBody(body, whole: false)
            try await to.projectSyncRecords([record])
        }
    }

    private func notes(_ db: PodcastDatabase, _ guid: String = "a") async throws -> [String] {
        try await db.episodeBookmarks(episodeID: try await id(db, guid)).map(\.note)
    }

    func testABookmarkIsAFieldAndItsRowTheProjection() async throws {
        let db = try await library()
        let a = try await id(db)
        let bookmark = try await db.addEpisodeBookmark(episodeID: a, at: 1_930.25, note: "  the good bit  ")
        XCTAssertEqual(bookmark.note, "the good bit")
        XCTAssertEqual(bookmark.id.count, 12)
        let field = try await db.syncField(.episode(feedKey: feedKey, guid: "a"), "bookmark." + bookmark.id)
        XCTAssertEqual(field?.value, .object(["t": .double(1_930.25), "n": .string("the good bit")]))
        var bookmarks = try await db.episodeBookmarks(episodeID: a)
        XCTAssertEqual(bookmarks, [bookmark])
        try await assertProjected(db)

        // No note: no `n`.
        let quiet = try await db.addEpisodeBookmark(episodeID: a, at: 10)
        let quietField = try await db.syncField(.episode(feedKey: feedKey, guid: "a"), "bookmark." + quiet.id)
        XCTAssertEqual(quietField?.value, .object(["t": .int(10)]))
        bookmarks = try await db.episodeBookmarks(episodeID: a)
        XCTAssertEqual(bookmarks.map(\.id), [quiet.id, bookmark.id], "in time order")

        var edited = bookmark
        edited.note = "better"
        try await db.updateEpisodeBookmark(edited)
        bookmarks = try await db.episodeBookmarks(episodeID: a)
        XCTAssertEqual(bookmarks.last?.note, "better")
        try await assertProjected(db)

        try await db.removeEpisodeBookmark(edited)
        bookmarks = try await db.episodeBookmarks(episodeID: a)
        XCTAssertEqual(bookmarks, [quiet])
        let removed = try await db.syncField(.episode(feedKey: feedKey, guid: "a"), "bookmark." + bookmark.id)
        XCTAssertEqual(removed?.value, .null, "a removal is a field")
        try await assertProjected(db)

        // An edit of it now changes nothing; an Undo brings it back under the same id.
        let editedGone = try await db.updateEpisodeBookmark(edited)
        XCTAssertFalse(editedGone)
        try await db.restoreEpisodeBookmark(edited)
        bookmarks = try await db.episodeBookmarks(episodeID: a)
        XCTAssertEqual(bookmarks.map(\.id), [quiet.id, bookmark.id])
        try await assertProjected(db)

        // The row goes with its episode's.
        let other = try await db.episodeBookmarks(episodeID: try await id(db, "b"))
        XCTAssertEqual(other, [])
    }

    func testABookmarkWrittenOutsideAProjectionIsRefused() async throws {
        let db = try await library()
        let a = try await id(db)
        let bookmark = try await db.addEpisodeBookmark(episodeID: a, at: 5)
        for sql in [
            "INSERT INTO episode_bookmarks (episode_id, bookmark_id, time_seconds, note) VALUES (\(a), 'x', 1, '');",
            "UPDATE episode_bookmarks SET note = 'y' WHERE bookmark_id = '\(bookmark.id)';"
        ] {
            do {
                try await db.execute(sql)
                XCTFail("written outside a projection: \(sql)")
            } catch {}
        }
        try await assertProjected(db)
    }

    func testAnAuditionKeepsNoBookmarks() async throws {
        let db = try await library()
        do {
            _ = try await db.addEpisodeBookmark(episodeID: -4, at: 5)
            XCTFail("an audition took a bookmark")
        } catch let error as EpisodeBookmarkError {
            XCTAssertEqual(error, .notInLibrary)
        }
    }

    func testTwoDevicesEachAddingABookmarkKeepBoth() async throws {
        let one = try await library(device: 1)
        let two = try await library(device: 2)
        _ = try await one.addEpisodeBookmark(episodeID: try await id(one), at: 100, note: "one")
        _ = try await two.addEpisodeBookmark(episodeID: try await id(two), at: 200, note: "two")
        try await deliver(one, to: two)
        try await deliver(two, to: one)
        let first = try await notes(one), second = try await notes(two)
        XCTAssertEqual(first, ["one", "two"])
        XCTAssertEqual(second, ["one", "two"])
        try await assertProjected(one)
        try await assertProjected(two)
    }

    func testARemovalWinsOverAnOlderEditElsewhere() async throws {
        let one = try await library(device: 1)
        let two = try await library(device: 2)
        let bookmark = try await one.addEpisodeBookmark(episodeID: try await id(one), at: 100, note: "first")
        try await deliver(one, to: two)

        // The edit on two is the older; neither has seen the other's.
        try await two.setSyncFieldNowForTesting(1_900_000_000_000)
        var edited = EpisodeBookmark(id: bookmark.id, episodeID: try await id(two), time: 100, note: "edited")
        try await two.updateEpisodeBookmark(edited)
        try await one.setSyncFieldNowForTesting(1_900_000_060_000)
        try await one.removeEpisodeBookmark(bookmark)

        try await deliver(two, to: one)
        try await deliver(one, to: two)
        let first = try await notes(one), second = try await notes(two)
        XCTAssertEqual(first, [])
        XCTAssertEqual(second, [])

        // And an Undo later than the removal brings it back everywhere.
        try await two.setSyncFieldNowForTesting(1_900_000_120_000)
        edited.note = "again"
        try await two.restoreEpisodeBookmark(edited)
        try await deliver(two, to: one)
        let again = try await notes(one)
        XCTAssertEqual(again, ["again"])
        try await assertProjected(one)
        try await assertProjected(two)
    }

    /// A bookmark outlives its show's follow, as a saved mark does: the episode it is kept
    /// in stays as a row of a show that isn't followed, on this device and on the others.
    func testABookmarkOutlivesAnUnfollowAndAFollowAgain() async throws {
        let one = try await library(device: 1)
        let two = try await library(device: 2)
        _ = try await one.addEpisodeBookmark(episodeID: try await id(one), at: 100, note: "before")
        try await deliver(one, to: two)
        var held = try await notes(two)
        XCTAssertEqual(held, ["before"])

        let found = try await one.showID(feedURL: feedURL)
        let showID = try XCTUnwrap(found)
        try await one.deleteShow(showID: showID)
        let read = try await one.syncEpisodeBookmarks(feedKey: feedKey, guid: "a").map(\.note)
        XCTAssertEqual(read, ["before"], "the cut doesn't reach bookmarks")
        // Its episode is kept, the same row, of a show that isn't followed now.
        let kept = try await one.unfollowedGroupEpisodes()
        XCTAssertEqual(kept.map(\.guid), ["a"])
        XCTAssertEqual(kept.first?.hasBookmarks, true)
        var mine = try await notes(one)
        XCTAssertEqual(mine, ["before"])

        // The unfollow, taken elsewhere, leaves them there too.
        try await deliver(one, to: two)
        held = try await notes(two)
        XCTAssertEqual(held, ["before"])
        try await assertProjected(two)

        // A bookmark can be kept in it while its show isn't followed.
        _ = try await one.addEpisodeBookmark(episodeID: try XCTUnwrap(kept.first).id, at: 200, note: "between")
        mine = try await notes(one)
        XCTAssertEqual(mine, ["before", "between"])

        // Followed again, they are all still there, and one kept since joins them.
        _ = try await one.upsertFeed(feedURL: feedURL, feed: feed())
        mine = try await notes(one)
        XCTAssertEqual(mine, ["before", "between"])
        _ = try await one.addEpisodeBookmark(episodeID: try await id(one), at: 300, note: "after")
        mine = try await notes(one)
        XCTAssertEqual(mine, ["before", "between", "after"])
        try await deliver(one, to: two)
        held = try await notes(two)
        XCTAssertEqual(held, ["before", "between", "after"])
        try await assertProjected(one)
        try await assertProjected(two)
    }

    func testAnEpisodeTakesAtMostTwoHundredNewBookmarksAndANoteIsCut() async throws {
        let db = try await library()
        let a = try await id(db)
        for second in 0..<EpisodeBookmark.perEpisodeLimit {
            _ = try await db.addEpisodeBookmark(episodeID: a, at: Double(second))
        }
        do {
            _ = try await db.addEpisodeBookmark(episodeID: a, at: 999)
            XCTFail("a bookmark past the limit was kept")
        } catch let error as EpisodeBookmarkError {
            XCTAssertEqual(error, .full)
        }
        var bookmarks = try await db.episodeBookmarks(episodeID: a)
        XCTAssertEqual(bookmarks.count, EpisodeBookmark.perEpisodeLimit)

        // One removed makes room; the one put there has its note cut at the limit.
        let gone = bookmarks[0]
        try await db.removeEpisodeBookmark(gone)
        let long = try await db.addEpisodeBookmark(episodeID: a, at: 1_000, note: String(repeating: "x", count: 1_200))
        XCTAssertEqual(EpisodeBookmark.noteLimit, 1_000)
        XCTAssertEqual(long.note.count, EpisodeBookmark.noteLimit)

        // The Undo of the removal is never refused; the read keeps to the first 200 by time.
        try await db.restoreEpisodeBookmark(gone)
        bookmarks = try await db.episodeBookmarks(episodeID: a)
        XCTAssertEqual(bookmarks.count, EpisodeBookmark.perEpisodeLimit)
        XCTAssertEqual(bookmarks.first?.id, gone.id)
        XCTAssertFalse(bookmarks.contains { $0.id == long.id }, "the 201st by time isn't read")
        let every = try await db.episodeBookmarks(episodeID: a, limit: nil)
        XCTAssertEqual(every.count, EpisodeBookmark.perEpisodeLimit + 1)
        try await assertProjected(db)
    }

    /// Two devices each keeping 200 before they meet both hold 400; each reads 200, and
    /// an Undo of a removal is still kept.
    func testTwoDevicesOverTheCapReadTwoHundredAndUndoIsKept() async throws {
        let one = try await library(device: 1)
        let two = try await library(device: 2)
        for second in 0..<EpisodeBookmark.perEpisodeLimit {
            _ = try await one.addEpisodeBookmark(episodeID: try await id(one), at: Double(second))
            _ = try await two.addEpisodeBookmark(episodeID: try await id(two), at: Double(second) + 0.5)
        }
        try await deliver(one, to: two)
        try await deliver(two, to: one)
        let bookmarks = try await one.episodeBookmarks(episodeID: try await id(one))
        XCTAssertEqual(bookmarks.count, EpisodeBookmark.perEpisodeLimit)
        XCTAssertEqual(bookmarks.last?.time, 99.5, "the first 200 by time")
        let gone = bookmarks[0]
        try await one.removeEpisodeBookmark(gone)
        try await one.restoreEpisodeBookmark(gone)
        let back = try await one.episodeBookmarks(episodeID: try await id(one))
        XCTAssertEqual(back.first?.id, gone.id)
        try await assertProjected(one)
    }

    /// A note committed after its bookmark was deleted (the field losing focus as the row's
    /// Delete lands) doesn't bring the bookmark back.
    func testANotesWriteNeverBringsBackADeletedBookmark() async throws {
        let db = try await library()
        let a = try await id(db)
        var bookmark = try await db.addEpisodeBookmark(episodeID: a, at: 10, note: "first")
        try await db.removeEpisodeBookmark(bookmark)
        bookmark.note = "typed while it went"
        let edited = try await db.updateEpisodeBookmark(bookmark)
        XCTAssertFalse(edited)
        let left = try await db.episodeBookmarks(episodeID: a)
        XCTAssertEqual(left, [])
        let field = try await db.syncField(.episode(feedKey: feedKey, guid: "a"), "bookmark." + bookmark.id)
        XCTAssertEqual(field?.value, .null)
    }

    /// A second save in the same second is the bookmark already there; a note given then is
    /// given to it where it had none, and another note makes a bookmark of its own.
    func testASecondSaveInTheSameSecondIsTheBookmarkAlreadyThere() async throws {
        let db = try await library()
        let a = try await id(db)
        let first = try await db.saveEpisodeBookmark(episodeID: a, at: 291.2)
        XCTAssertTrue(first.isNew)
        for _ in 0..<10 {
            let again = try await db.saveEpisodeBookmark(episodeID: a, at: 291.7)
            XCTAssertEqual(again.bookmark.id, first.bookmark.id)
            XCTAssertFalse(again.isNew)
            XCTAssertEqual(again.previous, again.bookmark)
        }
        let noted = try await db.saveEpisodeBookmark(episodeID: a, at: 291.9, note: "a line")
        XCTAssertEqual(noted.bookmark.id, first.bookmark.id)
        XCTAssertEqual(noted.bookmark.note, "a line")
        XCTAssertEqual(noted.previous?.note, "")
        let sameLine = try await db.saveEpisodeBookmark(episodeID: a, at: 291, note: "a line")
        XCTAssertEqual(sameLine.bookmark.id, first.bookmark.id, "the same line swiped twice")
        let other = try await db.saveEpisodeBookmark(episodeID: a, at: 291.5, note: "another line")
        XCTAssertTrue(other.isNew)
        let next = try await db.saveEpisodeBookmark(episodeID: a, at: 292)
        XCTAssertTrue(next.isNew, "the next second is a bookmark of its own")
        let bookmarks = try await db.episodeBookmarks(episodeID: a)
        XCTAssertEqual(bookmarks.count, 3)
    }

    /// An import brings back a bookmark the backup holds unless it was removed after the
    /// backup was made.
    func testAnImportLeavesABookmarkRemovedSinceRemoved() async throws {
        let db = try await library()
        let a = try await id(db)
        let repository = PodcastRepository(database: db)
        let before = try await db.addEpisodeBookmark(episodeID: a, at: 5, note: "removed before")
        try await db.setSyncFieldNowForTesting(1_900_000_000_000)
        try await db.removeEpisodeBookmark(before)
        let kept = try await db.addEpisodeBookmark(episodeID: a, at: 10, note: "kept")
        let since = try await db.addEpisodeBookmark(episodeID: a, at: 20, note: "removed since")
        let exported = try await repository.exportListeningDataJSON()
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: exported) as? [String: Any])
        json["bookmarks"] = [kept, since, before].map {
            ["feedURL": feedURL, "episodeGUID": "a", "id": $0.id, "seconds": $0.time, "note": $0.note]
        }
        // As made at 1,900,000,030 s: after the first removal, before the second.
        json["exportedAt"] = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: 1_900_000_030))
        try await db.setSyncFieldNowForTesting(1_900_000_060_000)
        try await db.removeEpisodeBookmark(kept)
        try await db.removeEpisodeBookmark(since)
        _ = try await repository.importListeningData(fromJSONData: try JSONSerialization.data(withJSONObject: json))
        let back = try await notes(db)
        XCTAssertEqual(back, ["removed before"], "a removal from before the backup gives way to it")
    }

    /// The list of every bookmark: with what each is kept in, of a list's episodes, and by words.
    func testEveryBookmarkIsListedWithItsEpisodeAndShow() async throws {
        let db = try await library()
        let repository = PodcastRepository(database: db)
        let a = try await id(db), b = try await id(db, "b")
        _ = try await db.addEpisodeBookmark(episodeID: a, at: 30, note: "the zeppelin part")
        _ = try await db.addEpisodeBookmark(episodeID: b, at: 60)
        let every = try await repository.bookmarkEntries()
        XCTAssertEqual(Set(every.map(\.episodeTitle)), ["a", "b"])
        XCTAssertEqual(every.first?.showTitle, "Show")
        XCTAssertEqual(every.first?.link?.absoluteString.hasPrefix("https://example.com/"), true)
        let found = try await repository.bookmarkEntries(matching: "zeppelin")
        XCTAssertEqual(found.map(\.bookmark.note), ["the zeppelin part"])
        let byTitle = try await repository.bookmarkEntries(matching: "b")
        XCTAssertEqual(byTitle.map(\.episodeTitle), ["b"])

        let listID = try await db.saveEpisodeList(
            title: "Only b", showID: nil, sort: .newestFirst, filter: .all,
            downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil
        )
        try await db.saveEpisodeListShowScope(listID: listID, selectedShowIDs: [])
        _ = try await db.addEpisodesToList(listID: listID, episodeIDs: [b])
        let lists = try await db.loadEpisodeLists()
        let list = try XCTUnwrap(lists.first { $0.id == listID })
        let inList = try await repository.bookmarkEntries(in: list)
        XCTAssertEqual(inList.map(\.bookmark.episodeID), [b])
    }

    func testAnEpisodesNewGUIDKeepsItsBookmarks() async throws {
        let db = try await library()
        _ = try await db.addEpisodeBookmark(episodeID: try await id(db), at: 42, note: "kept")
        try await db.carrySyncEpisodeFacts(feedKey: feedKey, from: "a", to: "a2")
        let carried = try await db.syncEpisodeBookmarks(feedKey: feedKey, guid: "a2")
        XCTAssertEqual(carried.map(\.note), ["kept"])
    }

    func testBookmarksRideInTheListeningBackup() async throws {
        let source = try await library(device: 1)
        let a = try await id(source)
        let kept = try await source.addEpisodeBookmark(episodeID: a, at: 61.5, note: "note")
        _ = try await source.addEpisodeBookmark(episodeID: a, at: 5)
        let data = try await PodcastRepository(database: source).exportListeningDataJSON()

        let target = try await library(device: 2)
        let repository = PodcastRepository(database: target)
        _ = try await repository.importListeningData(fromJSONData: data)
        var bookmarks = try await target.episodeBookmarks(episodeID: try await id(target))
        XCTAssertEqual(bookmarks.map(\.time), [5, 61.5])
        XCTAssertEqual(bookmarks.map(\.note), ["", "note"])
        XCTAssertTrue(bookmarks.contains { $0.id == kept.id })

        // A second import adds nothing.
        _ = try await repository.importListeningData(fromJSONData: data)
        bookmarks = try await target.episodeBookmarks(episodeID: try await id(target))
        XCTAssertEqual(bookmarks.count, 2)
        try await assertProjected(target)

        // A backup from before bookmarks, and a row it can't read, are passed over.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json["bookmarks"] = [["feedURL": feedURL, "episodeGUID": "b", "id": "abc", "seconds": "soon"],
                           ["feedURL": feedURL, "episodeGUID": "b", "id": "def123", "seconds": 7]]
        _ = try await repository.importListeningData(fromJSONData: try JSONSerialization.data(withJSONObject: json))
        let b = try await target.episodeBookmarks(episodeID: try await id(target, "b"))
        XCTAssertEqual(b.map(\.id), ["def123"])
        json["bookmarks"] = nil
        _ = try await repository.importListeningData(fromJSONData: try JSONSerialization.data(withJSONObject: json))
    }

    // MARK: Where the player stands among them

    private func bookmarks(_ list: [(Double, String)]) -> [EpisodeBookmark] {
        list.enumerated().map { EpisodeBookmark(id: "m\($0.offset)", episodeID: 1, time: $0.element.0, note: $0.element.1) }
    }

    func testATapNearABookmarkLandsOnIt() {
        let all = bookmarks([(100, ""), (130, "b"), (600, "c")])
        XCTAssertEqual(EpisodeBookmark.nearest(to: 118, within: 20, in: all)?.time, 130)
        XCTAssertEqual(EpisodeBookmark.nearest(to: 112, within: 20, in: all)?.time, 100)
        // As near to two: the earlier.
        XCTAssertEqual(EpisodeBookmark.nearest(to: 115, within: 20, in: all)?.time, 100)
        XCTAssertNil(EpisodeBookmark.nearest(to: 300, within: 20, in: all))
        XCTAssertNil(EpisodeBookmark.nearest(to: 300, within: 20, in: []))
    }

    func testABookmarksNoteIsShownFromItsTimeForAWhile() {
        let all = bookmarks([(100, "first"), (104, ""), (106, "second"), (600, "third")])
        XCTAssertNil(EpisodeBookmark.noted(at: 99, in: all))
        XCTAssertEqual(EpisodeBookmark.noted(at: 100, in: all)?.note, "first")
        // One with no note shows nothing and hides nothing.
        XCTAssertEqual(EpisodeBookmark.noted(at: 105, in: all)?.note, "first")
        // The later of two whose holds overlap.
        XCTAssertEqual(EpisodeBookmark.noted(at: 107, in: all)?.note, "second")
        XCTAssertEqual(EpisodeBookmark.noted(at: 106 + EpisodeBookmark.noteHold - 0.1, in: all)?.note, "second")
        XCTAssertNil(EpisodeBookmark.noted(at: 106 + EpisodeBookmark.noteHold, in: all))
        // A seek lands a hair short of the time asked for.
        XCTAssertEqual(EpisodeBookmark.noted(at: 599.9, in: all)?.note, "third")
    }

    func testSteppingBetweenBookmarks() {
        let all = bookmarks([(100, ""), (200, ""), (300, "")])
        XCTAssertEqual(EpisodeBookmark.next(after: 0, in: all)?.time, 100)
        XCTAssertEqual(EpisodeBookmark.next(after: 100, in: all)?.time, 200)
        XCTAssertNil(EpisodeBookmark.next(after: 300, in: all))
        XCTAssertEqual(EpisodeBookmark.previous(before: 250, in: all)?.time, 200)
        // Just past one, back is the one before it.
        XCTAssertEqual(EpisodeBookmark.previous(before: 201, in: all)?.time, 100)
        XCTAssertNil(EpisodeBookmark.previous(before: 100, in: all))
    }

    /// Stepping back from a bookmark just stepped to reaches a bookmark a second or two before it: the
    /// three seconds that make a step from just past a bookmark go to the one before were measured
    /// from the playhead, so a bookmark under three seconds back was passed over.
    func testSteppingBackReachesABookmarkCloseBefore() {
        let all = bookmarks([(100, ""), (102, ""), (200, "")])
        // Standing on the bookmark at 102, back is the one at 100, not nothing.
        XCTAssertEqual(EpisodeBookmark.previous(before: 102, in: all)?.time, 100)
        // A seek a hair short of the bookmark is still on it.
        XCTAssertEqual(EpisodeBookmark.previous(before: 101.9, in: all)?.time, 100)
        // Ten seconds past the bookmark at 102, back is its start.
        XCTAssertEqual(EpisodeBookmark.previous(before: 112, in: all)?.time, 102)
        // Two bookmarks in the same half second are passed together.
        let twins = bookmarks([(50, ""), (410, ""), (410, "")])
        XCTAssertEqual(EpisodeBookmark.previous(before: 410, in: twins)?.time, 50)
    }

    // MARK: A moment with an end, and the list of every bookmark

    func testABookmarksEndIsKeptSyncedAndBackedUp() async throws {
        let one = try await library(device: 1)
        let a = try await id(one)
        var bookmark = try await one.addEpisodeBookmark(episodeID: a, at: 100, note: "range", end: 130)
        XCTAssertEqual(bookmark.end, 130)
        // An end not after the start is none.
        let flat = try await one.addEpisodeBookmark(episodeID: a, at: 200, end: 190)
        XCTAssertNil(flat.end)
        // Given an end later, as the clip sheet does, and taken away again.
        bookmark.end = 145
        try await one.updateEpisodeBookmark(bookmark)
        var read = try await one.episodeBookmarks(episodeID: a)
        XCTAssertEqual(read.first { $0.id == bookmark.id }?.end, 145)
        try await assertProjected(one)

        let two = try await library(device: 2)
        try await deliver(one, to: two)
        read = try await two.episodeBookmarks(episodeID: try await id(two))
        XCTAssertEqual(read.first { $0.id == bookmark.id }?.end, 145)
        try await assertProjected(two)

        let data = try await PodcastRepository(database: one).exportListeningDataJSON()
        let three = try await library(device: 3)
        _ = try await PodcastRepository(database: three).importListeningData(fromJSONData: data)
        read = try await three.episodeBookmarks(episodeID: try await id(three))
        XCTAssertEqual(read.first { $0.id == bookmark.id }?.end, 145)

        bookmark.end = nil
        try await one.updateEpisodeBookmark(bookmark)
        read = try await one.episodeBookmarks(episodeID: a)
        XCTAssertNil(read.first { $0.id == bookmark.id }?.end)
    }

    func testATappedBookmarkLandsAFewSecondsBack() {
        XCTAssertEqual(EpisodeBookmark.captureTime(playing: 100), 95)
        XCTAssertEqual(EpisodeBookmark.captureTime(playing: 3), 0)
        // At the start of the line being said then.
        XCTAssertEqual(EpisodeBookmark.captureTime(playing: 100, lineStarts: [60, 88, 97]), 88)
        // Not a line more than 15 seconds before.
        XCTAssertEqual(EpisodeBookmark.captureTime(playing: 100, lineStarts: [60, 97]), 95)
    }

    func testALibraryFromBeforeBookmarksHadEndsOpensWithItsBookmarksInOrder() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "bookmarks-end-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "library.sqlite")
        let first = try PodcastDatabase(at: url)
        _ = try await first.upsertFeed(feedURL: feedURL, feed: feed())
        let bookmark = try await first.addEpisodeBookmark(episodeID: try await id(first), at: 90, note: "kept")

        // As the table was: no end, no order. The write guards stay, as on a debug build.
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        for sql in ["ALTER TABLE episode_bookmarks DROP COLUMN end_seconds;", "ALTER TABLE episode_bookmarks DROP COLUMN kept_at;"] {
            XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK, sql)
        }
        sqlite3_close(handle)

        let reopened = try PodcastDatabase(at: url)
        let all = try await reopened.allEpisodeBookmarks()
        XCTAssertEqual(all.map(\.id), [bookmark.id])
        XCTAssertNotNil(all.first?.keptAt)
        try await assertProjected(reopened)
    }

    /// Bookmarks out as a Markdown citation, grouped by episode, each episode's in time order.
    func testBookmarksAreCitedAsMarkdown() {
        func entry(_ episode: Int64, _ time: Double, _ note: String, show: String = "The Show", title: String = "Episode Title") -> BookmarkEntry {
            BookmarkEntry(bookmark: EpisodeBookmark(id: "\(episode)-\(time)", episodeID: episode, time: time, note: note),
                     episodeTitle: title, showTitle: show, showID: 1,
                     publishedAt: Date(timeIntervalSince1970: 1_762_948_800), isFollowed: true,
                     link: episode == 1 ? URL(string: "https://example.com/episode") : nil)
        }
        let text = BookmarkEntry.markdown([
            entry(1, 3_730, "another note"), entry(2, 495, "", show: "Other_Show", title: "A *bold* claim"), entry(1, 3_211, "the zeppelin part"),
        ], locale: Locale(identifier: "en_US"), timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertEqual(text, """
        **The Show**, “Episode Title” (Nov 12, 2025)
        https://example.com/episode

        - 53:31 — the zeppelin part
        - 1:02:10 — another note

        **Other\\_Show**, “A \\*bold\\* claim” (Nov 12, 2025)

        - 8:15
        """)
    }

    /// Search finds a bookmark by its note alone.
    func testSearchFindsABookmarkByItsNote() async throws {
        let db = try await library()
        let repository = PodcastRepository(database: db)
        _ = try await db.addEpisodeBookmark(episodeID: try await id(db), at: 30, note: "the zeppelin part")
        _ = try await db.addEpisodeBookmark(episodeID: try await id(db, "b"), at: 60, note: "something else")
        let found = try await repository.searchBookmarks(text: "zeppelin")
        XCTAssertEqual(found.map(\.bookmark.note), ["the zeppelin part"])
        let byTitle = try await repository.searchBookmarks(text: "b")
        XCTAssertEqual(byTitle, [], "by the note alone, not the episode's title")
    }
}
