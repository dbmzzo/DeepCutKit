// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SQLite3
import XCTest
@testable import DeepCutKit

/// Has Seasons and a list's Season: saved, synced and backed up as Has Bookmarks is. A list limited to
/// a show and set to one of its seasons is how a single season is followed.
final class ListSeasonSettingsTests: SyncTestHarness {
    private let feedURL = "https://example.com/seasons.rss"

    /// A show of six episodes: two seasons of two, and two with no season.
    private func library() async throws -> (PodcastDatabase, Int64) {
        let db = try PodcastDatabase(preview: ())
        let numbering: [EpisodeNumbering] = [
            .init(season: 1, episode: 1), .init(season: 1, episode: 2),
            .init(season: 2, episode: 1), .init(season: 2, episode: 2), .none, .none
        ]
        let episodes = numbering.enumerated().map { index, numbering in
            ParsedEpisode(
                guid: "n-\(index)", title: "Episode \(index)", description: "",
                audioURL: "https://example.com/n-\(index).mp3",
                publishedAt: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + index * 86_400)),
                numbering: numbering
            )
        }
        let showID = try await db.upsertFeed(feedURL: feedURL, feed: ParsedFeed(title: "Seasons", episodes: episodes))
        return (db, showID)
    }

    private func list(_ db: PodcastDatabase, _ id: Int64) async throws -> EpisodeList {
        let lists = try await db.loadEpisodeLists()
        return try XCTUnwrap(lists.first { $0.id == id })
    }

    private func syncID(_ db: PodcastDatabase, _ id: Int64) async throws -> String? {
        try await db.syncRows("SELECT sync_id FROM episode_lists WHERE id = ?;", [.int(id)]) {
            Self.text($0, 0)
        }.first
    }

    func testBothSettingsAreSavedReadBackAndChanged() async throws {
        let (db, showID) = try await library()
        let id = try await db.saveEpisodeList(
            title: "Season Two", showID: nil, selectedShowIDs: [showID], sort: .oldestFirst, filter: .all,
            downloadedOnly: false, seasonsOnly: true, season: 2, showHidden: false, searchText: "", randomSeed: nil
        )
        var saved = try await list(db, id)
        XCTAssertTrue(saved.seasonsOnly)
        XCTAssertEqual(saved.season, 2)
        XCTAssertFalse(saved.holdsWholeLibrary)
        var rows = try await db.loadEpisodes(saved.querySpec)
        XCTAssertEqual(rows.map(\.guid), ["n-2", "n-3"])

        try await db.updateEpisodeListQuery(
            id: id, sort: .oldestFirst, filter: .all, downloadedOnly: false, seasonsOnly: true, season: nil,
            showHidden: false, searchText: "", randomSeed: nil, selectedShowIDs: [showID]
        )
        saved = try await list(db, id)
        XCTAssertNil(saved.season)
        rows = try await db.loadEpisodes(saved.querySpec)
        XCTAssertEqual(rows.map(\.guid), ["n-0", "n-1", "n-2", "n-3"], "Has Seasons alone leaves out the two with none")

        let found = try await syncID(db, id)
        let fields = try await db.syncFields(of: .list(syncID: try XCTUnwrap(found)))
        XCTAssertEqual(fields["seasons_only"]?.value.intValue, 1, "each setting is the list's field, as its column")
        XCTAssertNotNil(fields["season"])
    }

    func testTheSeasonTravelsBetweenDevicesBothWays() async throws {
        let a = try await device("a"), b = try await device("b")
        let id = try await a.repository.saveEpisodeList(
            title: "Third", showID: nil, sort: .newestFirst, filter: .all,
            downloadedOnly: false, seasonsOnly: true, season: 3, showHidden: false, searchText: "", randomSeed: nil
        )
        await settle([a, b])
        let foundOnB = try await listID(b, "Third")
        let onB = try XCTUnwrap(foundOnB)
        var there = try await list(b.database, onB)
        XCTAssertTrue(there.seasonsOnly)
        XCTAssertEqual(there.season, 3)

        try await b.repository.updateEpisodeListQuery(
            id: onB, sort: .newestFirst, filter: .all, downloadedOnly: false, seasonsOnly: false, season: nil,
            showHidden: false, searchText: "", randomSeed: nil
        )
        await settle([a, b])
        let here = try await list(a.database, id)
        XCTAssertFalse(here.seasonsOnly)
        XCTAssertNil(here.season)
        there = try await list(b.database, onB)
        XCTAssertNil(there.season)
        let mismatches = try await a.database.syncListProjectionMismatches()
        XCTAssertEqual(mismatches, [])
    }

    /// A record from a device without the settings has no fields for them: the list keeps its own.
    func testARecordWithoutTheFieldsLeavesTheListsOwnSettings() async throws {
        let (db, _) = try await library()
        let id = try await db.saveEpisodeList(
            title: "Mine", showID: nil, sort: .newestFirst, filter: .all,
            downloadedOnly: false, seasonsOnly: true, season: 1, showHidden: false, searchText: "", randomSeed: nil
        )
        let found = try await syncID(db, id)
        let sync = try XCTUnwrap(found)
        try await db.mergeSyncBody(SyncBody(record: .list(syncID: sync), fields: [
            "title": SyncField(value: .string("Renamed"), stamp: SyncStamp(hlc: SyncStamp.systemNowMs() * 1000 + 1_000_000, device: 9))
        ]), whole: false)
        try await db.projectSyncLists(nil)
        let saved = try await list(db, id)
        XCTAssertEqual(saved.title, "Renamed")
        XCTAssertTrue(saved.seasonsOnly)
        XCTAssertEqual(saved.season, 1)
    }

    func testTheSettingsAreInABackupOnlyWhenSetAndComeBack() async throws {
        let (source, _) = try await library()
        _ = try await source.saveEpisodeList(
            title: "Seasoned", showID: nil, sort: .newestFirst, filter: .all,
            downloadedOnly: false, seasonsOnly: true, season: 2, showHidden: false, searchText: "", randomSeed: nil
        )
        _ = try await source.saveEpisodeList(
            title: "Plain", showID: nil, sort: .newestFirst, filter: .all,
            downloadedOnly: false, savedOnly: true, showHidden: false, searchText: "", randomSeed: nil
        )
        let data = try await PodcastRepository(database: source).exportLibraryListsJSON()
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(text.components(separatedBy: "\"seasonsOnly\"").count - 1, 1, "written only for the list that has it on")
        XCTAssertEqual(text.components(separatedBy: "\"season\"").count - 1, 1)

        let (db, _) = try await library()
        _ = try await PodcastRepository(database: db).importLibraryLists(fromJSONData: data)
        let lists = try await db.loadEpisodeLists()
        let seasoned = lists.first { $0.title == "Seasoned" }
        XCTAssertEqual(seasoned?.seasonsOnly, true)
        XCTAssertEqual(seasoned?.season, 2)
        XCTAssertEqual(lists.first { $0.title == "Plain" }?.seasonsOnly, false)
        XCTAssertNil(lists.first { $0.title == "Plain" }?.season)
    }
}
