// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SQLite3
import XCTest
@testable import DeepCutKit

/// Has Transcript: a list setting that keeps only the episodes whose feed names a publisher's
/// transcript, saved, synced and backed up as Saved Only is.
final class ListTranscriptFilterTests: SyncTestHarness {
    private let feedURL = "https://example.com/transcripts.rss"

    /// A show of four episodes, the first and third with a transcript.
    private func libraryWithTranscripts() async throws -> PodcastDatabase {
        let db = try PodcastDatabase(preview: ())
        let episodes = (0 ..< 4).map { index in
            ParsedEpisode(
                guid: "t-\(index)", title: "Episode \(index)", description: "",
                audioURL: "https://example.com/t-\(index).mp3",
                publishedAt: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + index * 86_400)),
                duration: 1800, artworkURL: nil,
                transcript: index.isMultiple(of: 2)
                    ? ParsedTranscriptLink(url: "https://example.com/t-\(index).vtt", type: "text/vtt")
                    : nil
            )
        }
        _ = try await db.upsertFeed(
            feedURL: feedURL,
            feed: ParsedFeed(title: "Transcripts", author: nil, summary: nil, artworkURL: nil, episodes: episodes)
        )
        return db
    }

    private func list(_ db: PodcastDatabase, _ id: Int64) async throws -> EpisodeList {
        let lists = try await db.loadEpisodeLists()
        return try XCTUnwrap(lists.first { $0.id == id })
    }

    func testAQueryWithHasTranscriptKeepsOnlyEpisodesWhoseFeedNamesOne() async throws {
        let db = try await libraryWithTranscripts()
        var spec = EpisodeQuerySpec()
        spec.settings.sort = .oldestFirst
        let every = try await db.loadEpisodes(spec)
        XCTAssertEqual(every.map(\.guid), ["t-0", "t-1", "t-2", "t-3"])

        spec.settings.transcriptOnly = true
        let kept = try await db.loadEpisodes(spec)
        XCTAssertEqual(kept.map(\.guid), ["t-0", "t-2"])
        XCTAssertTrue(kept.allSatisfy(\.hasTranscript))
        let count = try await db.countEpisodes(spec)
        XCTAssertEqual(count, 2)
    }

    /// Has Transcript, Has Bookmarks and Has Seasons narrow an episode added by hand with Add
    /// Anyway too, so the list's sentence ("with transcripts") is true of every row; another
    /// setting (here, Unplayed) still leaves it in.
    func testTheHasFiltersNarrowEpisodesAddedByHand() async throws {
        let db = try await libraryWithTranscripts()
        let id = try await db.saveEpisodeList(
            title: "Mine", showID: nil, sort: .oldestFirst, filter: .unplayed,
            downloadedOnly: false, transcriptOnly: true, showHidden: false, searchText: "", randomSeed: nil
        )
        var ids: [Int64] = []
        for guid in ["t-1", "t-2"] {
            let found = try await db.episodeID(feedURL: feedURL, episodeGUID: guid)
            ids.append(try XCTUnwrap(found))
        }
        try await db.setEpisodesPlayed(ids, isPlayed: true)
        _ = try await db.addEpisodesToList(listID: id, episodeIDs: ids, showingAnyway: Set(ids))
        var saved = try await list(db, id)
        var rows = try await db.loadEpisodes(saved.querySpec)
        XCTAssertEqual(rows.map(\.guid), ["t-0", "t-2"], "a hand-added episode with no transcript isn't listed")

        try await db.updateEpisodeListQuery(
            id: id, sort: .oldestFirst, filter: .unplayed, downloadedOnly: false, transcriptOnly: false,
            seasonsOnly: true, showHidden: false, searchText: "", randomSeed: nil
        )
        saved = try await list(db, id)
        rows = try await db.loadEpisodes(saved.querySpec)
        XCTAssertEqual(rows.map(\.guid), [], "Has Seasons narrows them too")
        try await db.updateEpisodeListQuery(
            id: id, sort: .oldestFirst, filter: .unplayed, downloadedOnly: false, transcriptOnly: false,
            bookmarksOnly: true, showHidden: false, searchText: "", randomSeed: nil
        )
        saved = try await list(db, id)
        rows = try await db.loadEpisodes(saved.querySpec)
        XCTAssertEqual(rows.map(\.guid), [], "and Has Bookmarks")
    }

    func testHasTranscriptIsSavedReadBackAndChanged() async throws {
        let db = try await libraryWithTranscripts()
        let id = try await db.saveEpisodeList(
            title: "Transcribed", showID: nil, sort: .oldestFirst, filter: .all,
            downloadedOnly: false, transcriptOnly: true, showHidden: false, searchText: "", randomSeed: nil
        )
        var saved = try await list(db, id)
        XCTAssertTrue(saved.transcriptOnly)
        XCTAssertFalse(saved.holdsWholeLibrary, "a list that leaves some out isn't the whole library")
        XCTAssertTrue(saved.querySpec.settings.transcriptOnly)
        let rows = try await db.loadEpisodes(saved.querySpec)
        XCTAssertEqual(rows.map(\.guid), ["t-0", "t-2"])

        try await db.updateEpisodeListQuery(
            id: id, sort: .oldestFirst, filter: .all, downloadedOnly: false, transcriptOnly: false,
            showHidden: false, searchText: "", randomSeed: nil
        )
        saved = try await list(db, id)
        XCTAssertFalse(saved.transcriptOnly)
        XCTAssertTrue(saved.holdsWholeLibrary)
        let found = try await syncID(db, id)
        let fields = try await db.syncFields(of: .list(syncID: try XCTUnwrap(found)))
        XCTAssertEqual(fields["transcript_only"]?.value.intValue, 0, "the setting is the list's field, as its column")
    }

    /// A kept episode of a show that isn't followed is held to Has Transcript as any episode
    /// is: by whether its row names one. One made from an episode in hand names none.
    func testAHeldEpisodeIsHeldToHasTranscript() async throws {
        let db = try PodcastDatabase(preview: ())
        let held = try await db.keepEpisode(audition("x-0"))
        var spec = EpisodeQuerySpec(onlyEpisodeIDs: [held.id])
        var admitted = try await db.settingsAdmit(spec)
        XCTAssertEqual(admitted, [held.id])
        spec.settings.transcriptOnly = true
        admitted = try await db.settingsAdmit(spec)
        XCTAssertEqual(admitted, [])
    }

    func testHasTranscriptTravelsBetweenDevicesBothWays() async throws {
        let a = try await device("a"), b = try await device("b")
        let id = try await a.repository.saveEpisodeList(
            title: "Transcribed", showID: nil, sort: .newestFirst, filter: .all,
            downloadedOnly: false, transcriptOnly: true, showHidden: false, searchText: "", randomSeed: nil
        )
        await settle([a, b])
        let foundOnB = try await listID(b, "Transcribed")
        let onB = try XCTUnwrap(foundOnB)
        var there = try await list(b.database, onB)
        XCTAssertTrue(there.transcriptOnly)

        try await b.repository.updateEpisodeListQuery(
            id: onB, sort: .newestFirst, filter: .all, downloadedOnly: false, transcriptOnly: false,
            showHidden: false, searchText: "", randomSeed: nil
        )
        await settle([a, b])
        let here = try await list(a.database, id)
        XCTAssertFalse(here.transcriptOnly)
        there = try await list(b.database, onB)
        XCTAssertFalse(there.transcriptOnly)
        let mismatches = try await a.database.syncListProjectionMismatches()
        XCTAssertEqual(mismatches, [])
    }

    /// A list's record from a device without the setting has no field for it: the list keeps
    /// its own here.
    func testARecordWithoutTheFieldLeavesTheListsOwnSetting() async throws {
        let db = try await libraryWithTranscripts()
        let id = try await db.saveEpisodeList(
            title: "Mine", showID: nil, sort: .newestFirst, filter: .all,
            downloadedOnly: false, transcriptOnly: true, showHidden: false, searchText: "", randomSeed: nil
        )
        let found = try await syncID(db, id)
        let sync = try XCTUnwrap(found)
        try await db.mergeSyncBody(SyncBody(record: .list(syncID: sync), fields: [
            "title": SyncField(value: .string("Renamed"), stamp: SyncStamp(hlc: SyncStamp.systemNowMs() * 1000 + 1_000_000, device: 9))
        ]), whole: false)
        try await db.projectSyncLists(nil)
        let saved = try await list(db, id)
        XCTAssertEqual(saved.title, "Renamed")
        XCTAssertTrue(saved.transcriptOnly)
    }

    func testHasTranscriptIsInABackupOnlyWhenOnAndComesBack() async throws {
        let source = try await libraryWithTranscripts()
        _ = try await source.saveEpisodeList(
            title: "Transcribed", showID: nil, sort: .newestFirst, filter: .all,
            downloadedOnly: false, transcriptOnly: true, showHidden: false, searchText: "", randomSeed: nil
        )
        _ = try await source.saveEpisodeList(
            title: "Plain", showID: nil, sort: .newestFirst, filter: .all,
            downloadedOnly: false, savedOnly: true, showHidden: false, searchText: "", randomSeed: nil
        )
        let data = try await PodcastRepository(database: source).exportLibraryListsJSON()
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(text.components(separatedBy: "\"transcriptOnly\"").count - 1, 1, "written only for the list that has it on")

        let db = try await libraryWithTranscripts()
        _ = try await PodcastRepository(database: db).importLibraryLists(fromJSONData: data)
        let lists = try await db.loadEpisodeLists()
        XCTAssertEqual(lists.first { $0.title == "Transcribed" }?.transcriptOnly, true)
        XCTAssertEqual(lists.first { $0.title == "Plain" }?.transcriptOnly, false)

        // A row from a backup made before the setting reads as off; one that can't be read too.
        let decoder = LibraryListsBackup.makeJSONDecoder()
        let old = try decoder.decode(LibraryListsBackup.EpisodeListRow.self, from: Data("""
        {"title": "Old", "sortOption": "newestFirst", "filterOption": "all", "downloadedOnly": false,
         "showHidden": false, "searchText": ""}
        """.utf8))
        XCTAssertNil(old.transcriptOnly)
        let odd = try decoder.decode(LibraryListsBackup.EpisodeListRow.self, from: Data("""
        {"title": "Odd", "sortOption": "newestFirst", "filterOption": "all", "downloadedOnly": false,
         "showHidden": false, "searchText": "", "transcriptOnly": "yes"}
        """.utf8))
        XCTAssertNil(odd.transcriptOnly)
    }

    private func syncID(_ db: PodcastDatabase, _ id: Int64) async throws -> String? {
        try await db.syncRows("SELECT sync_id FROM episode_lists WHERE id = ?;", [.int(id)]) {
            Self.text($0, 0)
        }.first
    }
}
