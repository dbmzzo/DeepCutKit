// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SQLite3
import XCTest
@testable import DeepCutKit

/// What a fetch takes and how: a GUID's carry heard of before one's own, values that can't be
/// read, fields under older builds' names, a removed group, and episodes projected again when
/// a read rule changes.
final class SyncFetchAndCarryTests: SyncTestHarness {
    private let carryURL = "https://example.com/guid.rss"
    private var carryKey: String { FeedIdentity.key(for: carryURL) }

    private func library(device: Int64) async throws -> PodcastDatabase {
        let db = try PodcastDatabase(preview: ())
        try await db.setSyncDeviceIDForTesting(device)
        let feed = ParsedFeed(title: "Show", author: nil, summary: nil, artworkURL: nil, episodes: ["a", "b"].map {
            ParsedEpisode(guid: $0, title: $0, description: "", audioURL: "https://example.com/\($0).mp3",
                          publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 3_600, artworkURL: nil)
        })
        _ = try await db.upsertFeed(feedURL: carryURL, feed: feed)
        return db
    }

    private func deliver(_ from: PodcastDatabase, to: PodcastDatabase) async throws {
        for record in try await from.allSyncFields().keys {
            guard let body = try await from.syncBody(of: record) else { continue }
            _ = try await to.mergeSyncBody(try SyncBody.decode(body.encoded()), whole: false)
            try await to.projectSyncRecords([record])
        }
    }

    /// The phone sees the new GUID first and syncs. The tablet, which had deleted a bookmark
    /// and listened on under the old GUID, hears of the phone's carry and only then refreshes.
    func testACarryHeardOfBeforeOnesOwnKeepsWhatWasDoneUnderTheOldGUID() async throws {
        let phone = try await library(device: 1), tablet = try await library(device: 2)
        let made = try await phone.syncAddBookmark(feedKey: carryKey, guid: "a", time: 60, note: "delete me")
        try await phone.syncRecordPlay(feedKey: carryKey, guid: "a", position: 100)
        try await deliver(phone, to: tablet)

        _ = try await tablet.syncRemoveBookmark(feedKey: carryKey, guid: "a", id: made.id)
        try await tablet.syncRecordPlay(feedKey: carryKey, guid: "a", position: 900)
        try await phone.carrySyncEpisodeFacts(feedKey: carryKey, from: "a", to: "a2")
        try await deliver(phone, to: tablet)
        try await tablet.carrySyncEpisodeFacts(feedKey: carryKey, from: "a", to: "a2")
        try await deliver(tablet, to: phone)
        try await deliver(phone, to: tablet)

        for (name, db) in [("phone", phone), ("tablet", tablet)] {
            let bookmarks = try await db.syncEpisodeBookmarks(feedKey: carryKey, guid: "a2").map(\.note)
            let place = try await db.syncEpisodeFacts(feedKey: carryKey, guid: "a2").position
            XCTAssertEqual(bookmarks, [], "\(name): the bookmark the tablet deleted under the old GUID is back")
            XCTAssertEqual(place, 900, "\(name): the tablet's listening under the old GUID was dropped")
        }
    }

    /// A bookmark's field arriving with a value of the wrong shape is no word on the bookmark.
    func testAnUnreadableBookmarkValueIsNoRemoval() async throws {
        let a = try await device("a")
        try await follow(a, "s")
        let saved = try await a.repository.saveEpisodeBookmark(episodeID: try await episodeID(a, "s-1"), at: 100, note: "keep me")
        let record = SyncRecordKey.episode(feedKey: FeedIdentity.key(for: Self.url("s")), guid: "s-1")
        let found1 = try await a.database.syncBody(of: record)
        var wire = try XCTUnwrap(found1)
        let name = "bookmark." + saved.bookmark.id
        let mine = try XCTUnwrap(wire.fields[name])
        wire.fields = [name: SyncField(value: .string("garbage"), stamp: SyncStamp(hlc: mine.stamp.hlc + 1_000_000, device: 7))]
        _ = try await a.database.mergeSyncBody(try SyncBody.decode(wire.encoded()), whole: false)
        try await a.database.projectSyncRecords([record])
        let left = try await a.repository.episodeBookmarks(episodeID: try await episodeID(a, "s-1")).map(\.note)
        XCTAssertEqual(left, ["keep me"], "an unreadable bookmark value was taken as its removal")
    }

    /// A group's name that is a number is no name and no Ungroup.
    func testAnUnreadableGroupNameIsNoUngroup() async throws {
        let a = try await device("a")
        let group = try await a.repository.createListGroup(name: "News", order: 0)
        let found2 = try await a.database.syncBody(of: .prefs)
        var wire = try XCTUnwrap(found2)
        let name = "group.\(group.id).name"
        let mine = try XCTUnwrap(wire.fields[name])
        wire.fields = [name: SyncField(value: .number(5), stamp: SyncStamp(hlc: mine.stamp.hlc + 1_000_000, device: 7))]
        _ = try await a.database.mergeSyncBody(try SyncBody.decode(wire.encoded()), whole: false)
        try await a.database.projectSyncPrefs()
        let groups = try await a.database.listGroups().map(\.name)
        XCTAssertEqual(groups, ["News"], "an unreadable group name was taken as Ungroup")
    }

    /// A store written by a build before the renames: its `bm` and `pin.<id>` fields are read
    /// as the saved mark and a bookmark as they are fetched, not at the next launch.
    func testFieldsUnderOldNamesAreReadAsTheyAreFetched() async throws {
        let a = try await device("a")
        try await follow(a, "s")
        let record = SyncRecordKey.episode(feedKey: FeedIdentity.key(for: Self.url("s")), guid: "s-1")
        let stamp = SyncStamp(hlc: try await a.database.syncFieldClock().last + 1_000_000, device: 7)
        let body = SyncBody(record: record, fields: [
            "bm": SyncField(value: .bool(true), stamp: stamp),
            "pin.abcdef012345": SyncField(value: .object(["t": .number(60), "n": .string("quote")]), stamp: stamp),
        ])
        _ = try await a.database.mergeSyncBody(try SyncBody.decode(body.encoded()), whole: true)
        try await a.database.projectSyncRecords([record])
        let savedNow = try await saved(a)
        XCTAssertEqual(savedNow, ["s-1"], "a saved mark under its old name isn't read when fetched")
        let notes = try await a.repository.episodeBookmarks(episodeID: try await episodeID(a, "s-1")).map(\.note)
        XCTAssertEqual(notes, ["quote"], "a bookmark under its old name isn't read when fetched")
        let old = try await a.database.syncField(record, "bm")
        XCTAssertNil(old, "held under its old name")

        // A list's settings likewise; the later of two names stands.
        let list = SyncBody(record: .list(syncID: "x"), fields: [
            "bookmarked_only": SyncField(value: .bool(true), stamp: SyncStamp(hlc: 20, device: 1)),
            "saved_only": SyncField(value: .bool(false), stamp: SyncStamp(hlc: 10, device: 1)),
            "pins_only": SyncField(value: .bool(true), stamp: SyncStamp(hlc: 5, device: 1)),
            "src.system:bookmarked": SyncField(value: .bool(true), stamp: SyncStamp(hlc: 5, device: 1)),
        ])
        let renamed = PodcastDatabase.underCurrentNames(list).fields
        XCTAssertEqual(Set(renamed.keys), ["saved_only", "bookmarks_only", "src.system:saved"])
        XCTAssertEqual(renamed["saved_only"]?.value, .bool(true))
    }

    /// A group removed stays removed: the same id is never made again (the model's
    /// `makeGroup`).
    func testAGroupRemovedIsNotMadeAgain() async throws {
        let db = try PodcastDatabase(preview: ())
        let group = try await db.createListGroup(name: "News", order: 0)
        try await db.removeListGroup(id: group.id)
        let made = try await db.syncGroupCreate(id: group.id, name: "News", order: 0)
        XCTAssertNil(made, "a removed group was made again")
        let groups = try await db.listGroups()
        XCTAssertEqual(groups, [])
    }

    /// A library projected under the rule before an unfollow only hid its places and finishes
    /// shows them as soon as it is next opened, not as each episode is next written.
    func testEpisodesAreProjectedAgainUnderTheCurrentReadRules() async throws {
        let db = try PodcastDatabase(preview: ())
        let showID = try await db.upsertFeed(feedURL: carryURL, feed: ParsedFeed(
            title: "Show", author: nil, summary: nil, artworkURL: nil, episodes: [
                ParsedEpisode(guid: "a", title: "a", description: "", audioURL: "https://example.com/a.mp3",
                              publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 3_600, artworkURL: nil),
            ]))
        _ = try await db.syncMarkPlayed(feedKey: carryKey, guid: "a", true)
        try await db.projectSyncRecords([.episode(feedKey: carryKey, guid: "a")])
        try await db.deleteShow(showID: showID)
        _ = try await db.upsertFeed(feedURL: carryURL, feed: ParsedFeed(
            title: "Show", author: nil, summary: nil, artworkURL: nil, episodes: [
                ParsedEpisode(guid: "a", title: "a", description: "", audioURL: "https://example.com/a.mp3",
                              publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 3_600, artworkURL: nil),
            ]))
        // As the earlier rule left the table: the finish cleared by the cut.
        let table = PodcastDatabase.syncStateTable
        try await db.syncRun("INSERT INTO \(table) (key, value) VALUES ('projecting', 1) ON CONFLICT(key) DO UPDATE SET value = 1;")
        try await db.syncRun("UPDATE listen_states SET is_played = 0;")
        try await db.syncRun("UPDATE \(table) SET value = 0 WHERE key = 'projecting';")
        try await db.syncRun("DELETE FROM \(table) WHERE key = 'episodeReadRules';")
        func played() async throws -> [Int64] {
            try await db.syncRows("SELECT COALESCE(is_played, 0) FROM listen_states;") { sqlite3_column_int64($0, 0) }
        }
        let before = try await played()
        XCTAssertEqual(before, [0])

        try await db.projectEpisodesUnderCurrentReadRules()
        let after = try await played()
        XCTAssertEqual(after, [1], "the finish hidden by the old unfollow wasn't projected again")
        // Once: the mark stands, and a second launch projects nothing.
        let mark = try await db.syncRows("SELECT value FROM \(table) WHERE key = 'episodeReadRules';") { sqlite3_column_int64($0, 0) }
        XCTAssertEqual(mark, [PodcastDatabase.syncEpisodeReadRules])
    }
}
